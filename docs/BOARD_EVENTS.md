# Board events and confirmed stream shapes

`T3.Board.Thread` contains `thread_id`, `title`, `state`, `last_turn_at`,
`last_message_snippet` and `host`. Keep the returned cache outside LiveView's wire
handling and broadcast only the rows your UI needs:

```elixir
rows = T3.Board.apply(%{}, chunk_values, host: "workstation")
rows = T3.Board.apply(rows, next_chunk_values, host: "workstation")
board_rows = Map.values(rows)
```

The cache is keyed by `{host, thread_id}`. Choose a stable host label per T3
installation. Shell `status` is retained as a string; archived rows use
`"archived"`. A thread projection uses its newest run by ordinal, or `"idle"`
when no run exists. Thread metadata events preserve the existing run state.
`last_turn_at` is the latest available run/turn activity timestamp (requested,
work-started, started or completed); shell rows use the corresponding latest-run
summary timestamps. This is activity time, not a promise that the run completed.
Timestamps remain ISO 8601 wire strings. Message snippets collapse whitespace and
keep at most 160 graphemes by default. Set `:snippet_length` to a
nonnegative integer to change the limit.

Use `apply/3` for stateful folding: it preserves values absent from sparse events,
replaces only the matching host's cache on an authoritative shell snapshot and
removes deleted threads. `normalize/2` returns individual `{:upsert, row}` and
`{:delete, thread_id}` operations for custom consumers, but a partial upsert can
contain nil fields and does not itself express authoritative cache replacement.

For a shell `thread.updated` delta, an omitted `latestVisibleMessage` keeps
the current preview and its ordering information. Explicit `null` clears it.
A title-only update preserves activity and run state. Archiving masks the run
state until `archivedAt` is cleared. A fresh authoritative snapshot starts
over for that host, including fields omitted from the new snapshot.

