# A supervised local board reader

Version 0.2.0 introduced the supervised reader and board helpers. Use 0.4.2
or later for ordered delivery of back-to-back chunks.

Use `T3.LocalAuth` and `T3.Shell.subscription_spec/1` for a service that reads its own localhost
T3 installation. No browser or OAuth approval is needed at service startup. The
service OS account must already have access to the intended T3 data directory
and installed `t3` executable; this is the same local authority as the CLI.

## Supervision and board cache

This example keeps one cache for one host. Add a reader/auth pair per host, with
unique child IDs and names. Each node should authenticate to its own localhost
T3; aggregate normalized rows between your nodes separately.

```elixir
defmodule MyApp.BoardCache do
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, %{}, opts)
  def init(rows), do: {:ok, rows}

  def handle_call({:consume, host, values}, _from, rows) do
    rows = T3.Board.apply(rows, values, host: host)
    # Broadcast normalized rows through your application's PubSub here.
    {:reply, :ok, rows}
  end

  def handle_call(:rows, _from, rows), do: {:reply, rows, rows}
end

host = "workstation"

consume = fn
  {:chunk, :shell, values} ->
    GenServer.call(MyApp.BoardCache, {:consume, host, values})

  {:status, _status} ->
    :ok
end

children = [
  {MyApp.BoardCache, name: MyApp.BoardCache},
  {T3.LocalAuth,
   name: MyApp.T3Auth,
   base_url: "http://127.0.0.1:3773",
   ttl: "24h",
   label: "board-reader",
   ticket: true},
  T3.Shell.subscription_spec(
    name: MyApp.T3Reader,
    connect: fn -> T3.LocalAuth.connection_options(MyApp.T3Auth) end,
    on_event: consume,
    health_check: {"server.getConfig", %{}},
    health_interval: 30_000,
    health_timeout: 5_000
  )
]

Supervisor.start_link(children, strategy: :rest_for_one)
```

Put the children in your application's existing supervision tree. `rest_for_one`
restarts dependent readers if their auth/cache process restarts; do not put
unrelated application children after this group. `BoardCache` stores values keyed
by `{host, thread_id}`. Its values are `T3.Board.Thread` structs exposing
`thread_id`, `title`, `state`, `last_turn_at`, `last_message_snippet`, and `host`.
Your LiveView consumes these rows without interpreting wire events. Keep cache
consumption bounded; the callback runs inside the reader and must return `:ok`.
The reader sends the upstream ACK only after that return. A callback failure
stops the reader and lets supervision restart it.

The shell helper requests a fresh authoritative snapshot of the active view
on each connection by default. Project-only enrichment snapshots carry
`resolvedRepositoryIdentityRoots`. They neither replace the catalog nor
advance the resume cursor. The `synchronized` marker means initial catch-up
has ended. The archive requires a separate read.

With `resume: true`, a reconnect can deliver enrichment, replayed updates
and the marker without a replacement snapshot. There may be no updates.
Keep the existing rows during replay and accept a fresh snapshot if T3
cannot replay the gap. Only enable `:load_cursor` and `:save_cursor` with
resume and retain the corresponding catalog. Never restore a cursor into
an empty cache. See [stream guarantees](STREAM_CONTRACT.md).

## Reduce a shell catalog

In 0.6.0, a service can replace its shell event parser with a pure
reducer. Keep a separate `T3.Shell.new()` per environment and subscription
filter. Use `T3.Shell.apply(shell, event)` for a catalog alone. If you also
maintain board rows or an ETS index, use `T3.Shell.apply_with_changes/2`.
Forward both status and chunk callbacks from that shell reader, in order.

### Fleet Board integration

This example runs inside the application's existing cache process. Initialize
each host's local state with `%{shell: T3.Shell.new(), rows: %{}}`.

