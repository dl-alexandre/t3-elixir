# Launch and follow a thread

Version 0.5.0 introduced run handles. Launching a thread starts real work
on the selected T3 project. For a read-only client, use
`T3.thread(project, thread_id, run_id)` to follow an existing run or
[subscribe by thread ID](#subscribe-by-thread-id) for updates across runs.

## Link to a thread

Starting in 0.6.1, read the server's public environment descriptor once
per connection and use the ID with any thread from that environment.

```elixir
http = T3.HTTP.new(base_url: "http://127.0.0.1:3773")

with {:ok, environment_id} <- T3.HTTP.Metadata.environment_id(http) do
  {:ok, T3.Thread.url(environment_id, thread_id)}
end
```

The descriptor request needs no token. HTTP failures retain their original
error. A successful response with a missing or invalid ID returns a protocol
error. Use `T3.HTTP.Metadata.descriptor/1` for the complete response.

`T3.Thread.url/2` returns a native `t3-thread://v2/…` link for T3 clients.
It performs no I/O and grants no access. Pass the server's IDs as received.
The [T3 link parser](https://github.com/pingdotgg/t3code/blob/d8a52dda31d8e2fe65b183cc97d1e4457d9c2396/packages/shared/src/threadLinks.ts#L180-L197)
preserves slashes and existing percent escapes in the thread ID. The SDK
rejects slashes in environment IDs, blank IDs, whitespace, control characters
and ambiguous URL delimiters with `ArgumentError`.

For an explicit hosted origin, 0.6.3 adds two helpers.

```elixir
T3.Thread.path("env-1", "thread:a/b%3A1")
# "/threads/env-1/thread%3Aa%2Fb%253A1"

T3.Thread.hosted_url("https://app.example", "env-1", "thread:a/b%3A1")
# "https://app.example/threads/env-1/thread%3Aa%2Fb%253A1"
```

Both IDs are encoded as individual segments of the
[hosted T3 route](https://github.com/pingdotgg/t3code/blob/d8a52dda31d8e2fe65b183cc97d1e4457d9c2396/packages/shared/src/threadLinks.ts#L153-L164).
Provide original IDs without leading or trailing whitespace. The origin
must use HTTPS or loopback HTTP without a path prefix, credentials, query
or fragment. The helper lowercases the host and removes default ports.
Application-specific embedded views may have their own routes.

## Native thread commands

Use an authorized WebSocket connection with `orchestration:operate`.
These calls can change project state or start work. Choose the project,
workspace, provider, permissions and IDs before sending. Persist a distinct
command ID for each intended operation. Use the same IDs when reconciling
an operation with the server.

```elixir
T3.RPC.Thread.launch(rpc,
  command_id: launch_id,
  thread_id: thread_id,
  project_id: project_id,
  title: "Review changes",
  model_selection: %{"instanceId" => instance_id, "model" => model},
  runtime_mode: "approval-required",
  interaction_mode: "default",
  workspace_strategy: %{"type" => "root"}
)
```

Launch returns the original map with `"threadId"`, `"projection"`,
`"resumed"` and an optional `"sequence"`. An optional `:initial_message`
map takes `"messageId"`, `"text"` and `"attachments"`. Use a separate
dispatch when you need an explicit delivery mode. Use string keys throughout
nested maps, including attachments and model options. The SDK rejects atom
keys to prevent multiple fields from encoding to the same JSON name.

```elixir
T3.RPC.Thread.dispatch(rpc, thread_id, text,
  command_id: dispatch_id,
  message_id: message_id,
  created_by: "user",
  creation_source: "server",
  mode: {:steer_active, run_id}
)
```

Choose `:defer_start`, `:queue_after_active`, `:start_immediately`,
`{:steer_active, run_id}` or `{:restart_active, run_id}`. Supply the
actual actor and source. For explicit settlement, guard against the thread
receiving a new run while the decision was pending.

```elixir
T3.RPC.Thread.settle(rpc, thread_id,
  command_id: settle_id,
  expected_latest_run_id: run_id
)
```

An optional `:settled_at` ISO 8601 timestamp must include an offset or
`Z`. The SDK sends the equivalent UTC timestamp.

Dispatch and settlement return `{:ok, %{"sequence" => sequence}}`. This
receipt provides no independent target or run identity. Read the projection
to verify resulting state. A command is sent at most once per helper call.

- `code: :not_sent` means the connection was already unavailable before
  the helper attempted the command.
- `code: :outcome_unknown` means execution is uncertain after a timeout,
  disconnect, interruption or invalid reply. Reconcile before any manual
  retry. Never use a new ID to resolve uncertainty.
- A server-reported failure can follow partial changes during launch.
  Check the target thread before retrying. The original RPC details can
  contain sensitive data.

The existing MCP run helpers and raw RPC methods remain available.

## Start a run and wait for its outcome

Set `T3_PROJECT_ID` to the ID of a project with a default model. You can
find the project with `T3.Projects.list/1`. Approve the requested MCP scopes
in the browser. The example uses one MCP connection and needs no WebSocket
credentials.

```elixir
url = System.get_env("T3_MCP_URL", "http://127.0.0.1:3773/mcp")
project_id = System.fetch_env!("T3_PROJECT_ID")
client = T3.new(url: url)
{:ok, client} = T3.OAuth.login(client,
  open: &IO.puts/1,
  scope: "orchestration:read orchestration:operate"
)
{:ok, client} = T3.connect(client)

try do
  project = T3.project(client, project_id)
  {:ok, thread} = T3.start_thread(project, "Explain the failing tests without editing files.")
  IO.puts("Save thread #{thread.thread_id} and run #{thread.run_id} to resume later.")

  case T3.await(thread, timeout: :timer.minutes(10)) do
    {:ok, result} -> IO.puts("Run status = #{result.status}")
    {:error, %T3.Error{kind: :timeout}} -> IO.puts("Wait ended. Check the run before retrying.")
    {:error, error} -> IO.puts(:stderr, Exception.message(error))
  end
after
  T3.close(client)
end
```

The first 80 graphemes of the first nonblank line become the title. Supply
`:title` when the prompt contains private details that should stay out of a
thread list. The full message is sent unchanged.

If the project has no default model, set one in T3 or pass a model explicitly
with `T3.Threads.launch/2`. Choose the provider instance ID and model ID from
`T3.call_tool(client, "orchestrator_capabilities")`. The lower-level launch
also accepts T3's worktree and other wire options.

```elixir
{:ok, reply} = T3.Threads.launch(client, %{
  "projectId" => project_id,
  "title" => "Test summary",
  "message" => "Summarize the failing tests.",
  "modelSelection" => %{"instanceId" => provider_instance_id, "model" => model_id}
})
{:ok, %{"threadId" => thread_id, "runId" => run_id}} = T3.Result.data(reply)
thread = T3.thread(project, thread_id, run_id)
```

A successful wait returns `{:ok, %T3.Thread.Result{}}`. Check `result.status`
for the outcome, including `"failed"` and `"interrupted"`. Ordinary assistant text
is in the transcript, accessible via `T3.Threads.read(client, thread.thread_id)`.
To request a machine-readable answer, provide a JSON schema at launch.

```elixir
schema = %{
  "type" => "object",
  "properties" => %{"summary" => %{"type" => "string"}},
  "required" => ["summary"],
  "additionalProperties" => false
}

{:ok, thread} = T3.start_thread(project, "Summarize the test failures.",
  title: "Test summary",
  client_request_id: request_id,
  output_schema: schema
)

{:ok, result} = T3.await(thread, timeout: :timer.minutes(10), until_output: true)
{result.status, result.output}
```

Choose and store a unique `request_id` per launch before sending it. If a reply
is lost, check T3 first. Reuse the same project, caller and key for any retry.
The SDK never automatically reissues launch or cancellation.

## Resume, cancel or stop waiting

A handle keeps the original thread and run IDs even if a later turn starts.
Save the IDs and rebuild the handle with a client for the same environment.
Avoid storing the handle itself because it includes client credentials.

```elixir
project = T3.project(client, project_id)
thread = T3.thread(project, thread_id, run_id)
T3.await(thread, timeout: 60_000, until_delegated_work_settled: true)
```

If T3 restarts the requested run, the server follows the restart chain.
`result.run_id` identifies the continuation and can differ from the saved ID.
Each wait request still names the original run. With
`:until_delegated_work_settled`, `result.raw["resultRun"]` may identify the
run that supplied the final reply.

The wait shares one deadline across requests, 30 seconds by default. Shorter
server waits repeat with time reserved to receive a response. Inspect the
`code` on a `%T3.Error{kind: :timeout}` before reading its details.

- `:next` means T3 supplied instructions. Match `details: %{"next" => next}`
  to retrieve them. Keep server data private.
- `:deadline` means the overall wait expired. Details are `nil`.
- `:transport` means the MCP request timed out. Details are `nil`, and the SDK
  stops waiting immediately.

Timing out or closing a reader leaves the run alone. To explicitly request
interruption of this run, call `T3.cancel(thread, reason: "Superseded")`.
An `"interrupt_requested"` result means the request was accepted. Use
`T3.await/2` to check the outcome. Cancellation targets only the saved run ID.
If a restart already interrupted that run, cancellation can return its terminal
status while the continuation keeps working. To interrupt the continuation,
build a new handle with its run ID and call `T3.cancel/2` on that handle.

## Read older history

Use an authenticated environment HTTP client with orchestration read
access. The first call returns a bounded projection. The view filter
applies to subsequent pages. Choose `:conversation` or `:activity`.

```elixir
alias T3.Thread.History
{:ok, window} = History.open(http, thread_id, view: :activity, max_pages: 5)
observed = T3.Thread.Request.from_projection(window.projection)

case History.next(http, window) do
  {:ok, page} -> {page.items, page.subagents, page.coverage, page.sequence_changed?}
  :done -> :no_older_page
  {:error, error} -> T3.Error.safe_summary(error)
end
```

Pass each new page intact to `next/2` on the same origin. It makes at most
one read. The opaque history cursor has no relation to stream sequences.
Use `:through_entry_id` for an optional target. The client limits response
bytes per request. The default traversal allows 100 additional pages.
Repeated cursors and inconsistent pagination fields return errors.
The server can change between pages. Check `snapshot_sequence` and
`sequence_changed?` before combining them.

The `work/3` helper is experimental. Its group expansion has been tested
with HTTP fixtures. For a large activity history, pass `defer_work: true` to `open/3` to let
T3 fold work into groups. If a row in `window.projection["visibleTurnItems"]`
or `page.items` has an `item.deferredWork.cursor`, pass its `sourceItemId`
and the window containing it to `work/3`.

```elixir
{:ok, window} = History.open(http, thread_id, view: :activity, defer_work: true)

for %{"sourceItemId" => source_item_id, "item" => %{"deferredWork" => %{}}} <-
      window.projection["visibleTurnItems"] do
  History.work(http, window, source_item_id)
end
```

Each call reads a separate `:work` view using the group's cursor and anchor.
Continue each returned work page or the original window with `next/2`.
An ordinary history cursor cannot identify a work group. Each branch
inherits the remaining page budget. Limit total reads across branches
in your application.

`:partial` means older pages remain. `:view_exhausted` means no older
page is advertised. Missing coverage information stays `:unknown`.
HTTP 501 is reported as `:unavailable`. No aggregate count or complete
transcript follows from this traversal. A page may lack its own thread ID.
The initial projection is identity checked. Its observed pending requests
exclude answers and feedback. An empty list leaves global absence unknown.
Use `T3.Thread.Request.from_shell/1` for explicit clears and zero counts.

## Read a thread projection

Use an open native RPC connection with read access. The thread can be
idle and needs no project, run ID or MCP client.

```elixir
case T3.Thread.projection(rpc, thread_id, timeout: 5_000) do
  {:ok, projection} -> {:ok, T3.Board.apply(rows, projection, host: host)}
  {:error, %T3.Error{kind: :timeout}} -> :timeout
  {:error, error} ->
    if T3.Error.thread_not_found?(error), do: :missing, else: {:error, error}
end
```

The SDK returns the original string-keyed projection. T3 can limit history,
so a successful read does not guarantee a complete transcript. The caller
owns the connection. By default the read uses its configured timeout.

Only a typed missing projection for the requested ID results in
`%T3.Error{kind: :not_found, code: :thread_not_found}`. Its `details` contains
the original RPC error. Avoid logging it. A nil or mismatched thread in a
successful reply is a protocol error. Generic 404s, message text, permission
errors and timeouts cannot establish that a thread is missing.
Direct calls to `T3.RPC.call/4` still return the original transport result.

## Subscribe by thread ID

Starting in 0.5.1, a board can subscribe with a thread ID and native RPC
credentials alone, even before the thread has a run. `T3.await/2` and
`T3.cancel/2` still require a run handle with both IDs.

```elixir
{:ok, reader} = T3.subscribe(thread_id,
  connect: &MyApp.connect/0,
  on_event: &MyApp.on_event/1
)
```

Both callbacks are required. `connect/0` returns `{:ok, rpc_options}` with
read-only credentials for the thread's host. For local access, it can call
`T3.LocalAuth.connection_options(MyApp.T3Auth)`. Use `T3.unsubscribe(reader)`
to stop this linked reader. To supervise it instead, pass the same options
to `T3.Thread.subscription_spec/2` as shown in the
[board guide](BOARD_READER.md#supervise-threads-across-hosts).

`on_event/1` receives `{:chunk, key, values}`. The key defaults to the thread ID.
Set `key: {:thread, thread_id}` to keep an existing callback and cursor key.
This changes only the local key. The RPC always uses the original thread ID,
requests a synchronization marker and resumes with `afterSequence` after a
disconnect. A `synchronized` marker means the initial snapshot or replay has
caught up. The subscription stays open across runs.

Your application decides how to buffer and display updates and when to fall
back to polling. The callback receives `{:status, :disconnected}` before a
retry and `{:status, {:stopped, failure}}` when retries run out. Return `:ok`
for status changes. For a chunk, return `:ok` after accepting it or
`{:error, :busy}` before consuming any of it to defer delivery.

## Stream updates while waiting

Streaming also needs a [native RPC credential](AUTHENTICATION.md#native-http-and-effect-rpc)
for the same environment. The connection provider runs on every reconnect.
This example uses a supervised `T3.LocalAuth` process as described in the
[board reader guide](BOARD_READER.md). You can also return
`{:ok, [url: websocket_url, token: environment_token]}` from the provider.

```elixir
project = T3.project(client, project_id,
  connect: fn -> T3.LocalAuth.connection_options(MyApp.T3Auth) end,
  on_event: fn
    {:status, {:stopped, %{stage: stage, reason: reason}}} ->
      IO.puts(:stderr, "Reader stopped during #{stage} (#{reason})")
      :ok

    {:status, status} ->
      IO.puts("Reader is #{status}")
      :ok

    {:chunk, _thread_id, values} ->
      IO.puts("Received #{length(values)} thread updates")
      :ok
  end
)

thread = T3.thread(project, thread_id, run_id)
{:ok, reader} = T3.subscribe(thread)

try do
  T3.await(thread, timeout: :timer.minutes(10))
after
  T3.unsubscribe(reader)
end
```

The callback runs inside the linked reader. The same callback rules apply
to both forms. Options passed to `T3.subscribe/2` override project defaults.

A subscription follows the whole thread. Connecting is asynchronous.
The `synchronized` marker means initial state has arrived. It says nothing
about run completion. Use `T3.Board.apply/3` to maintain a view or consume the
[wire events](BOARD_EVENTS.md) directly. A wait and a subscription use
independent connections, so final events can still be in transit when a wait
returns.

## Supervision and recovery

Put `T3.Thread.subscription_spec(thread, name: MyApp.ThreadReader)` under a
supervisor after the credential provider. Both the child spec and
`T3.subscribe/2` accept the following `T3.RPC.Reader` options.

- Use `:name` for a stable handle across restarts. A child spec built from an
  ID defaults to `{T3.Thread, thread_id}`. A run handle keeps the child ID
  `{T3.Thread, project.id, thread.thread_id}`. Only `subscription_spec/2` accepts
  `:id` to override that ID, for example `id: {host, thread_id}`.
- The reader resumes from its last accepted sequence on socket reconnect.
  To persist it across process restarts, pass `:load_cursor` (stream key to
  sequence or `nil`) and `:save_cursor` (stream key and sequence to `:ok`).
  Scope stored cursors to the environment and thread. Without a stored
  cursor, the reader requests a snapshot. See [stream guarantees](STREAM_CONTRACT.md).
- Configure backoff with `:min_backoff`, `:max_backoff` and `:jitter`. Set
  `:consumer_retry_interval` for busy callbacks. Use a read-only `:health_check`
  with `:health_interval` and `:health_timeout` to detect a stale connection.

If a thread is deleted or access is revoked, a new connection can still fail
to deliver updates. After five reconnects without an acknowledged chunk, the
reader reports the final failure as shown above and exits normally. The
supervisor leaves it stopped. Set `:max_reconnects` to zero to disable retries,
another nonnegative limit, or `:infinity` to keep retrying. See
[troubleshooting](TROUBLESHOOTING.md) for the telemetry fields.

`T3.unsubscribe(MyApp.ThreadReader)` waits up to five seconds for shutdown.
Pass a different limit in milliseconds as the second argument. If a callback
blocks, the call returns a timeout error and the queued stop can still complete
when the callback returns. A concurrent reader failure returns a `:closed`
error. Stopping an already absent reader returns `:ok`.
