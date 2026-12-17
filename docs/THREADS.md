# Launch and follow a thread

These helpers are available in the 0.5.0 development checkout. They start real
work on the selected T3 project. For a read-only client, use
`T3.thread(project, thread_id, run_id)` to follow an existing run instead.

## Start a run and wait for its outcome

Set `T3_PROJECT_ID` to a project you can operate on. You can find it with
`T3.Projects.list/1`. Approve the requested MCP scopes in the browser.
The example uses one MCP connection and needs no WebSocket credentials.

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
thread list. The full message is sent unchanged. For model selection, worktrees
or other launch options use `T3.Threads.launch/2` with T3's wire arguments and
attach to the returned IDs with `T3.thread/3`.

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

A handle pins one run even if a later turn starts in the thread. Save the IDs,
then rebuild the handle with a connected client for the same environment.
Avoid storing the handle itself because it includes client credentials.

```elixir
project = T3.project(client, project_id)
thread = T3.thread(project, thread_id, run_id)
T3.await(thread, timeout: 60_000, until_delegated_work_settled: true)
```

The wait uses one overall deadline. The default is 30 seconds. It repeats
shorter server waits up to the deadline, stopping on transport failures or
a server `next` instruction. For the latter, the timeout error contains
`error.details["next"]`. Keep error details private. With
`:until_delegated_work_settled`, the final reply may be identified by
`result.raw["resultRun"]`.

Timing out or closing a reader leaves the run alone. To explicitly request
interruption of this run, call `T3.cancel(thread, reason: "Superseded")`.
An `"interrupt_requested"` result means the request was accepted. Call
`T3.await/2` to check the final outcome. An idle thread can return
`"no_active_run"`.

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

For an application, put `T3.Thread.subscription_spec(thread)` under a
supervisor after the credential provider. The reader resumes from its last
accepted sequence on socket reconnect. A process restart requests a new
snapshot. See [stream guarantees](STREAM_CONTRACT.md) for replay limits.
