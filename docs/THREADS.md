# Launch and follow a thread

These helpers are available starting in 0.5.0. Launching a thread starts
real work on the selected T3 project. For a read-only client, use
`T3.thread(project, thread_id, run_id)` to follow an existing run instead.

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

The callback runs inside the linked reader. Return `:ok` after consuming the
whole chunk, or `{:error, :busy}` before consuming any of it to defer delivery.
Return `:ok` for status changes. Both callbacks can also be supplied directly
to `T3.subscribe/2`.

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

- Use `:name` for a stable handle across restarts. The child ID is
  `{T3.Thread, project.id, thread.thread_id}`.
- The reader resumes from its last accepted sequence on socket reconnect.
  To persist it across process restarts, pass `:load_cursor` (thread ID to
  sequence or `nil`) and `:save_cursor` (thread ID and sequence to `:ok`).
  Scope stored cursors to the environment and project. Without a stored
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