```elixir
def consume_shell(state, host, event) do
  {shell, changes} = T3.Shell.apply_with_changes(state.shell, event)
  rows = T3.Board.apply(state.rows, changes, host: host)
  {%{state | shell: shell, rows: rows}, changes}
end

def metadata(thread) do
  status = T3.Thread.Status.from_shell(thread)

  %{
    project_id: thread["projectId"],
    item_count: thread["itemCount"],
    status: status,
    request: status.request,
    lineage: T3.Thread.Lineage.from_shell(thread),
    model: T3.Thread.Model.from_shell(thread)
  }
end
```

Apply changes in the order returned. For an incremental mirror, `:reset`
clears only this view's projects and threads, even if no puts follow it.
A `{:put, :thread, id, row}` carries the merged row for `metadata(row)`.
A `{:delete, :thread, id}` removes that entry. Projects use the same tuples
with `:project`. Consume each chunk once, save state even on an empty change
list, and return `:ok` to the reader only after accepting it. Keep per-thread
detail streams separate. They can arrive ahead of or behind the shell.

This replaces manual snapshot detection, shell upserts and removals, project
identity resolution, and repeated parsing of request, lineage and provider
fields. Keep host aggregation, fallback scheduling, row visibility, reader
lifetimes and stale poll checks in Fleet Board. Compare both paths on the
same ordered inputs before removing the old one. A running thread renamed
during a disconnect should still be running after replay.

In 0.6.1, Fleet Board can also replace a comparison of every board row
after each shell callback. Pass the ordered shell changes through once.

```elixir
{shell, catalog_changes} = T3.Shell.apply_with_changes(state.shell, event)
{rows, board_changes} = T3.Board.apply_with_changes(state.rows, catalog_changes, host: host)
{%{state | shell: shell, rows: rows}, board_changes}
```