Starting in 0.6.0, pass the ordered changes from
`T3.Shell.apply_with_changes/2` directly to `T3.Board.apply/3` when keeping
both views. A reset replaces only the selected host's board rows. Skip the
raw shell chunk on that path to avoid applying it twice. See the
[catalog integration guide](BOARD_READER.md#reduce-a-shell-catalog).

## Mirror changed rows

Starting in 0.6.1, `T3.Board.apply_with_changes/3` returns the same rows as
`T3.Board.apply/3` plus the net changes to an existing mirror. For example,
an ETS table keyed by `{host, thread_id}` can start with the same rows as
the board and accept just the changes from each batch.

```elixir
{rows, changes} = T3.Board.apply_with_changes(rows, values, host: host)

Enum.each(changes, fn
  {:put, key, row} -> :ets.insert(table, {key, row})
  {:delete, key} -> :ets.delete(table, key)
end)
```

Each changed key appears once. The order between keys is unspecified.
Puts include the full row, even when only its internal ordering metadata
changed. Deletions include rows missing from a replacement snapshot.
A row restored to its initial state within the batch produces no change.

The reducer processes all events in order, including late edits to old
messages. It checks only touched keys on ordinary updates and compares
the caches after a reset. Use `apply/3` when you only need the cache.
Use the original stream to observe intermediate transitions or to advance
a cursor. An empty change list can still correspond to a consumed chunk.

## Reconcile shell and detail

In 0.6.4, keep one shell catalog per environment and a separate detail
observation per selected thread. A thread projection replaces the state
of its own window. Applying it directly to a fresher shell cache can put
an older run back on the board.

```elixir
opts = [host: host, message_roles: ["assistant"], snippet_length: 2_000]
{:ok, shell_fact} = T3.Board.project({:shell, shell.threads[thread_id]}, opts)
{:ok, detail} = T3.Board.project({:detail, projection}, opts)
{:ok, %{row: row, evidence: evidence}} = T3.Board.reconcile(shell_fact, detail)

{:ok, next} =
  T3.Board.project({:detail, thread_events}, Keyword.put(opts, :previous, detail))

{:ok, updated} = T3.Board.reconcile(shell_fact, next)
```

Rebuild the shell observation from the merged shell row when it changes.
Keep the two sources as the next inputs. The combined row is a display
view. Its `last_turn_at` belongs to the selected run. The broader policy
activity times remain in `evidence.activity.shell` and `evidence.activity.detail`.
Sorting on the combined time may reorder threads if a separate activity
run or provider turn is newer. Host, thread and policy must agree.

When projecting a raw `thread.removed` item, the combined row is nil,
`evidence.removed?` is true and `evidence.location` identifies the list
the thread left (`"active"`, `"archive"` or nil when absent). Archiving
can remove a thread from the active list. Only `deletedAt` or a confirmed
`thread.deleted` sets `evidence.deleted?`. A catalog reset also ends
membership for omitted rows. Drop old detail and outstanding reads
when starting a new membership.

- A running shell run requested at 11:00Z wins over a detail run requested
  at 10:00Z and completed at 10:10Z. A newer detail run wins in reverse.
  Reliable ordinals take precedence when both exist. Conflicting evidence
  or an unresolved tie keeps the shell fact with reason `:incomparable`.
  An empty bounded window cannot clear a known run. A newer run with no
  observed status has a nil state until that run supplies a status.
- For the same run ID, compare sequences on supplied fields where possible.
  A confirmed terminal status can advance a running one. A bare projection
  has no stream sequence. The pinned server derives [shell updates](https://github.com/pingdotgg/t3code/blob/d8a52dda31d8e2fe65b183cc97d1e4457d9c2396/apps/server/src/orchestration-v2/ShellStream.ts#L790-L820)
  and [thread snapshot sequences](https://github.com/pingdotgg/t3code/blob/d8a52dda31d8e2fe65b183cc97d1e4457d9c2396/apps/server/src/orchestration-v2/ProjectionStore.ts#L8366-L8376)
  from the same event store. A merged shell row has no per-field sequence.
  Never stamp it with a catalog cursor or a later poll's watermark.
- Message ordering is independent. Compare edits to one message by update
  time and different messages by creation time, then ID. Shell previews
  can omit creation time. An edit timestamp alone cannot order different IDs.
- `T3.Board.Observation.field(shell_fact, :message)` distinguishes
  `:missing`, `:filtered`, `:cleared` and `{:value, metadata}`. An explicit
  shell clear blocks an unorderable cached preview. Old board rows cannot
  recover presence information. Start from source data when migrating.
  Equal edits with the same ID and preview report `:same_message`.

To retain the previous eligible snippet across a role-filtered shell
update, pass the prior shell observation when projecting the next merged
row for the same membership. Omit it after replacement or removal.

```elixir
{:ok, next_shell} =
  T3.Board.project({:shell, merged_row}, Keyword.put(opts, :previous, shell_fact))
```

The field still reports `:filtered`. Without previous evidence or an
eligible detail message the snippet is nil. An explicit clear drops
the retained preview.

## Prepare before transfer

In a thread reader callback, measure the original stream signals, then
prepare the chunk before sending it to another process. Use one fixed
policy per cache and handle admission failure before acknowledging.

```elixir
signals = T3.RPC.Stream.signals(chunk)
prepare_opts = Keyword.put(opts, :max_bytes, 262_144)

with {:ok, items} <- T3.Board.prepare(chunk, prepare_opts),
     {:ok, pending} <- T3.Board.Buffer.put(buffer, items) do
  {:accepted, pending, signals}
end
```

The example returns an application decision. Translate it to the Reader
callback contract only after satisfying your persistence requirements.
Use `Buffer.values/1` with either board reducer or the detail observation
path. Apply the exact same host and options. Keep original inputs for
history, cursor extraction and ACKs. Rebuild prepared caches on upgrades.

Preparation accepts ordinary detail projections, wrapped snapshots and
thread event chunks. Restore compact or deferred wire encodings first.
Shell snapshots and enrichment stay on the shell path. Previews are
normalized once and copied away from the source frame. Even a single
Unicode grapheme can exceed a byte budget. The default 4 MiB limit
counts the sum of `:erlang.external_size/1` for each prepared item,
including replacement snapshots. The buffer uses this same measure
and also enforces its item limit. Decoding and peak heap usage can be higher.
On `{:error, :too_large}`, drain earlier work first and reduce locally
or recover explicitly. Never retain a separate unmetered snapshot.

## Buffer thread updates

Use one buffer per environment, subscription and connection generation.
For final board state, `T3.Board.compact/1` can combine adjacent complete
edits with the same thread, message, role and creation time. An edit at
10:02 survives a later arrival stamped 10:01. Equal instants favor the
later arrival. Different creation times can change which message wins
against an existing row, so both events stay in order. Other events,
snapshots and markers separate groups of edits.

`T3.Board.Buffer` applies this rule across chunks. Both `T3.Board.compact/1`
and `T3.Board.Buffer.put/2` accept a single map or a list. The example handles
overflow synchronously. The caller decides when to flush a partial batch.

```elixir
alias T3.Board.Buffer

empty = Buffer.new(max_items: 512, max_bytes: 4_194_304)
flush = fn rows, pending ->
  T3.Board.apply(rows, Buffer.values(pending), host: host)
end

accept = fn rows, pending, chunk ->
  case Buffer.put(pending, chunk) do
    {:ok, next} ->
      {rows, next}

    {:error, :full} ->
      rows = flush.(rows, pending)
      {:ok, next} = Buffer.put(empty, chunk)
      {rows, next}

    {:error, :too_large} ->
      rows = flush.(rows, pending)
      {T3.Board.apply(rows, chunk, host: host), empty}
  end
end

{rows, pending} = accept.(rows, empty, chunk)
{rows, pending} = accept.(rows, pending, next_chunk)
rows = flush.(rows, pending)
```

Admission covers a whole chunk. A rejected chunk leaves the old value
intact. Limits apply to retained items and the sum of their external
encoding sizes, measured by `:erlang.external_size/1`. Allow extra memory
for the incoming chunk, heap overhead and shared binaries.

Use the **original chunks** for signals, checkpoints and event history.
The reader saves a cursor when enabled and ACKs after the callback returns
`:ok`. Accepting into RAM can lose work on a crash. For durable processing,
store the work and matching checkpoint before returning success. Return
`{:error, :busy}` only before consuming any of the chunk. Repeatedly
deferring an oversized chunk would stall the subscription.

## Choose board fields

Use the same options for every update to a cache and rebuild when they
change. Both board reducers and `normalize/2` accept the same options.

```elixir
opts = [
  host: host,
  message_roles: ["assistant"],
  provider_turns: false,
  run_selection: :latest,
  activity_timestamp: :completed_or_requested
]
rows = T3.Board.apply(%{}, projection, opts)
{rows, changes} = T3.Board.apply_with_changes(rows, events, opts)
```

Defaults include every message role, every run and provider turns, and
select the latest available activity timestamp. A late update to an older
run can advance activity while leaving the selected state alone.

- `message_roles` chooses the newest eligible preview. Shell rows carry only
  one preview. An excluded message preserves a previous eligible preview
  on a delta. An explicit null clears it. A fresh snapshot cannot recover
  earlier eligible messages. Read a thread projection for more history.
- `provider_turns: false` excludes provider turns from activity.
- `run_selection: :latest` compares run ordinals, falling back to request
  times when necessary. A new run replaces the old activity, even if this
  moves time backwards. Provider turns carry no direct run ID, so latest-only
  selection also excludes them. Message selection remains independent.
- `activity_timestamp: :completed_or_requested` uses each eligible record's
  completion time or its request time. A record with neither contributes
  no time. Shell summaries can supply only the timestamps they contain.
  When `latestRunId` changes, the shell drops the old run's request, start
  and completion times before applying the new fields. A sparse update
  for the same run retains omitted times.

## Live read-only probe

On 2026-11-05, an installed local T3 Code 0.1.1 server returned the following
shapes over Effect RPC, using this SDK on Elixir 1.20.5 / OTP 29.1.2. Only field
names and redacted examples are recorded here; the probe did not persist real
message bodies, titles, IDs or credentials. The short-lived read-only environment
session was revoked afterwards.

Both streams deliver `{:t3_rpc, subscription, {:chunk, values}}`, where `values`
is an **array of stream items**, not an array of thread rows.

`orchestration.subscribeThread` takes `%{"threadId" => thread_id}`. Its initial
chunk included an ordinary full snapshot:

```json
[
  {
    "kind": "snapshot",
    "snapshotSequence": 123,
    "projection": {
      "thread": {"id": "redacted", "title": "Example", "archivedAt": null, "deletedAt": null},
      "runs": [],
      "messages": [{"id": "redacted", "role": "user", "text": "Example message", "createdAt": "2026-11-05T00:00:00.000Z", "updatedAt": "2026-11-05T00:00:00.000Z"}],
      "providerTurns": [],
      "attempts": [], "nodes": [], "subagents": [],
      "providerSessions": [], "providerThreads": [], "runtimeRequests": [],
      "plans": [], "turnItems": [], "visibleTurnItems": [],
      "checkpointScopes": [], "checkpoints": [],
      "contextHandoffs": [], "contextTransfers": [],
      "updatedAt": "2026-11-05T00:00:00.000Z"
    }
  }
]
```

The example omits unneeded fields within records; it is a shape illustration,
not a complete upstream schema. `orchestration.getThreadProjection` takes the
same `%{"threadId" => thread_id}` and returns the projection object directly.
Pass that object to `T3.Board.apply/3` for a per-thread catch-up.

The pinned contract defines subsequent domain events as:

```json
{"kind":"event","sequence":124,"event":{"id":"redacted","threadId":"redacted","occurredAt":"2026-11-05T00:01:00.000Z","type":"message.updated","payload":{"id":"redacted","threadId":"redacted","text":"Updated message","updatedAt":"2026-11-05T00:01:00.000Z"}}}
```

Unlike the initial snapshots, this illustrative update envelope was verified
against the pinned schema rather than generated by mutating a live thread.
The normalizer handles `thread.*` metadata, `thread.deleted`, `run.created`,
`run.updated`, `provider-turn.updated` and `message.updated`; unrelated/unknown
records are ignored. Events must be applied in stream order. Internal `__meta__`
bookkeeping retains the newest run ID/ordinal and message ID/creation time so a
late completion of an older run or an edit to a historical message cannot replace
the current summary. Keep this metadata when caching a row; it is excluded from
Inspect and is not a display field. Shell summaries omit run ordinals and message
creation times, so the reducer falls back to the known run ID/request time and
message ID/update time until a full thread projection supplies those fields.
Use the shell stream for a board-wide current-status view.

`orchestration.subscribeShell` takes `%{}` and initially returned:

```json
[
  {"kind":"snapshot","snapshot":{"schemaVersion":2,"snapshotSequence":123,"projects":[],"threads":[{"id":"redacted","title":"Example","status":"idle","latestVisibleMessage":null}],"archivedThreads":[]}},
  {"kind":"snapshot","resolvedRepositoryIdentityRoots":["/redacted"],"snapshot":{"schemaVersion":2,"snapshotSequence":123,"projects":[],"threads":[],"archivedThreads":[]}}
]
```

The second item is a **project-only enrichment snapshot**, not an empty board.
`apply/3` ignores this marked snapshot. Unmarked snapshots are authoritative;
thread updates have `kind: "thread.updated"` and a `thread` record; removals have
`kind: "thread.removed"`, `threadId` and `location` (`"active"` or `"archive"`).
An optional `"synchronized"` item is emitted when requesting completion markers.

## Subscribe and acknowledge

```elixir
{:ok, rpc} = T3.RPC.start_link(url: rpc_url, token: environment_token)
{:ok, subscription} = T3.RPC.subscribe(rpc, "orchestration.subscribeThread", %{"threadId" => thread_id})

receive do
  {:t3_rpc, ^subscription, {:chunk, values}} ->
    rows = T3.Board.apply(%{}, values, host: "workstation")
    :ok = T3.RPC.ack(rpc, subscription)
    Map.values(rows)
  {:t3_rpc, ^subscription, {:error, error}} ->
    {:error, error}
  {:t3_rpc, ^subscription, {:done, result}} ->
    {:done, result}
after
  5_000 -> :timeout
end

:ok = T3.RPC.unsubscribe(rpc, subscription)
:ok = T3.RPC.close(rpc)
```

Acknowledge **each chunk once after consumption**, then continue receiving in
your service's loop. The next chunk (for example the `synchronized` marker after
the snapshot) is delivered only after that ACK, even when the server sent both
at once. The low-level transport does not reconnect automatically.
Do not enable compact ID/body/turn-item or deferred-work options for this thin
normalizer; those formats require T3's additional projection-restoration logic.
