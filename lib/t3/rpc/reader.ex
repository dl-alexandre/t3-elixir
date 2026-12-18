defmodule T3.RPC.Reader do
  @moduledoc """
  Supervised owner of reconnecting, read-only RPC subscriptions.

  Add this child to your application's supervisor. `:connect` is a zero-arity
  function returning `{:ok, rpc_options}` and is called on every connection
  attempt, so tickets can be freshly minted and local credentials renewed.
  `:streams` contains maps with `:key`, `:method`, optional `:payload`, and optional
  `:catch_up` (`{method, payload}`). Only explicitly configured catch-up reads are
  repeated; arbitrary RPC commands are never replayed.

  `:on_event` is a synchronous function receiving `{:snapshot, key, value}`,
  `{:chunk, key, values}`, or `{:status, status}`. It must return `:ok` after the
  data is consumed; only then is the chunk acknowledged. A callback failure stops
  this child so its supervisor can restart it. Do not block indefinitely or send
  unbounded messages to a slower consumer from this callback.

  Catch-up reads run before subscriptions on each connection. Without a resume
  cursor, T3's shell/thread streams start with an authoritative snapshot,
  covering changes between the read and subscription. Other protocols need their own cursor/snapshot strategy.
  Snapshots/events can repeat across reconnects; reducers must tolerate duplicates.
  Opt in to best-effort server replay with `resume: true` on shell/thread stream
  maps. Committed sequences are injected as `afterSequence` on reconnect.
  `:load_cursor` (`fn key -> integer_or_nil end`) and `:save_cursor`
  (`fn key, sequence -> :ok end`) can persist checkpoints across process restarts.
  Checkpoints advance after consumption and before ACK; storage/callback failure
  stops this child. Replay may coalesce or fall back to a snapshot: this is not
  durable audit/billing history. `payload` and catch-up payloads may also be
  functions of the last committed sequence, preserving arbitrary supported wire
  options without inventing cursor fields on snapshot-only reads.

  A chunk callback may return `{:error, :busy}` only when it has consumed none
  of that chunk, to defer consumption and withhold its ACK. It is retried every `:consumer_retry_interval` (default 100 ms), keeping
  the reader responsive. At most one deferred chunk per configured subscription
  is retained. Chunks the server sends meanwhile wait, unacknowledged and not
  offered to the callback, in `T3.RPC`'s bounded per-subscription queue, so they
  are consumed in order and cursors advance only as each chunk is accepted. A
  stream completion is likewise held until the deferred chunk is accepted.
  This pairs with `T3.RPC.WorkQueue.enqueue/2` for optional asynchronous processing.
  Queue admission ACKs before execution and is not durable. Catch-up/status
  callbacks must still return `:ok` promptly.

  There is no durable delivery guarantee for intermediate events while offline.
  Both stream completion and transport failure trigger reconnect. Backoff is
  exponential with jitter, bounded by `:min_backoff` (500 ms) and `:max_backoff`
  (30 seconds). A successfully consumed chunk resets it. `:jitter` defaults to
  0.2 (set zero in deterministic tests).

  `:max_reconnects` limits consecutive reconnection attempts without an
  acknowledged chunk. The default is `:infinity`. Zero disables retries.
  When the budget runs out, the reader delivers
  `{:status, {:stopped, %{stage: stage, reason: reason}}}` and exits normally.
  A finite limit uses a transient child spec so supervision honors that stop.

  Set `:health_check` to a read-only `{method, payload}` to detect half-open idle
  connections. It runs every `:health_interval` (30 seconds), with a
  `:health_timeout` (5 seconds). A failed probe reconnects. Disabled by default.

  The `[:t3, :rpc, :reader, :status]` telemetry event reports `:connected`,
  `:reconnecting` or `:stopped`. Reconnects include the scheduled `:delay_ms`
  measurement. Both retries and exhausted retries include `:stage` and
  `:reason` metadata. Reasons use a fixed set of categories.
  Provider errors, server messages, stream identifiers and credentials are omitted.

  `[:t3, :rpc, :reader, :timing]` reports `:duration` in native time units.
  Metadata includes `:stage` (credentials, connect, establish or synchronize),
  `:stream` (connection, shell, thread or other), and `:outcome` (ok or error).
  Synchronization runs from subscription setup until ACK of the first requested
  marker, including consumer delays, or a reconnect. Credential providers
  run synchronously and can delay status calls.

  See the board integration guide for a complete supervision example. Credentials
  and callback state are omitted from process status output.
  """
  use GenServer
  alias T3.RPC

  @typedoc "Events delivered by the high-level shell and thread subscriptions."
  @type subscription_event ::
          {:chunk, key :: term(), values :: [term()]}
          | {:status, :connected | :disconnected | {:stopped, %{stage: atom(), reason: atom()}}}

  @typedoc "Common high-level shell and thread subscription options."
  @type subscription_option ::
          {:connect, (-> {:ok, keyword()} | {:error, term()})}
          | {:on_event, (subscription_event() -> :ok | {:error, :busy})}
          | {:key, term()}
          | {:name, GenServer.name()}
          | {:max_reconnects, non_neg_integer() | :infinity}
          | {:min_backoff, pos_integer()}
          | {:max_backoff, pos_integer()}
          | {:jitter, number()}
          | {:health_check, {String.t(), map()} | nil}
          | {:health_interval, pos_integer()}
          | {:health_timeout, pos_integer()}
          | {:consumer_retry_interval, pos_integer()}

  @typedoc "Checkpoint hooks for a resumable subscription."
  @type cursor_option ::
          {:load_cursor, (term() -> T3.RPC.Cursor.t())}
          | {:save_cursor, (term(), non_neg_integer() -> :ok)}

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    spec = super(opts)

    if Keyword.get(opts, :max_reconnects, :infinity) == :infinity,
      do: spec,
      else: Map.put(spec, :restart, :transient)
  end

  @subscription_options [
    :connect,
    :on_event,
    :name,
    :min_backoff,
    :max_backoff,
    :jitter,
    :health_check,
    :health_interval,
    :health_timeout,
    :consumer_retry_interval,
    :max_reconnects
  ]

  # Both high-level subscriptions own the wire stream. Only resumable
  # subscriptions can consume or persist a cursor.
  @doc false
  @spec subscription_options(map(), keyword()) :: {:ok, keyword()} | {:error, T3.Error.t()}
  def subscription_options(stream, opts) do
    {key, opts} = Keyword.pop(opts, :key, stream.key)
    cursors = if Map.get(stream, :resume, false), do: [:load_cursor, :save_cursor], else: []

    opts = Keyword.validate!(opts, cursors ++ @subscription_options)
    validate_health_check!(opts[:health_check])

    if is_function(opts[:connect], 0) and is_function(opts[:on_event], 1) do
      {:ok, Keyword.put(opts, :streams, [%{stream | key: key}])}
    else
      {:error,
       %T3.Error{
         kind: :configuration,
         message: "subscription requires :connect and :on_event callbacks"
       }}
    end
  end

  # Health checks repeat after reconnect. Never dispatch a thread command as a probe.
  defp validate_health_check!({method, _})
       when method in ~w(orchestration.dispatchCommand orchestration.launchThread
                         orchestration.forceStopThread orchestration.stopWorkflow) do
    raise ArgumentError, "expected a read-only :health_check"
  end

  defp validate_health_check!(_), do: :ok

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {server_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, server_opts)
  end

  @doc "Return `:connected` or `:disconnected` without exposing connection credentials."
  @spec status(GenServer.server()) :: :connected | :disconnected
  def status(server), do: GenServer.call(server, :status)

  @doc "Return committed per-stream sequence cursors (only for resume-enabled streams)."
  @spec cursors(GenServer.server()) :: map()
  def cursors(server), do: GenServer.call(server, :cursors)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    connect = Keyword.fetch!(opts, :connect)
    callback = Keyword.fetch!(opts, :on_event)
    streams = Keyword.fetch!(opts, :streams)
    min = Keyword.get(opts, :min_backoff, 500)
    max = Keyword.get(opts, :max_backoff, 30_000)
    jitter = Keyword.get(opts, :jitter, 0.2)
    max_reconnects = Keyword.get(opts, :max_reconnects, :infinity)
    health = Keyword.get(opts, :health_check)
    interval = Keyword.get(opts, :health_interval, 30_000)
    health_timeout = Keyword.get(opts, :health_timeout, 5_000)
    load_cursor = Keyword.get(opts, :load_cursor, fn _key -> nil end)
    save_cursor = Keyword.get(opts, :save_cursor, fn _key, _sequence -> :ok end)
    consumer_retry = Keyword.get(opts, :consumer_retry_interval, 100)

    if is_function(connect, 0) and is_function(callback, 1) and is_list(streams) and
         streams != [] and Enum.all?(streams, &valid_stream?/1) and
         length(Enum.uniq_by(streams, & &1.key)) == length(streams) and
         is_integer(min) and min > 0 and is_integer(max) and max >= min and
         is_number(jitter) and jitter >= 0 and jitter <= 1 and
         (max_reconnects == :infinity or (is_integer(max_reconnects) and max_reconnects >= 0)) and
         valid_health?(health) and is_integer(interval) and interval > 0 and
         is_integer(health_timeout) and health_timeout > 0 and
         is_function(load_cursor, 1) and is_function(save_cursor, 2) and
         is_integer(consumer_retry) and consumer_retry > 0 do
      state = %{
        connect: connect,
        callback: callback,
        streams: streams,
        rpc: nil,
        ids: %{},
        syncing: %{},
        timer: nil,
        min: min,
        max: max,
        delay: min,
        reconnects: 0,
        max_reconnects: max_reconnects,
        jitter: jitter,
        health: health,
        health_interval: interval,
        health_timeout: health_timeout,
        cursors: initial_cursors(streams, load_cursor),
        save_cursor: save_cursor,
        deferred: %{},
        drain_timer: nil,
        consumer_retry: consumer_retry
      }

      {:ok, schedule(state, 0)}
    else
      {:stop, %T3.Error{kind: :configuration, message: "invalid RPC reader configuration"}}
    end
  end

  @impl true
  def handle_call(:status, _, state),
    do: {:reply, if(state.rpc, do: :connected, else: :disconnected), state}

  def handle_call(:cursors, _, state), do: {:reply, state.cursors, state}

  @impl true
  def handle_info({:connect, marker}, %{timer: {_, marker}} = state) do
    state = %{state | timer: nil}

    case timed(:credentials, :connection, state.connect) do
      {:ok, opts} when is_list(opts) ->
        open = fn -> RPC.start_link(Keyword.put(opts, :owner, self())) end

        case timed(:connect, :connection, open) do
          {:ok, rpc} ->
            state = %{state | rpc: rpc}

            case establish(state) do
              {:ok, state} ->
                schedule_health(state)
                :ok = state.callback.({:status, :connected})
                telemetry_status(:connected)
                {:noreply, state}

              {:error, reason, state} ->
                retry(state, :establish, reason)
            end

          {:error, reason} ->
            retry(state, :connect, reason)
        end

      {:error, reason} ->
        retry(state, :credentials, reason)
    end
  end

  def handle_info({:health, rpc}, %{rpc: rpc, health: {method, payload}} = state)
      when is_pid(rpc) do
    case RPC.call(rpc, method, payload, timeout: state.health_timeout) do
      {:ok, _} ->
        schedule_health(state)
        {:noreply, state}

      {:error, reason} ->
        retry(state, :health_check, reason)
    end
  end

  def handle_info({:t3_rpc, id, {:chunk, values}}, state) do
    case Map.fetch(state.ids, id) do
      {:ok, key} -> consume_chunk(state, id, key, values)
      :error -> {:noreply, state}
    end
  end

  def handle_info({:drain, marker}, %{drain_timer: {_, marker}} = state) do
    state = %{state | drain_timer: nil}

    Enum.reduce_while(state.deferred, {:noreply, state}, fn {id, {key, values}},
                                                            {:noreply, acc} ->
      case consume_chunk(acc, id, key, values) do
        {:stop, _, _} = stop -> {:halt, stop}
        {:noreply, %{rpc: nil} = next} -> {:halt, {:noreply, next}}
        result -> {:cont, result}
      end
    end)
  end

  def handle_info({:t3_rpc, id, {kind, value}}, state) when kind in [:done, :error] do
    if Map.has_key?(state.ids, id) do
      reason = if kind == :done, do: :completed, else: value
      retry(state, :stream, reason)
    else
      {:noreply, state}
    end
  end

  def handle_info({:EXIT, rpc, _}, %{rpc: rpc} = state) when is_pid(rpc),
    do: retry(state, :connection, :closed)

  def handle_info(_, state), do: {:noreply, state}

  defp establish(state) do
    Enum.reduce_while(state.streams, {:ok, state}, fn stream, {:ok, acc} ->
      cursor = Map.get(acc.cursors, stream.key)
      payload = subscription_payload(stream, cursor)

      kind = stream_kind(stream.method)

      open = fn ->
        with :ok <- catch_up(acc, stream), do: RPC.subscribe(acc.rpc, stream.method, payload)
      end

      case timed(:establish, kind, open) do
        {:ok, id} ->
          syncing =
            if kind != :other and match?(%{"requestCompletionMarker" => true}, payload),
              do: Map.put(acc.syncing, id, {kind, System.monotonic_time()}),
              else: acc.syncing

          {:cont, {:ok, %{acc | ids: Map.put(acc.ids, id, stream.key), syncing: syncing}}}

        {:error, reason} ->
          {:halt, {:error, reason, acc}}
      end
    end)
  end

  defp catch_up(state, %{catch_up: {method, payload}, key: key}) do
    payload = resolve_payload(payload, Map.get(state.cursors, key))

    with {:ok, value} <- RPC.call(state.rpc, method, payload) do
      :ok = state.callback.({:snapshot, key, value})
    end
  end

  defp catch_up(_, _), do: :ok

  defp retry(state, stage, reason) do
    close(state)
    # close/1 waits for the old RPC process to stop before discarding its messages.
    # Its request IDs may be reused by the next connection.
    flush_old_messages()
    if state.drain_timer, do: Process.cancel_timer(elem(state.drain_timer, 0))
    for {_, {kind, start}} <- state.syncing, do: timing(:synchronize, kind, start, :error)
    state = %{state | rpc: nil, ids: %{}, syncing: %{}, deferred: %{}, drain_timer: nil}
    failure = %{stage: stage, reason: reason_kind(reason)}

    if state.reconnects == state.max_reconnects do
      telemetry_status(:stopped, %{}, failure)
      :ok = state.callback.({:status, {:stopped, failure}})
      {:stop, :normal, state}
    else
      :ok = state.callback.({:status, :disconnected})
      spread = round(state.delay * state.jitter)
      delay = state.delay + if(spread > 0, do: :rand.uniform(spread + 1) - 1, else: 0)
      delay = min(delay, state.max)
      telemetry_status(:reconnecting, %{delay_ms: delay}, failure)
      next = %{state | reconnects: state.reconnects + 1, delay: min(state.delay * 2, state.max)}
      {:noreply, schedule(next, delay)}
    end
  end

  defp schedule(state, delay) do
    marker = make_ref()
    timer = Process.send_after(self(), {:connect, marker}, delay)
    %{state | timer: {timer, marker}}
  end

  defp close(%{rpc: rpc}) when is_pid(rpc), do: RPC.close(rpc)
  defp close(_), do: :ok

  defp flush_old_messages do
    receive do
      {:t3_rpc, _, _} -> flush_old_messages()
    after
      0 -> :ok
    end
  end

  defp consume_chunk(state, id, key, values) do
    case state.callback.({:chunk, key, values}) do
      :ok ->
        state = commit_cursor(state, key, values)

        case RPC.ack(state.rpc, id) do
          :ok ->
            state = synchronized(state, id, values)

            {:noreply,
             %{state | delay: state.min, reconnects: 0, deferred: Map.delete(state.deferred, id)}}

          {:error, reason} ->
            retry(state, :ack, reason)
        end

      {:error, :busy} ->
        state = %{state | deferred: Map.put(state.deferred, id, {key, values})}
        {:noreply, schedule_drain(state)}
    end
  end

  defp synchronized(state, id, values) do
    with {:ok, {kind, start}} <- Map.fetch(state.syncing, id),
         true <- Enum.any?(values, &match?(%{"kind" => "synchronized"}, &1)) do
      timing(:synchronize, kind, start, :ok)
      %{state | syncing: Map.delete(state.syncing, id)}
    else
      _ -> state
    end
  end

  defp stream_kind("orchestration.subscribeThread"), do: :thread
  defp stream_kind("orchestration.subscribeShell"), do: :shell
  defp stream_kind(_), do: :other

  defp timed(stage, kind, fun) do
    start = System.monotonic_time()

    try do
      result = fun.()
      timing(stage, kind, start, if(match?({:ok, _}, result), do: :ok, else: :error))
      result
    catch
      type, reason ->
        timing(stage, kind, start, :error)
        :erlang.raise(type, reason, __STACKTRACE__)
    end
  end

  defp timing(stage, kind, start, outcome) do
    :telemetry.execute(
      [:t3, :rpc, :reader, :timing],
      %{duration: System.monotonic_time() - start},
      %{stage: stage, stream: kind, outcome: outcome}
    )
  end

  defp schedule_drain(%{drain_timer: nil} = state) do
    marker = make_ref()
    timer = Process.send_after(self(), {:drain, marker}, state.consumer_retry)
    %{state | drain_timer: {timer, marker}}
  end

  defp schedule_drain(state), do: state

  defp commit_cursor(state, key, values) do
    if Map.has_key?(state.cursors, key) do
      previous = state.cursors[key]
      next = T3.RPC.Cursor.advance(previous, values)

      if next != previous do
        :ok = state.save_cursor.(key, next)
        %{state | cursors: Map.put(state.cursors, key, next)}
      else
        state
      end
    else
      state
    end
  end

  defp initial_cursors(streams, load) do
    Map.new(
      for stream <- streams, Map.get(stream, :resume, false) do
        loaded = load.(stream.key)

        seed =
          if is_nil(loaded),
            do: Map.get(resolve_payload(Map.get(stream, :payload, %{}), nil), "afterSequence"),
            else: loaded

        if not is_nil(seed) and not (is_integer(seed) and seed >= 0),
          do: raise(ArgumentError, "cursor must be a nonnegative integer or nil")

        {stream.key, seed}
      end
    )
  end

  defp subscription_payload(stream, cursor) do
    payload = resolve_payload(Map.get(stream, :payload, %{}), cursor)

    if Map.get(stream, :resume, false) and not is_nil(cursor),
      do: Map.put(payload, "afterSequence", cursor),
      else: payload
  end

  defp resolve_payload(payload, _cursor) when is_map(payload), do: payload
  defp resolve_payload(builder, cursor) when is_function(builder, 1), do: builder.(cursor)

  defp valid_payload?(payload), do: is_map(payload) or is_function(payload, 1)

  defp valid_stream?(%{key: _, method: method} = stream) when is_binary(method) do
    resume = Map.get(stream, :resume, false)

    readable?(method) and valid_payload?(Map.get(stream, :payload, %{})) and is_boolean(resume) and
      (not resume or method in ["orchestration.subscribeShell", "orchestration.subscribeThread"]) and
      case Map.get(stream, :catch_up) do
        nil -> true
        {read, payload} -> readable?(read) and valid_payload?(payload)
        _ -> false
      end
  end

  defp valid_stream?(_), do: false

  # These command endpoints must never be replayed on reconnect or health ticks.
  defp readable?(method),
    do:
      is_binary(method) and
        method not in ["orchestration.launchThread", "orchestration.dispatchCommand"]

  defp valid_health?(nil), do: true
  defp valid_health?({method, payload}), do: readable?(method) and is_map(payload)
  defp valid_health?(_), do: false

  defp reason_kind(%T3.Error{kind: kind}), do: reason_kind(kind)

  defp reason_kind(kind)
       when kind in [
              :closed,
              :completed,
              :configuration,
              :http,
              :local_auth,
              :overloaded,
              :protocol,
              :rpc,
              :timeout,
              :transport
            ],
       do: kind

  defp reason_kind(_), do: :unknown

  defp telemetry_status(status, measurements \\ %{}, metadata \\ %{}) do
    :telemetry.execute(
      [:t3, :rpc, :reader, :status],
      Map.put(measurements, :count, 1),
      Map.put(metadata, :status, status)
    )
  end

  defp schedule_health(%{health: nil}), do: :ok

  defp schedule_health(state),
    do: Process.send_after(self(), {:health, state.rpc}, state.health_interval)

  @impl true
  def terminate(_, state), do: close(state)

  @impl true
  def format_status(status),
    do: %{status | state: %{reader: :redacted}, message: :redacted, reason: :redacted}
end