Use `catalog_changes` for project and lifecycle metadata. Use
[`board_changes`](BOARD_EVENTS.md#mirror-changed-rows) for the final board
rows and deletions. Keep the application's buffering, flush schedule and
fallback policy. Accept the original chunk before acknowledging it even
when neither list contains a change.

### Readiness and replay

- Connection status events clear `snapshot_received?` and `synchronized?`
  but retain the cached projects, threads and sequence. Keep the default
  `resume: false` when fallback ends only after a new snapshot.
- An authoritative snapshot replaces the view and sets `snapshot_received?`.
  It can legitimately contain zero threads. A shell covers the subscribed
  active view. The archive requires its own read. Legacy archive rows supplied
  in the same snapshot remain identifiable by `"location"`.
- Enrichment only updates repository identities on matching project IDs and
  workspace roots. It cannot create projects, replace threads or advance the
  sequence. The server may send it before replay with a later sequence.
- A `synchronized` marker sets `synchronized?` even on a resume with no new
  snapshot. A marker alone cannot establish a complete inventory. Restore a
  checkpoint only with its matching catalog. A `snapshot-required` item sets
  `snapshot_required?` and freezes deltas until a fresh snapshot arrives.
- Deltas at or below the consumed sequence are ignored. Gaps are allowed.
  Unsequenced deltas apply in arrival order. Sparse updates preserve omitted
  top-level fields and replace supplied nested values as units. A change of
  run invalidates the prior request and progress wake. A project update can
  temporarily lack a resolved identity. The cached identity survives on the
  same root until enrichment explicitly clears or replaces it.

Shell rows contain unredacted server data, including titles, paths and possibly
background commands. The catalog's Inspect output omits both maps. Avoid logging
raw rows or change records. Store only what the application needs.

### Interpret a merged row

Use the merged string-keyed row from `shell.threads[id]`. Derive lifecycle
facts before trimming fields for display or replication. For example, dropping
`awaited` from a pull request watch can hide a completion hold. A sparse
delta, a bounded thread projection or a board row can lack this information.

| Helper | Facts |
|---|---|
| `T3.Thread.Status.from_shell/1` | Latest and activity run states, archive, settlement, pending work count, completion hold, and request summary |
| `T3.Thread.Request.from_shell/1` | Pending request ID, kind, creation time, blocking and user-only flags |
| `T3.Thread.Lineage.from_shell/1` | Root and parent IDs, fork or subagent relationship, side chat and workflow step flags |
| `T3.Thread.Model.from_shell/1` | Provider instance, model and effort from canonical or legacy options |

Match `true`, `false` and `:unknown` explicitly. **Elixir treats `:unknown` as
truthy.** A missing request summary differs from an explicit null. A count
alone cannot tell you whether a question blocks the run. A new positive count
after a clear reports pending work without reviving the old request. An
explicit null in the new update still clears the summary. A user-only link can
stay pending after completion until a later user-authored message. The SDK
uses `createdAt` for this comparison, falling back to `requestedAt`. An ordinary
leftover request on a terminal thread without live activity is suppressed.
The shell cannot always distinguish a link card from a secret card.

A completed latest run can coexist with live activity or pending work.
Subagents, background tasks and explicitly awaited work hold completion.
An ordinary monitor also holds a progress wake. A pull request watch needs
the awaited flag. Settlement is independent. Explicit `settled` and `active`
overrides win. For older rows with timestamps alone the SDK treats a later
`unsettledAt` as reopening the thread. This timestamp fallback is a
compatibility convention. It does not establish that delegated work ended.

The [pinned shell contract](https://github.com/pingdotgg/t3code/blob/d8a52dda31d8e2fe65b183cc97d1e4457d9c2396/packages/contracts/src/orchestrationV2.ts),
[project reducer](https://github.com/pingdotgg/t3code/blob/d8a52dda31d8e2fe65b183cc97d1e4457d9c2396/packages/client-runtime/src/state/shellReducer.ts),
[request projection](https://github.com/pingdotgg/t3code/blob/d8a52dda31d8e2fe65b183cc97d1e4457d9c2396/apps/server/src/orchestration-v2/ProjectionStore.ts)
and [background work rules](https://github.com/pingdotgg/t3code/blob/d8a52dda31d8e2fe65b183cc97d1e4457d9c2396/packages/shared/src/orchestrationV2PendingBackgroundWork.ts)
describe the upstream inputs.

## Migrate Fleet Board

In 0.5.2, replace the low-level shell reader child and its hand-built
`orchestration.subscribeShell` stream map with this child in the same
supervision tree. Keep the existing name, child ID, health check and callbacks.

```elixir
T3.Shell.subscription_spec(
  id: :shell_reader,
  name: FleetBoard.ShellReader,
  connect: &FleetBoard.ReaderSupervisor.connect/0,
  on_event: &FleetBoard.ReaderSupervisor.on_event/1,
  key: :shell,
  max_reconnects: :infinity,
  health_check: {"server.getConfig", %{}}
)
```

Leave resume disabled while the board requires a fresh catalog after each
disconnect. Keep the last good rows until the new authoritative snapshot
arrives. Only that snapshot establishes catalog readiness for this policy.
An enrichment message or a marker alone cannot rebuild missing rows.

In the existing poll worker, replace the request builder and direct RPC call
with a single read on the shared connection.

```elixir
result = T3.Thread.projection(rpc, thread_id, timeout: 5_000)
consume.(thread_id, result)
```

Remove the local projection ID check and nested error search. Match
`{:ok, projection}` or use `T3.Error.thread_not_found?(error)` on the error
inside `{:error, error}`. See [the read example](THREADS.md#read-a-thread-projection).
Keep the application's checks for stale poll results before acting on
successes, missing threads or timeouts. The board still owns its fallback
schedule, buffering, host selection and per-thread supervision policy.

With 0.6.3, replace any last-arrival-per-message map with the
[bounded board buffer](BOARD_EVENTS.md#buffer-thread-updates). Keep flush
timing in the application. Drain or reconcile pending data before switching
generations. Use `T3.RPC.Stream.signals(values)` on the original chunk for
zero-based positions of `:thread_snapshot`, `:shell_snapshot`,
`:project_enrichment`, `:snapshot_required` and `:synchronized`. Reset
readiness on reconnect. A bare catch-up projection for a live thread also
signals `:thread_snapshot`. A deleted thread cannot establish readiness.
A replay can synchronize with no snapshot and
neither event guarantees coverage of threads outside the requested filters.

Replace manual thread field trimming with a board view after each merge.

```elixir
{merged, changes} = T3.Shell.apply_with_changes(shell, event)
rows = T3.Board.apply(rows, changes, host: host)
shell = T3.Shell.compact(merged, :board)
```

This view preserves all project records, cursor and readiness state, nested
request and task data including `awaited`, run identifiers, model options
and lineage. Reuse it for subsequent sparse merges when only the board and
SDK interpretation helpers consume those rows. The view drops other thread
fields. If a redelivered row includes a dropped field, the next merge can
emit an extra `:put` even when the board view stays the same. Keep a full
catalog for general-purpose mirrors and durable replay.
Compaction does not redact sensitive data.

## Incremental shell views

Starting in 0.6.4, Fleet Board can replace a whole-catalog compaction
after each callback with one incremental merge. Use a fresh snapshot or
convert an existing full catalog once, then keep the same options.

```elixir
extra = ~w(itemCount creationSource runtimeMode createdBy updatedAt worktreePath)
shell = T3.Shell.compact(full_shell, :board, retain: extra)
{shell, changes} =
  T3.Shell.apply_with_changes(shell, event, compact: :board, retain: extra)
rows = T3.Board.apply(rows, changes, host: host)
```

Both views keep request lifecycle fields, task IDs, `awaited`, run timing,
model effort and lineage. The board view keeps preview text. Use
`compact: :metadata` only where previews are unnecessary. Neither view
redacts titles or project records. Sparse merges run before trimming.
An update confined to discarded fields can advance sequence without a put.

For selected threads, [reconcile observations](BOARD_EVENTS.md#reconcile-shell-and-detail)
from the catalog and prepared detail stream. This replaces hand-written
run precedence, timestamp comparisons and private metadata inspection.
Keep host selection, supervision, polling cadence, recovery, budgets
and durable storage in the application.

## Gate work by generation

`T3.RPC.Subscription` is a pure reducer. Allocate a generation at
ingress before the first callback and increment it on every reconnect
or reader replacement. Use one state per host, key and filter set.
Start with `baseline: true` only for a matching restored cache.

```elixir
alias T3.RPC.Subscription
state = Subscription.new(stream: :thread, generation: generation)
{state, []} = Subscription.step(state, {generation, {:status, :connected}})
{state, [{:poll, token}]} = Subscription.step(state, {generation, :poll})
{state, [{:apply, ticket}]} =
  Subscription.step(state, {generation, {:admitted, chunk}})
{state, actions} = Subscription.step(state, {generation, {:poll_result, token}})
```

Here admission invalidates the earlier poll, so `actions` is `[:ignore]`.
Require `[:accept_poll]` before acting on **any** poll result including
timeouts and missing threads. Admission follows successful storage.
Keep the ticket with that batch. After applying work in order, submit
`{generation, {:applied, ticket}}`. Rejected work cannot advance progress.
Drain on `:full`. For `:too_large`, drain older admissions first and
resubmit the failure for reconciliation. Use `:invalidate` on removal
or loss. Forward disconnect and stopped events, and start the next
connection with `{:begin, next_generation}`.

Reader reconnects internally. Advance the generation before the first
callback of a new connection, including any catch-up before `:connected`.
If the reducer returns `[:begin_required]`, no ticket was issued. Resolve
the connection generation before returning `:ok` to Reader. Preserve any
already stored batch and avoid admitting it twice. Leave stale work in its
original generation. Unknown current-generation events raise `ArgumentError`.

`ready?/1` requires connection, a valid baseline, synchronization and
no pending work. Each replacement snapshot resets local sequence progress
and needs a new synchronization marker. A marker after resumable replay can satisfy this without
a fresh snapshot. Check `snapshot_received?` separately if your fallback
requires fresh inventory. Project enrichment alone cannot rebuild it.
The reducer never sends an ACK or changes Reader cursor persistence.

## Supervise threads across hosts

Starting in 0.5.1, keep the shell reader for discovery and replace each
hand-built `orchestration.subscribeThread` stream map with a child spec.
The thread ID can come straight from a shell row, even on an idle thread.
Keep the board's existing `DynamicSupervisor`, credential provider and event
callback. Bind both callbacks to the selected host.

```elixir
spec =
  T3.Thread.subscription_spec(thread_id,
    name: {:via, Registry, {MyApp.ThreadRegistry, {host, thread_id}}},
    key: {:thread, thread_id},
    connect: connect,
    on_event: callback,
    max_reconnects: 5
  )
  |> Supervisor.child_spec(restart: :transient)

DynamicSupervisor.start_child(MyApp.ThreadSupervisor, spec)
```

This example assumes a unique-key `MyApp.ThreadRegistry` in your application.
A `DynamicSupervisor` ignores child IDs. The registered name keeps one reader
per host and thread. If the board already tracks reader PIDs, you can omit
`:name`. A regular supervisor can use `id: {host, thread_id}` for the same
thread ID on different hosts.

The `:key` option preserves the callback shape
`{:chunk, {:thread, thread_id}, values}`. Omit it to use the plain thread ID.
Existing `:load_cursor` and `:save_cursor` callbacks receive this same key.
Scope saved cursors to the host as well. The reader requests the
`synchronized` marker and resumes from its last accepted sequence. It never
launches a run. Supply a read-only RPC credential and use only read operations
for any optional health probe.

Keep buffering, polling fallback and rendering in the board. A callback can
return `{:error, :busy}` before accepting a chunk to defer it. After the last
retry the callback receives `{:status, {:stopped, failure}}` and the reader
exits normally. The default `:transient` restart policy leaves it stopped.
Use `Supervisor.child_spec/2` for your own policy or `max_reconnects: :infinity`
for unbounded reconnects. See [subscription options](THREADS.md#supervision-and-recovery).

## Optional projection reads

If you also need an explicit projection read before each subscription,
configure a `T3.RPC.Reader` stream with `:catch_up`.

```elixir
thread_stream = %{
  key: {:thread, thread_id},
  method: "orchestration.subscribeThread",
  payload: %{"threadId" => thread_id},
  catch_up: {"orchestration.getThreadProjection", %{"threadId" => thread_id}}
}

consume = fn
  {:snapshot, {:thread, _id}, projection} ->
    GenServer.call(MyApp.BoardCache, {:consume, host, projection})

  {:chunk, _stream_key, values} ->
    GenServer.call(MyApp.BoardCache, {:consume, host, values})

  {:status, _status} ->
    :ok
end
```

Pass the stream in `:streams` and the matching callback in `:on_event`. Keep
shell and per-thread views in separate caches when consuming overlapping streams;
independent subscriptions do not supply one globally ordered event sequence. A thread
projection is more expensive than a shell row; subscribe only to threads whose
detail your board needs. See [actual payload shapes](BOARD_EVENTS.md).

## Recovery and credentials

Measure slow startup with `[:t3, :rpc, :reader, :timing]`. Convert
`measurements.duration` using `System.convert_time_unit/3` from `:native`.
The `:credentials` stage includes the entire connect callback, including any
CLI work. `:connect` covers the socket handshake and `:establish` includes
optional catch-up reads and subscription setup. `:synchronize` runs from
setup to the first accepted and acknowledged marker, or a reconnect. A slow
consumer adds to that duration. Metadata contains only stage, stream category
and outcome. A synchronous credential callback can still delay status calls.

A disconnect, stream completion, or failed health read closes the old connection
and re-creates all configured subscriptions with exponential backoff and jitter.
The credential callback runs once per attempt. LocalAuth caches the underlying
session, renews near expiry when asked for options, and creates a fresh
RPC bearer ticket for each attempt by default. It revokes sessions it replaces and attempts to
revoke its session on orderly shutdown. Abrupt termination still leaves the TTL
as the lifetime bound. Choose `:base_dir` and `:cli` explicitly when the service
account has different home/PATH settings. Never log the connection options.

On reconnect, the reader repeats configured catch-up reads before subscribing.
A fresh stream starts with a snapshot. A resumed thread stream can replay events
from its cursor or fall back to a snapshot. Allow for repeated items and missed
intermediate events while offline. `T3.RPC` never retries arbitrary commands.

If an operator revokes a cached session, explicitly call
`T3.LocalAuth.invalidate/1` before retrying; do not automatically circumvent
intentional revocation. External services must use their authorized environment
credentials instead of this local CLI provider.

## Raw subscription and ACK pattern

For short scripts that do not need reconnect management:

```elixir
{:ok, options} = T3.LocalAuth.connection_options(MyApp.T3Auth)
{:ok, rpc} = T3.RPC.start_link(options)
{:ok, id} = T3.RPC.subscribe(rpc, "orchestration.subscribeShell", %{})

receive do
  {:t3_rpc, ^id, {:chunk, values}} ->
    rows = T3.Board.apply(%{}, values, host: "workstation")
    IO.puts("Received #{map_size(rows)} board rows")
    :ok = T3.RPC.ack(rpc, id)

  {:t3_rpc, ^id, {:done, _}} ->
    :ok

  {:t3_rpc, ^id, {:error, error}} ->
    IO.puts(Exception.message(error))
after
  5_000 -> :ok
end

:ok = T3.RPC.unsubscribe(rpc, id)
:ok = T3.RPC.close(rpc)
```

For continuous consumption, receive in a loop and retain the cache between
chunks. ACK each consumed chunk; do not ACK before processing or leave chunks
unacknowledged while awaiting more data. The server may send chunks back to back
(for example a snapshot and its `synchronized` marker); the client queues them
and delivers the next one only after your ACK, so you see one at a time, in
order, and the terminal message only after the last chunk. Reusable bearer tickets may be cached explicitly until expiry; never reuse a
DPoP proof. See [ticket caching](AUTHENTICATION.md). Low-level subscriptions default to an infinite stream deadline;
unary reads retain their finite call deadline.

## Optional bounded asynchronous work

Version 0.3.0 introduced the work queue and the `{:error, :busy}` response.

The default synchronous callback ACKs after processing. For best-effort work
that can be reconciled from a later snapshot, put a `T3.RPC.WorkQueue` before the
reader in your supervisor. `MyApp.WorkErrors` must be an existing registered
process that handles `{:t3_work_queue, queue, {:failed, event}}` notifications:

```elixir
queue_child = {T3.RPC.WorkQueue,
  name: MyApp.T3Work,
  owner: MyApp.WorkErrors,
  capacity: 32,
  work_timeout: 30_000,
  work: fn {:chunk, _key, values} ->
    MyApp.SlowConsumer.consume(values)
    :ok
  end}

consume = fn
  {:chunk, _, _} = event -> T3.RPC.WorkQueue.enqueue(MyApp.T3Work, event)
  {:snapshot, _key, value} -> MyApp.SlowConsumer.consume_snapshot(value); :ok
  {:status, _} -> :ok
end
```

Set this callback on the reader. Admission is non-blocking; a full queue returns
`{:error, :busy}`. The reader retains the chunk without ACK and retries admission
while continuing to handle health/status messages. Queue capacity includes the
single active worker and all waiting work. Each stream has at most one deferred
chunk. Order is preserved within a stream and by queue admission, not globally
across independent streams.

Once admitted, the reader ACKs and may checkpoint **before execution**. The
queue is bounded memory, not durable: a queue restart loses accepted work; worker
failure/timeout notifies its owner and continues without automatic retries.
Slow work should have idempotent effects and reconciliation. For audit/billing,
keep the synchronous callback and durably enqueue/process data and checkpoint
transactionally before returning `:ok`. Catch-up/status callbacks still need to
return promptly. Do not enable durable cursor persistence with this memory queue
and assume processing is durable.

See [resume cursors, ordering and full inventory](STREAM_CONTRACT.md) for the
supported `afterSequence`, completeness flags and replay limitations.
