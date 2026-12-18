defmodule T3.Thread do
  @moduledoc """
  A handle to a specific run in a T3 thread.

  Use `T3.start_thread/3` to launch work or `T3.thread/3` to resume tracking
  known IDs. Waits follow server-side restart continuations. Interrupts target
  only the original run. A subscription follows the whole thread across
  runs. You can pass the thread ID directly to `T3.subscribe/2` or
  `subscription_spec/2` without building a run handle.
  """

  alias T3.{Error, Project, Threads}
  alias T3.RPC.{Methods, Reader}

  @derive {Inspect, only: [:thread_id, :run_id, :link]}
  @enforce_keys [:project, :thread_id, :run_id]
  defstruct [:project, :thread_id, :run_id, :link]

  @type t :: %__MODULE__{
          project: Project.t(),
          thread_id: String.t(),
          run_id: String.t(),
          link: String.t() | nil
        }

  @typedoc "Thread updates and connection status delivered to the subscription callback."
  @type subscription_event :: Reader.subscription_event()

  @typedoc "Options shared by linked and supervised thread subscriptions."
  @type subscription_option :: Reader.subscription_option() | Reader.cursor_option()

  defmodule Result do
    @moduledoc """
    Outcome of a wait or a cancellation request. Check `status` for the run's
    outcome. A restart can make `run_id` differ from the handle's run ID.
    `output` is the structured output requested at launch, when supplied.
    `raw` retains the complete tool data, including any `resultRun`.
    """
    @derive {Inspect, only: [:thread_id, :run_id, :status]}
    @enforce_keys [:thread_id, :run_id, :status, :raw]
    defstruct [:thread_id, :run_id, :status, :output, :raw]

    @type t :: %__MODULE__{
            thread_id: String.t(),
            run_id: String.t(),
            status: String.t(),
            output: term(),
            raw: map()
          }
  end

  @doc """
  Build a native T3 thread link from an environment ID and a thread ID.

      iex> T3.Thread.url("env-1", "thread:a/b%3A1")
      "t3-thread://v2/env-1/thread:a/b%3A1"

  T3 splits the path at the first slash and reads both IDs literally.
  Supply the original IDs, including any existing percent escapes.
  Raises `ArgumentError` for invalid link IDs. Use
  `T3.HTTP.Metadata.environment_id/1` to read an environment ID.
  """
  @spec url(String.t(), String.t()) :: String.t()
  def url(environment_id, thread_id) do
    unless link_id?(environment_id) and not String.contains?(environment_id, "/"),
      do: raise(ArgumentError, "invalid environment ID for a T3 link")

    unless link_id?(thread_id), do: raise(ArgumentError, "invalid thread ID for a T3 link")

    "t3-thread://v2/#{environment_id}/#{thread_id}"
  end

  @doc """
  Build the hosted thread path from two raw IDs. Each ID is one escaped
  path segment. Supply literal IDs, including any percent signs.
  """
  @spec path(String.t(), String.t()) :: String.t()
  def path(environment_id, thread_id),
    do: "/threads/" <> segment(environment_id) <> "/" <> segment(thread_id)

  @doc """
  Build an absolute hosted link for an explicit HTTPS or loopback HTTP origin.
  Raises `ArgumentError` for invalid origins or IDs. See `url/2` for native links.
  """
  @spec hosted_url(String.t(), String.t(), String.t()) :: String.t()
  def hosted_url(origin, environment_id, thread_id) do
    with true <- is_binary(origin) and String.valid?(origin) and not String.contains?(origin, "%"),
         {:ok, %URI{host: host, port: port} = uri} when is_binary(host) and port in 1..65_535 <-
           URI.new(origin) do
      canonical = URI.to_string(%{uri | host: String.downcase(host, :ascii)})
      T3.HTTP.new(base_url: canonical).base_url <> path(environment_id, thread_id)
    else
      _ -> raise ArgumentError, "invalid hosted origin"
    end
  end

  defp segment(id) do
    unless is_binary(id) and String.valid?(id) and String.trim(id) == id and
             id not in ["", ".", ".."] and
             not String.match?(id, ~r/\p{Cc}/u),
           do: raise(ArgumentError, "invalid hosted link ID")

    URI.encode(id, fn c -> c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?-, ?_] end)
  end

  defp link_id?(id) do
    is_binary(id) and id != "" and String.valid?(id) and
      not String.match?(id, ~r/[\s\p{Cc}?#<>\\]/u)
  end

  @doc """
  Read a thread's current projection over an existing native RPC connection.

      T3.Thread.projection(rpc, thread_id, timeout: 5_000)

  Returns the original string-keyed projection. History can be bounded, so
  a successful read does not guarantee a complete transcript.
  The caller owns the connection and its default timeout. Pass
  `:timeout` in milliseconds or `:infinity` to override it for this read.

  A confirmed missing thread returns a `T3.Error` with kind `:not_found` and
  code `:thread_not_found`. Its `:details` holds the original RPC error.
  A successful reply without the requested thread ID is a protocol error.
  This read never retries or starts a run.
  """
  @spec projection(GenServer.server(), String.t(), timeout: pos_integer() | :infinity) ::
          {:ok, map()} | {:error, Error.t()}
  def projection(rpc, thread_id, opts \\ []) do
    validate_thread_id!(thread_id)
    opts = Keyword.validate!(opts, [:timeout])

    case Methods.orchestration_get_thread_projection(rpc, %{"threadId" => thread_id}, opts) do
      {:ok, %{"thread" => %{"id" => ^thread_id}}} = result ->
        result

      {:ok, data} ->
        invalid_reply("projection", data)

      {:error, error} ->
        case Error.missing_thread_id(error) do
          ^thread_id ->
            {:error,
             %Error{
               kind: :not_found,
               code: :thread_not_found,
               message: "thread not found",
               details: error
             }}

          nil ->
            {:error, error}

          _other_id ->
            invalid_reply("projection", error)
        end
    end
  end

  @doc false
  @spec attach(Project.t(), String.t(), String.t()) :: t()
  def attach(%Project{} = project, thread_id, run_id) do
    validate_run_ids!(thread_id, run_id)
    %__MODULE__{project: project, thread_id: thread_id, run_id: run_id}
  end

  @doc false
  @spec start(Project.t(), String.t(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def start(%Project{} = project, message, opts) do
    opts = Keyword.validate!(opts, [:title, :client_request_id, :output_schema])
    unless present?(message), do: raise(ArgumentError, "expected a nonempty message")

    title =
      Keyword.get_lazy(opts, :title, fn ->
        message |> String.trim() |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 80)
      end)

    unless present?(title), do: raise(ArgumentError, "expected a nonempty title")

    args =
      %{"projectId" => project.id, "title" => title, "message" => message}
      |> put_option("clientRequestId", opts[:client_request_id])
      |> put_option("outputSchema", opts[:output_schema])

    with {:ok, envelope} <- Threads.launch(project.client, args),
         {:ok, data} <- T3.Result.data(envelope) do
      if data["projectId"] == project.id and present?(data["threadId"]) and
           present?(data["runId"]) do
        thread = attach(project, data["threadId"], data["runId"])
        {:ok, %{thread | link: data["link"]}}
      else
        invalid_reply("launch", data)
      end
    end
  end

  @doc false
  @spec await(t(), keyword()) :: {:ok, Result.t()} | {:error, Error.t()}
  def await(%__MODULE__{} = thread, opts) do
    opts =
      Keyword.validate!(opts, [:until_output, :until_delegated_work_settled, timeout: 30_000])

    timeout = opts[:timeout]

    unless is_integer(timeout) and timeout > 0,
      do: raise(ArgumentError, "expected a positive timeout in milliseconds")

    args =
      target(thread)
      |> put_option("untilOutput", opts[:until_output])
      |> put_option("untilDelegatedWorkSettled", opts[:until_delegated_work_settled])

    wait(thread.project.client, args, now_ms() + timeout)
  end

  @max_server_wait 45_000
  @min_wait_interval 100

  defp wait(client, args, deadline) do
    started = now_ms()
    budget = min(client.timeout, deadline - started)

    if budget <= 0 do
      timeout(:deadline, nil)
    else
      # Reserve response time even on the last request. The server can return
      # instructions with its timeout, which a simultaneous client timeout loses.
      margin = min(1_000, max(1, div(budget, 5)))
      wait_ms = min(@max_server_wait, max(1, budget - margin))
      request = Map.put(args, "timeoutMs", wait_ms)

      with {:ok, envelope} <- Threads.wait(%{client | timeout: budget}, request),
           {:ok, data} <- T3.Result.data(envelope) do
        cond do
          not valid_wait?(data, args) ->
            invalid_reply("wait", data)

          not data["timedOut"] ->
            {:ok, result(data)}

          Map.has_key?(data, "next") ->
            timeout(:next, data)

          true ->
            # A normal long poll needs no added delay. Pace immediate replies
            # without extending the deadline or retargeting the next request.
            delay = min(started + @min_wait_interval, deadline) - now_ms()
            if delay > 0, do: Process.sleep(delay)
            wait(client, args, deadline)
        end
      else
        {:error, %Error{kind: :timeout}} -> timeout(:transport, nil)
        {:error, _} = error -> error
      end
    end
  end

  # The server resolves a requested run through its restart chain. Only waits
  # may return another run ID.
  defp valid_wait?(data, args) do
    data["threadId"] == args["threadId"] and present?(data["runId"]) and
      present?(data["status"]) and is_boolean(data["timedOut"])
  end

  @doc false
  @spec cancel(t(), keyword()) :: {:ok, Result.t()} | {:error, Error.t()}
  def cancel(%__MODULE__{} = thread, opts) do
    opts = Keyword.validate!(opts, [:reason, :client_request_id])

    args =
      target(thread)
      |> put_option("reason", opts[:reason])
      |> put_option("clientRequestId", opts[:client_request_id])

    with {:ok, envelope} <- Threads.interrupt(thread.project.client, args),
         {:ok, data} <- T3.Result.data(envelope) do
      if data["threadId"] == thread.thread_id and data["runId"] == thread.run_id and
           present?(data["status"]),
         do: {:ok, result(data)},
         else: invalid_reply("interrupt", data)
    end
  end

  @doc """
  Return a child specification for a reconnecting subscription in your supervisor.

  Pass a thread ID with `:connect` and `:on_event` to subscribe using only
  native RPC. The child ID is `{T3.Thread, thread_id}`. A run handle uses
  its project's callback defaults and keeps the child ID
  `{T3.Thread, project_id, thread_id}`.

  Accepts the options of `T3.subscribe/2` plus `:id` to override the supervisor
  child ID. Use `:key` for the callback and cursor key. A `DynamicSupervisor`
  ignores child IDs, so use a registered `:name` for uniqueness.

      T3.Thread.subscription_spec(thread_id,
        connect: &MyApp.connect/0,
        on_event: &MyApp.on_event/1,
        key: {:thread, thread_id},
        max_reconnects: 5
      )

  A restarted reader reloads a persisted cursor when configured, otherwise
  it requests a fresh snapshot. Normal stops do not restart the child.
  See the [board integration guide](docs/BOARD_READER.md) for multiple hosts.
  """
  @spec subscription_spec(t() | String.t(), [subscription_option() | {:id, term()}]) ::
          Supervisor.child_spec()
  def subscription_spec(thread_or_id, opts \\ []) do
    {id, opts} = Keyword.pop(opts, :id, subscription_id(thread_or_id))

    case reader_options(thread_or_id, opts) do
      {:ok, options} ->
        Supervisor.child_spec({Reader, options}, id: id, restart: :transient)

      {:error, error} ->
        raise ArgumentError, error.message
    end
  end

  @doc false
  @spec subscribe(t() | String.t(), [subscription_option()]) :: GenServer.on_start()
  def subscribe(thread_or_id, opts) do
    with {:ok, options} <- reader_options(thread_or_id, opts), do: Reader.start_link(options)
  end

  defp subscription_id(%__MODULE__{project: project, thread_id: id}),
    do: {__MODULE__, project.id, id}

  defp subscription_id(id), do: {__MODULE__, id}

  defp reader_options(%__MODULE__{project: project, thread_id: id}, opts) do
    defaults = [connect: project.connect, on_event: project.on_event]
    reader_options(id, Keyword.merge(defaults, opts))
  end

  defp reader_options(id, opts) do
    validate_thread_id!(id)

    stream = %{
      key: id,
      method: "orchestration.subscribeThread",
      payload: %{"threadId" => id, "requestCompletionMarker" => true},
      resume: true
    }

    Reader.subscription_options(stream, Keyword.put_new(opts, :max_reconnects, 5))
  end

  defp target(%__MODULE__{thread_id: thread_id, run_id: run_id}) do
    validate_run_ids!(thread_id, run_id)
    %{"threadId" => thread_id, "runId" => run_id}
  end

  defp validate_run_ids!(thread_id, run_id) do
    unless present?(thread_id) and present?(run_id) do
      raise ArgumentError, "expected nonempty thread and run IDs"
    end
  end

  defp validate_thread_id!(id) do
    unless present?(id), do: raise(ArgumentError, "expected a nonempty thread ID")
  end

  defp result(data) do
    %Result{
      thread_id: data["threadId"],
      run_id: data["runId"],
      status: data["status"],
      output: data["output"],
      raw: data
    }
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
  defp present?(value), do: is_binary(value) and String.trim(value) != ""
  defp put_option(args, _, nil), do: args
  defp put_option(args, key, value), do: Map.put(args, key, value)

  defp invalid_reply(operation, data),
    do:
      {:error,
       %Error{kind: :protocol, message: "unexpected thread #{operation} response", details: data}}

  defp timeout(code, data),
    do:
      {:error,
       %Error{kind: :timeout, code: code, message: "thread wait timed out", details: data}}
end
