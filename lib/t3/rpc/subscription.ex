defmodule T3.RPC.Subscription do
  @moduledoc """
  Pure accounting for one reader key, environment and filter set. The caller
  serializes transitions, stamps work **at ingress** with increasing integer
  generations, and owns all storage, recovery and ACK decisions.

  Start a generation before its first callback (raw catch-up can precede
  connection). Send `{:begin, generation}` for each new one. Wrap all other
  events as `{generation, event}`. Pass Reader status tuples unchanged inside
  that wrapper. After successful admission pass `{:admitted, original_chunk}`.
  Keep the returned ticket with that work. Submit `{:applied, ticket}` once
  the batch was applied, in order. The state never retains a chunk.

  `:begin_required` means an attempt to connect or admit work lacks an
  open generation. No ticket was issued. Resolve the generation at ingress
  before acknowledging the chunk. Never retag queued work from an old
  connection. Unknown events in the current generation raise ArgumentError.

  Use `:poll` to request a token. Gate every result, including timeouts and
  missing threads, with `{:poll_result, token}` before taking any action.
  Use `:invalidate` on removal or lost work. `:full` requests a drain,
  `:too_large` requests explicit reconciliation. Neither admits any input.

  `applied_sequence` describes local progress only. This helper never
  checkpoints, sends an ACK, chooses a reader or invokes the network.
  """
  alias T3.RPC.{Cursor, Stream}
  @enforce_keys [:stream, :generation]
  defstruct [
    :stream,
    :generation,
    :poll,
    :applied_sequence,
    connection: :connecting,
    baseline?: false,
    snapshot_received?: false,
    synchronized?: false,
    snapshot_required?: false,
    pending: 0,
    admitted: 0,
    revision: 0
  ]

  @opaque ticket :: {non_neg_integer(), pos_integer(), [Stream.signal()], Cursor.t()}
  @type token :: {non_neg_integer(), pos_integer()}
  @type t :: %__MODULE__{
          stream: :shell | :thread,
          generation: non_neg_integer(),
          connection: :connecting | :connected | :disconnected | :stopped,
          baseline?: boolean(),
          snapshot_received?: boolean(),
          synchronized?: boolean(),
          snapshot_required?: boolean(),
          pending: non_neg_integer(),
          admitted: non_neg_integer(),
          revision: non_neg_integer(),
          poll: token() | nil,
          applied_sequence: Cursor.t()
        }
  @type event ::
          {:status, :connected | :disconnected | {:stopped, term()}}
          | {:admitted, map() | list()}
          | {:applied, ticket()}
          | :full
          | :too_large
          | :invalidate
          | :poll
          | {:poll_result, token()}
  @type action ::
          :ignore
          | :begin_required
          | :drain
          | :reconcile
          | :request_snapshot
          | :accept_poll
          | {:poll, token()}
          | {:apply, ticket()}

  @doc "Set :baseline only when restoring the matching materialized cache."
  @spec new(keyword()) :: t()
  def new(opts) do
    opts = Keyword.validate!(opts, [:stream, generation: 0, baseline: false])
    stream = Keyword.fetch!(opts, :stream)
    gen = opts[:generation]

    unless stream in [:shell, :thread] and is_integer(gen) and gen >= 0 and
             is_boolean(opts[:baseline]),
           do: raise(ArgumentError, "invalid subscription options")

    %__MODULE__{stream: stream, generation: gen, baseline?: opts[:baseline]}
  end

  @doc "Connected, caught up and drained, with a valid baseline for this view."
  @spec ready?(t()) :: boolean()
  def ready?(%__MODULE__{} = state),
    do:
      state.connection == :connected and state.baseline? and
        state.synchronized? and not state.snapshot_required? and state.pending == 0

  @doc "Return the new state and ordered actions. Never apply stale work."
  @spec step(t(), {:begin, non_neg_integer()} | {non_neg_integer(), event()}) :: {t(), [action()]}
  def step(%__MODULE__{} = s, {:begin, g}) when is_integer(g) and g > s.generation do
    {s, actions} = disconnect(s, :connecting)
    {%{s | generation: g, admitted: 0, revision: 0}, actions}
  end

  def step(%__MODULE__{generation: g} = s, {g, event}), do: transition(s, event)

  def step(%__MODULE__{} = s, {g, _}) when is_integer(g) and g > s.generation,
    do: {s, [:begin_required]}

  def step(%__MODULE__{} = s, {_, _}), do: {s, [:ignore]}

  defp transition(s, :invalidate),
    do: {require_snapshot(%{s | pending: 0, poll: nil}), [:request_snapshot]}

  defp transition(%{pending: n} = s, :poll) when n > 0, do: {s, [:drain]}

  defp transition(s, :poll) do
    token = {s.generation, s.revision + 1}
    {%{s | poll: token, revision: s.revision + 1}, [{:poll, token}]}
  end

  defp transition(%{poll: token} = s, {:poll_result, token}) when not is_nil(token),
    do: {%{s | poll: nil}, [:accept_poll]}

  defp transition(s, {:poll_result, _}), do: {s, [:ignore]}

  defp transition(%{connection: status} = s, event) when status in [:disconnected, :stopped] do
    case event do
      {:status, :connected} -> {s, [:begin_required]}
      {:admitted, _} -> {s, [:begin_required]}
      failure when failure in [:full, :too_large] -> {s, [:begin_required]}
      {:status, {:stopped, _}} -> disconnect(s, :stopped)
      {:status, :disconnected} -> {s, [:ignore]}
      {:applied, _} -> {s, [:ignore]}
      _ -> invalid_event!()
    end
  end

  defp transition(s, {:status, :connected}), do: {%{s | connection: :connected, poll: nil}, []}
  defp transition(s, {:status, :disconnected}), do: disconnect(s, :disconnected)
  defp transition(s, {:status, {:stopped, _}}), do: disconnect(s, :stopped)
  defp transition(s, :full), do: {s, [:drain]}

  defp transition(%{pending: n} = s, :too_large) when n > 0, do: {s, [:drain]}

  defp transition(s, :too_large),
    do: {require_snapshot(%{s | poll: nil, pending: 0}), [:reconcile]}

  defp transition(s, {:admitted, values}) do
    indexed = Stream.signals(values)
    # An authoritative replacement also replaces the cursor. Discard any
    # higher sequence seen before that snapshot, even within the same chunk.
    start =
      Enum.reduce(indexed, 0, fn {i, signal}, acc ->
        if snapshot?(s.stream, signal), do: i, else: acc
      end)

    signals = for {_, signal} <- indexed, do: signal
    seq = values |> List.wrap() |> Enum.drop(start) |> Cursor.sequence()
    ticket = {s.generation, s.admitted + 1, signals, seq}
    {%{s | pending: s.pending + 1, admitted: s.admitted + 1, poll: nil}, [{:apply, ticket}]}
  end

  defp transition(%{generation: g} = s, {:applied, {g, n, signals, seq}})
       when n <= s.admitted and n > s.admitted - s.pending do
    if n == s.admitted - s.pending + 1 do
      state = Enum.reduce(signals, s, &signal/2)

      state = %{
        state
        | pending: s.pending - 1,
          applied_sequence:
            if(state.snapshot_required?,
              do: nil,
              else: Cursor.advance(state.applied_sequence, %{"sequence" => seq})
            )
      }

      actions =
        if state.snapshot_required? and not s.snapshot_required?,
          do: [:request_snapshot],
          else: []

      {state, actions}
    else
      {s, [:drain]}
    end
  end

  defp transition(s, {:applied, _}), do: {s, [:ignore]}
  defp transition(_, _), do: invalid_event!()

  defp invalid_event!, do: raise(ArgumentError, "unknown subscription event")

  defp disconnect(s, connection) do
    state = %{
      s
      | connection: connection,
        poll: nil,
        pending: 0,
        snapshot_received?: false,
        synchronized?: false
    }

    if s.pending > 0, do: {require_snapshot(state), [:reconcile]}, else: {state, []}
  end

  defp require_snapshot(s),
    do: %{
      s
      | snapshot_required?: true,
        snapshot_received?: false,
        synchronized?: false,
        baseline?: false,
        applied_sequence: nil
    }

  defp signal(:snapshot_required, s), do: require_snapshot(s)
  defp signal(:synchronized, %{snapshot_required?: false} = s), do: %{s | synchronized?: true}

  defp signal(signal, s) do
    if snapshot?(s.stream, signal) do
      %{
        s
        | baseline?: true,
          snapshot_received?: true,
          snapshot_required?: false,
          synchronized?: false,
          applied_sequence: nil
      }
    else
      s
    end
  end

  defp snapshot?(:thread, :thread_snapshot), do: true
  defp snapshot?(:shell, :shell_snapshot), do: true
  defp snapshot?(_, _), do: false
end
