defmodule T3 do
  @moduledoc """
  Elixir SDK for T3 Code's MCP, HTTP JSON, WebSocket RPC and local CLI interfaces.

  Use `project/3`, `start_thread/3`, `subscribe/2` and `await/2` to launch
  and follow a run. See the [thread guide](docs/THREADS.md) for examples.

  Use `T3.Shell.subscription_spec/1` for catalog discovery and
  `T3.Thread.projection/3` for read-only thread details over native RPC.
  Fold shell callbacks with `T3.Shell.apply/2` and interpret the resulting
  rows with `T3.Thread.Status`, `T3.Thread.Lineage` and `T3.Thread.Model`.

  Start MCP access with `T3.Client.new/1` and `connect/1`. See `T3.Tools` for
  every known MCP operation, `T3.HTTP` for environment APIs, `T3.RPC` for Effect
  RPC calls/subscriptions, `T3.WebSocket` for raw media frames, and `T3.CLI` for the installed executable. Credentials
  and context are interface-specific. The catalogs describe a pinned upstream
  revision; `T3.Catalog.discover/1` reports a connected MCP server's actual tools.
  Wire maps retain T3's string keys and server-side input validation.
  """
  defdelegate new(opts), to: T3.Client
  defdelegate connect(client), to: T3.Client
  defdelegate close(client), to: T3.Client
  defdelegate list_tools(client), to: T3.Client
  defdelegate call_tool(client, name, arguments \\ %{}), to: T3.Client
  defdelegate discover(client), to: T3.Catalog

  @doc """
  Bind a project ID to an MCP client. Optional `:connect` and `:on_event`
  callbacks supply defaults for `subscribe/2`. No network request is made.
  """
  @spec project(T3.Client.t(), String.t(), keyword()) :: T3.Project.t()
  defdelegate project(client, project_id, opts \\ []), to: T3.Project, as: :new

  @doc """
  Launch one run in a new project thread using the project's default model.
  Requires MCP operate access. To choose a model explicitly, pass
  `"modelSelection"` to `T3.Threads.launch/2`.

  Pass `:title` to override the first 80 characters of the prompt's first line.
  Use `:output_schema` for structured results and `:client_request_id` for a
  stable retry key. A lost reply can mean the run started. The SDK never
  retries launch. Reuse the same key if you retry.
  """
  @spec start_thread(T3.Project.t(), String.t(), keyword()) ::
          {:ok, T3.Thread.t()} | {:error, T3.Error.t()}
  defdelegate start_thread(project, message, opts \\ []), to: T3.Thread, as: :start

  @doc "Track a known thread and run without launching work or connecting to T3."
  @spec thread(T3.Project.t(), String.t(), String.t()) :: T3.Thread.t()
  defdelegate thread(project, thread_id, run_id), to: T3.Thread, as: :attach

  @doc """
  Wait for this run with a total `:timeout` in milliseconds (default 30,000).

  Set `:until_output` or `:until_delegated_work_settled` to wait for those
  conditions too. Waits follow restarts, so the returned `run_id` can differ
  from the original. Check `T3.Thread.Result.status` even after a successful wait.

  Shorter server waits repeat until the deadline. A timeout error has code
  `:next` with server instructions in `details["next"]`, or code `:deadline` or
  `:transport` with nil details. A timeout never cancels the run.
  """
  @spec await(T3.Thread.t(), keyword()) :: {:ok, T3.Thread.Result.t()} | {:error, T3.Error.t()}
  defdelegate await(thread, opts \\ []), to: T3.Thread

  @doc """
  Request interruption of this specific run. Accepts `:reason` and
  `:client_request_id`. A terminal status for the original run can be returned
  while a restart continues. To interrupt the continuation, use its run ID.
  """
  @spec cancel(T3.Thread.t(), keyword()) :: {:ok, T3.Thread.Result.t()} | {:error, T3.Error.t()}
  defdelegate cancel(thread, opts \\ []), to: T3.Thread

  @doc """
  Start a linked `T3.RPC.Reader` for the thread. Connection is asynchronous.

  Pass a thread ID and both callbacks to follow the thread across runs
  without an MCP client, project or run ID. A `T3.Thread` handle can also
  supply callback defaults from its project.

      T3.subscribe(thread_id, connect: &MyApp.connect/0, on_event: &MyApp.on_event/1)

  `:connect` returns `{:ok, rpc_options}` on each connection attempt. Supply
  read-only credentials and use only read-only RPCs for optional health checks.
  The reader requests a `synchronized` marker after the initial snapshot or replay.

  `:on_event` receives `{:status, status}` and `{:chunk, key, values}`.
  The key defaults to the thread ID. Pass `:key` to customize it for both
  chunks and cursor callbacks without changing the thread on the wire.
  Return `:ok` after consuming a chunk, or `{:error, :busy}` to defer it.
  The reader resumes from the last accepted sequence on reconnect. After
  five retries without an acknowledged chunk, it reports
  `{:status, {:stopped, %{stage: stage, reason: reason}}}` and exits normally.
  Set `:max_reconnects` to a nonnegative integer or `:infinity` to override.

  Accepts the name, cursor, backoff, health check and consumer retry options
  of `T3.RPC.Reader`. Use `T3.Thread.subscription_spec/2` for supervision.
  """
  @spec subscribe(T3.Thread.t() | String.t(), [T3.Thread.subscription_option()]) ::
          GenServer.on_start()
  defdelegate subscribe(thread_or_id, opts \\ []), to: T3.Thread

  @doc """
  Stop a thread reader by PID or registered name. Safe to repeat. The run continues.

  Wait up to `timeout` milliseconds (default 5,000). If a callback is blocked,
  return a timeout error. The queued stop can complete after the callback returns.
  """
  @spec unsubscribe(GenServer.server(), pos_integer()) :: :ok | {:error, T3.Error.t()}
  def unsubscribe(reader, timeout \\ 5_000) when is_integer(timeout) and timeout > 0 do
    case GenServer.whereis(reader) do
      nil ->
        :ok

      server ->
        # A linked reader can fail while processing its last callback. Detach
        # before requesting shutdown so that failure cannot kill the caller.
        if is_pid(server), do: Process.unlink(server)
        GenServer.stop(server, :normal, timeout)
    end
  catch
    :exit, {:noproc, _} ->
      :ok

    :exit, {:timeout, _} ->
      {:error, %T3.Error{kind: :timeout, message: "reader shutdown timed out"}}

    :exit, _ ->
      {:error, %T3.Error{kind: :closed, message: "reader failed during shutdown"}}
  end

  @doc "Known operation inventories. This does not probe a server or execute CLI commands."
  def interfaces do
    %{
      mcp: T3.Catalog.tools(),
      http: T3.HTTP.endpoints(),
      http_raw: T3.HTTP.raw_endpoints(),
      rpc: T3.RPC.Catalog.methods(),
      web_socket: T3.WebSocket.Routes.all(),
      cli: T3.CLI.families()
    }
  end
end
