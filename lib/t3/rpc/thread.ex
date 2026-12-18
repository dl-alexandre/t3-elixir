defmodule T3.RPC.Thread do
  @moduledoc """
  Explicit native thread writes on a caller-owned RPC connection.

  Each helper sends at most one request. Choose stable IDs before calling and
  keep them with the intended payload. No retries, ID generation or replay.
  A command ID alone does not guarantee exactly-once execution. Reconcile
  ambiguous outcomes against authoritative state before deciding what to do.
  These functions do not authorize operations or select a host or provider.

  Returns the original string-keyed success map. Invalid local arguments return
  a configuration error. An already absent local connection returns
  `code: :not_sent`. A lost or malformed reply carries `code: :outcome_unknown`.
  Typed failures retain their RPC details. A launch can fail after state
  has changed. Check the thread before retrying. Details can be sensitive.
  Use `T3.RPC.Methods` for advanced payloads outside this subset.
  """
  alias T3.Error
  alias T3.RPC.Methods

  @type result :: {:ok, map()} | {:error, Error.t()}
  @type mode ::
          :defer_start
          | :queue_after_active
          | :start_immediately
          | {:steer_active | :restart_active, String.t()}
  @type common_option :: {:command_id, String.t()} | {:timeout, timeout()}
  @type launch_option ::
          common_option()
          | {:project_id, String.t()}
          | {:title, String.t()}
          | {:model_selection, map()}
          | {:runtime_mode, String.t()}
          | {:interaction_mode, String.t()}
          | {:workspace_strategy, map()}
          | {:thread_id, String.t()}
          | {:reuse_existing_thread, boolean()}
          | {:creation_source, String.t()}
          | {:generate_title, boolean()}
          | {:initial_message, map()}
  @type dispatch_option ::
          common_option()
          | {:message_id, String.t()}
          | {:mode, mode()}
          | {:created_by, String.t()}
          | {:creation_source, String.t()}
          | {:attachments, [map()]}
  @type settle_option ::
          common_option() | {:expected_latest_run_id, String.t()} | {:settled_at, String.t()}

  @sources ~w(web mobile mcp provider server)

  @launch_fields [
    project_id: "projectId",
    title: "title",
    model_selection: "modelSelection",
    runtime_mode: "runtimeMode",
    interaction_mode: "interactionMode",
    workspace_strategy: "workspaceStrategy",
    thread_id: "threadId",
    reuse_existing_thread: "reuseExistingThread",
    creation_source: "creationSource",
    generate_title: "generateTitle",
    initial_message: "initialMessage"
  ]

  @doc """
  Launch a thread. Requires command and project IDs, title, model selection,
  runtime mode, interaction mode and workspace strategy. Nested values must
  be JSON data with string keys. An optional initial message must include a stable `"messageId"`,
  `"text"` and `"attachments"`. Reuse requires an explicit thread ID.
  Checks the returned thread, projection and any reported project ID.
  """
  @spec launch(GenServer.server(), [launch_option()]) :: result()
  def launch(rpc, opts) do
    if valid_launch?(opts) do
      payload = wire_fields(%{"commandId" => opts[:command_id]}, opts, @launch_fields)

      write(
        rpc,
        &Methods.orchestration_launch_thread/3,
        payload,
        opts,
        &launch_result?(&1, payload)
      )
    else
      invalid(:launch)
    end
  end

  defp valid_launch?(opts) do
    valid?(opts, Keyword.keys(@launch_fields)) and id?(opts[:project_id]) and text?(opts[:title]) and
      model?(opts[:model_selection]) and json?(opts[:model_selection]) and
      workspace?(opts[:workspace_strategy]) and json?(opts[:workspace_strategy]) and
      opts[:runtime_mode] in ~w(approval-required auto-accept-edits auto full-access) and
      opts[:interaction_mode] in ~w(default plan) and
      optional?(opts, :thread_id, &id?/1) and
      optional?(opts, :creation_source, &(&1 in @sources)) and
      optional?(opts, :initial_message, &message?/1) and
      optional?(opts, :reuse_existing_thread, &is_boolean/1) and
      (opts[:reuse_existing_thread] != true or id?(opts[:thread_id])) and
      optional?(opts, :generate_title, &is_boolean/1)
  end

  @doc """
  Dispatch a message using explicit `:command_id`, `:message_id`, `:mode`,
  `:created_by` and `:creation_source`. Steer and restart take a target run in
  the mode tuple. The returned sequence does not identify a thread or run.
  """
  @spec dispatch(GenServer.server(), String.t(), String.t(), [dispatch_option()]) :: result()
  def dispatch(rpc, thread_id, text, opts) do
    with true <- valid?(opts, [:message_id, :mode, :created_by, :creation_source, :attachments]),
         true <- id?(thread_id) and id?(opts[:message_id]),
         true <- opts[:created_by] in ~w(user agent system) and opts[:creation_source] in @sources,
         %{} = mode <- dispatch_mode(opts[:mode]),
         message = %{
           "messageId" => opts[:message_id],
           "text" => text,
           "attachments" => Keyword.get(opts, :attachments, [])
         },
         true <- message?(message) do
      command =
        Map.merge(message, %{
          "type" => "message.dispatch",
          "threadId" => thread_id,
          "commandId" => opts[:command_id],
          "createdBy" => opts[:created_by],
          "creationSource" => opts[:creation_source],
          "dispatchMode" => mode
        })

      command(rpc, command, opts)
    else
      _ -> invalid(:dispatch)
    end
  end

  @doc """
  Explicitly settle a thread with a stable `:command_id`. Pass
  `:expected_latest_run_id` to guard against a changed run and optionally
  `:settled_at` as an ISO 8601 instant, sent in UTC. The reply confirms only a sequence.
  """
  @spec settle(GenServer.server(), String.t(), [settle_option()]) :: result()
  def settle(rpc, thread_id, opts) do
    with true <- valid?(opts, [:expected_latest_run_id, :settled_at]) and id?(thread_id),
         true <- optional?(opts, :expected_latest_run_id, &id?/1),
         {:ok, opts} <- normalize_settled_at(opts) do
      payload =
        %{"type" => "thread.settle", "threadId" => thread_id, "commandId" => opts[:command_id]}
        |> wire_fields(opts,
          expected_latest_run_id: "expectedLatestRunId",
          settled_at: "settledAt"
        )

      command(rpc, payload, opts)
    else
      _ -> invalid(:settle)
    end
  end

  defp normalize_settled_at(opts) do
    case Keyword.fetch(opts, :settled_at) do
      :error ->
        {:ok, opts}

      {:ok, time} when is_binary(time) ->
        with {:ok, instant, _} <- DateTime.from_iso8601(time) do
          {:ok, Keyword.put(opts, :settled_at, DateTime.to_iso8601(instant))}
        end

      _ ->
        :error
    end
  end

  defp command(rpc, payload, opts) do
    write(rpc, &Methods.orchestration_dispatch_command/3, payload, opts, fn reply ->
      sequence?(reply) and Map.get(reply, "threadId", payload["threadId"]) == payload["threadId"]
    end)
  end

  # Only absence observed before invoking the transport proves no send.
  # A concurrent exit or a lost reply remains ambiguous.
  defp write(rpc, method, payload, opts, validator) do
    target = GenServer.whereis(rpc)

    if is_nil(target) or
         (is_pid(target) and node(target) == node() and not Process.alive?(target)) do
      {:error, %Error{kind: :closed, code: :not_sent, message: "RPC connection is closed"}}
    else
      method.(target, payload, Keyword.take(opts, [:timeout])) |> verify(validator)
    end
  end

  defp dispatch_mode(mode) when mode in [:defer_start, :queue_after_active, :start_immediately],
    do: %{"type" => Atom.to_string(mode)}

  defp dispatch_mode({mode, run}) when mode in [:restart_active, :steer_active] do
    if id?(run), do: %{"type" => Atom.to_string(mode), "targetRunId" => run}
  end

  defp dispatch_mode(_), do: nil

  defp valid?(opts, keys) do
    Keyword.keyword?(opts) and
      match?({:ok, _}, Keyword.validate(opts, [:command_id, :timeout | keys])) and
      id?(opts[:command_id]) and
      optional?(opts, :timeout, &(&1 == :infinity or &1 in 1..4_294_967_295))
  end

  defp optional?(opts, key, validate), do: not Keyword.has_key?(opts, key) or validate.(opts[key])

  defp wire_fields(payload, opts, keys) do
    for {key, field} <- keys, Keyword.has_key?(opts, key), into: payload, do: {field, opts[key]}
  end

  defp id?(id), do: text?(id) and id == String.trim(id)
  defp text?(s), do: is_binary(s) and String.valid?(s) and String.trim(s) != ""
  defp model?(%{"instanceId" => instance, "model" => model}), do: id?(instance) and id?(model)
  defp model?(_), do: false
  defp workspace?(%{"type" => "root"}), do: true
  defp workspace?(%{"type" => "worktree", "baseRef" => ref}), do: id?(ref)
  defp workspace?(%{"type" => "existing_worktree", "worktreePath" => path}), do: id?(path)
  defp workspace?(_), do: false

  defp message?(%{"messageId" => id, "text" => text, "attachments" => attachments} = message) do
    id?(id) and is_binary(text) and is_list(attachments) and
      Enum.all?(attachments, &is_map/1) and (text?(text) or attachments != []) and json?(message)
  end

  defp message?(_), do: false

  # An atom and a binary can encode as the same JSON key. Reject aliases
  # before a different value from the one validated above can reach the wire.
  defp json?(value) when is_map(value) and not is_struct(value) do
    Enum.all?(value, fn {key, item} -> is_binary(key) and String.valid?(key) and json?(item) end)
  end

  defp json?(value) when is_list(value), do: Enum.all?(value, &json?/1)
  defp json?(value) when is_binary(value), do: String.valid?(value)
  defp json?(value), do: is_number(value) or is_boolean(value) or is_nil(value)

  defp launch_result?(
         %{
           "threadId" => id,
           "projection" => %{"thread" => %{"id" => id} = thread},
           "resumed" => resumed
         } = reply,
         payload
       ) do
    id?(id) and Map.get(payload, "threadId", id) == id and is_boolean(resumed) and
      Map.get(thread, "projectId", payload["projectId"]) == payload["projectId"] and
      (not Map.has_key?(reply, "sequence") or sequence?(reply))
  end

  defp launch_result?(_, _), do: false
  defp sequence?(%{"sequence" => sequence}), do: is_integer(sequence) and sequence >= 0
  defp sequence?(_), do: false

  defp verify({:ok, value} = result, validator) do
    if validator.(value), do: result, else: unknown(:protocol, value)
  end

  defp verify({:error, %Error{kind: kind} = error}, _)
       when kind in [:timeout, :transport, :closed, :protocol],
       do: unknown(kind, error)

  # A single declared failure is a server response. Defects, interruptions
  # and malformed or mixed causes give no reliable indication of commitment.
  defp verify(
         {:error, %Error{kind: :rpc, details: [%{"_tag" => "Fail", "error" => %{"_tag" => tag}}]}} =
           result,
         _
       )
       when is_binary(tag) and tag != "", do: result

  defp verify({:error, %Error{kind: :rpc} = error}, _), do: unknown(:rpc, error)

  defp verify(result, _), do: result

  defp unknown(kind, details),
    do:
      {:error,
       %Error{
         kind: kind,
         code: :outcome_unknown,
         message: "Native command outcome unknown",
         details: details
       }}

  defp invalid(operation),
    do:
      {:error,
       %Error{
         kind: :configuration,
         code: :invalid_command,
         message: "Invalid native #{operation} arguments"
       }}
end
