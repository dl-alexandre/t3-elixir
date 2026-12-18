# T3

An independent Elixir SDK for T3 Code: **MCP, HTTP JSON, WebSocket RPC,
raw media/device streams, and the local CLI**. Supports Elixir `~> 1.18` and OTP 29
on Linux or macOS.

The pinned inventory covers **93 MCP tools**, **59 HTTP routes**, **261 WebSocket
RPC methods (35 streams)**, **46 additional HTTP operations**, **4 raw WebSocket routes**,
and **23 CLI command families**. Named helpers are backed
by generic transports for future server additions. [INTERFACES.md](INTERFACES.md)
lists every operation, its source revision, authentication and coverage limits.

## Documentation

- This README: installation and interface examples.
- [Launch and follow a thread](docs/THREADS.md) with optional live updates.
- [Authentication](docs/AUTHENTICATION.md): MCP, native credentials, guest cookies and media tickets.
- [Troubleshooting](docs/TROUBLESHOOTING.md): errors, scopes, lifecycle and stream ACKs.
- [Stream contract](docs/STREAM_CONTRACT.md): resume cursors, ordering and full inventory.
- [Supervised board reader](docs/BOARD_READER.md): reconnect, local service auth and normalized events.
- [Interface inventory](INTERFACES.md): every pinned operation and compatibility limits.
- [Live testing](LIVE_TESTING.md), [contributing](CONTRIBUTING.md) and [release checklist](https://github.com/dl-alexandre/t3-elixir/blob/main/RELEASE.md).

Generate the searchable API reference with `mix docs` and open `doc/index.html`.
The API reference is available on [HexDocs](https://hexdocs.pm/t3).

## Installation

Add the Hex dependency to your Mix project.

```elixir
{:t3, "~> 0.6.3"}
```

For a Git checkout, use `{:t3, github: "dl-alexandre/t3-elixir", tag: "v0.6.3"}`.
Local development can use `{:t3, path: "/path/to/t3-elixir"}`.
Use the local checkout for the unreleased 0.6.4 examples below.

Dependencies handle the hard parts: ConduitMCP for MCP/OAuth, Finch for HTTP,
Mint.WebSocket for WebSocket framing, Multipart for uploads, Exile for subprocess IO/lifecycle, and ExDoc
for documentation. Exile builds native code and requires a C compiler and `make`.
No JavaScript runtime or Python is required to use the SDK.

## Reduce a shell catalog

Keep one catalog per environment and fold each shell callback in order.
Pass the resulting changes to a board cache or an application-owned index.

```elixir
{shell, changes} = T3.Shell.apply_with_changes(shell, event)
rows = T3.Board.apply(rows, changes, host: host)

for {id, thread} <- shell.threads do
  {id, T3.Thread.Status.from_shell(thread)}
end
```

Start with `T3.Shell.new()` and an empty board map. A completed run may still
have background work holding completion. Match `:unknown` flags explicitly.
See the [Fleet Board migration](docs/BOARD_READER.md#reduce-a-shell-catalog)
for replay, incremental updates and model and lineage helpers.

Starting in 0.6.1, use [`T3.Board.apply_with_changes/3`](docs/BOARD_EVENTS.md#mirror-changed-rows)
when another cache needs just the final rows and deletions for a batch.
You can also [link to a thread](docs/THREADS.md#link-to-a-thread) from a
catalog row without opening an MCP session.

In 0.6.3, [buffer thread updates](docs/BOARD_EVENTS.md#buffer-thread-updates)
without losing a newer edit when an older edit arrives late. See the
[board options](docs/BOARD_EVENTS.md#choose-board-fields) and
[smaller shell view](docs/BOARD_READER.md#migrate-fleet-board).
For a single read, use [scoped local access](docs/AUTHENTICATION.md#one-shot-local-rpc).
For explicit writes on an existing native connection, see
[native thread commands](docs/THREADS.md#native-thread-commands).

In 0.6.4, [reconcile separate shell and detail caches](docs/BOARD_EVENTS.md#reconcile-shell-and-detail)
and [prepare thread chunks before transfer](docs/BOARD_EVENTS.md#prepare-before-transfer).
The [Fleet Board example](docs/BOARD_READER.md#incremental-shell-views)
covers incremental compaction and poll invalidation. Use
[history windows](docs/THREADS.md#read-older-history) for older activity.

## Launch and follow a run

Starting in 0.5.0, you can launch a thread and wait for its outcome. Choose a
project with a default model and connect an MCP client approved for
`orchestration:read` and `orchestration:operate`. Use `T3.Threads` for lower-level
operations.

```elixir
project = T3.project(client, project_id)
{:ok, thread} = T3.start_thread(project, "Fix the failing tests")
{:ok, result} = T3.await(thread, timeout: :timer.minutes(10))
result.status
```

Check the returned status even when the wait succeeds. If T3 restarts the run,
`T3.await/2` follows the restart and returns its run ID. `T3.cancel(thread)`
targets only the original run. Use `T3.thread(project, thread_id, run_id)` to
resume tracking a run. For streaming, supply native RPC credentials and an event
callback to `T3.subscribe/2`. The [thread guide](docs/THREADS.md) covers
sign-in, structured output, timeouts and supervised subscriptions.

Starting in 0.5.1, a board can [subscribe by thread ID](docs/THREADS.md#subscribe-by-thread-id)
with native RPC credentials alone. Pass the ID to `T3.Thread.subscription_spec/2`
or `T3.subscribe/2` to follow the thread across runs. See the
[multi-host board example](docs/BOARD_READER.md#supervise-threads-across-hosts)
or run `mix run examples/subscribe_thread.exs` with `T3_THREAD_ID`,
`T3_RPC_URL` and a read-only `T3_ENVIRONMENT_TOKEN`.

## MCP: sign in and list threads

```sh
mix deps.get
mix run examples/list_threads.exs
```

Open the printed URL and approve read-only access in T3, then select a project.
A temporary loopback listener handles the callback. Set `T3_MCP_URL` for another
environment; the default is `http://127.0.0.1:3773/mcp`. Set `T3_PROJECT_ID` to skip
the project prompt. Credentials stay in memory; the example closes its connection.

Inside your own tool:

```elixir
mcp_url = System.get_env("T3_MCP_URL", "http://127.0.0.1:3773/mcp")
client = T3.new(url: mcp_url)
{:ok, client} = T3.OAuth.login(client, open: &IO.puts/1)
{:ok, client} = T3.connect(client)
try do
  {:ok, result} = T3.Projects.list(client)
  {:ok, %{"projects" => projects}} = T3.Result.data(result)

  case projects do
    [%{"id" => project_id} | _] ->
      {:ok, result} = T3.Threads.list(client, %{"projectId" => project_id, "limit" => 10})
      IO.inspect(T3.Result.data(result), label: "Threads in the first project")
    [] ->
      IO.puts("Register a project in T3 first.")
  end
after
  T3.close(client)
end
```

`connect/1` starts a linked supervised connection. Helpers return the full MCP
result envelope; `T3.Result.data/1` extracts structuredContent or a JSON text block.
Failures return `{:error, %T3.Error{}}`; a tool's `isError` becomes `kind: :tool`.
Optional argument maps use T3's original string keys. External clients must supply
explicit project/thread targets; they do not inherit the agent context of this IDE.

Every known MCP operation has an exact wire-name helper:

```elixir
T3.Tools.t3_thread_configure(client, %{"threadId" => id})
T3.Tools.t3_queue(client, %{"threadId" => id, "action" => "list"})
T3.Tools.t3_worktree_list(client, %{"threadId" => id})
T3.Tools.list_thread_pull_requests(client, %{"threadId" => id})
T3.call_tool(client, "any_new_advertised_tool", %{})
```

Shorter category modules cover threads, projects, tasks, environments, schedules,
queues, pending requests, attachments, worktrees, pull requests, previews, devices
and HTML rendering. `T3.Catalog.compare/1` reports differences from a server's
actual discovered tools. Some tools require a T3-launched agent context and are
not exposed to external OAuth clients even with full access.

## HTTP JSON

HTTP credentials are configured separately; an MCP OAuth token does not imply
access to the application HTTP APIs. See [native credential setup](docs/AUTHENTICATION.md#native-http-and-effect-rpc)
for a read-scoped token issued by the T3 host. Later examples use caller-selected
`thread_id`, `tab_id`, URLs and media/share inputs.

```elixir
environment_origin = System.get_env("T3_HTTP_URL", "http://127.0.0.1:3773")
http = T3.HTTP.new(base_url: environment_origin,
  token: System.fetch_env!("T3_ENVIRONMENT_TOKEN"))
{:ok, response} = T3.HTTP.Orchestration.thread_transcript(http, thread_id)
response.body

T3.HTTP.call(http, :orchestration_thread_history_page,
  params: %{"threadId" => thread_id}, query: %{"cursor" => cursor})
```

Named modules cover metadata, auth, OAuth, orchestration, projects, PR diffs,
Connect and webhooks. Use `json: map`, `form: map`, or `body: bytes` for the
contract's payload encoding. `T3.HTTP.upload/4` posts attachment bytes to a
same-origin relative upload URL, preserving signed queries. `request/4` permits
new same-origin routes. Responses retain status/headers/body; Inspect hides data.
No automatic redirects, retries, cookie jar or token renewal is enabled. Set
`auth_scheme: "DPoP"` and a `dpop` proof header for proof-bound credentials.

## WebSocket RPC and subscriptions

For a read-only board, use `T3.Shell.subscription_spec/1` for discovery
and `T3.Thread.projection(rpc, thread_id, timeout: 5_000)` for a bounded
view of one thread. See the [board migration guide](docs/BOARD_READER.md#migrate-fleet-board)
and [projection error handling](docs/THREADS.md#read-a-thread-projection).

Obtain an RPC ticket with an appropriately scoped environment credential:

```elixir
{:ok, response} = T3.HTTP.Auth.web_socket_ticket_for(http, "rpc")
{:ok, rpc} = T3.RPC.start_link(url: websocket_url, ticket: response.body["ticket"])
try do
  {:ok, config} = T3.RPC.Methods.server_get_config(rpc)
  {:ok, id} = T3.RPC.subscribe(rpc, "orchestration.subscribeShell", %{})
  receive do
    {:t3_rpc, ^id, {:chunk, values}} ->
      IO.inspect(values)
      :ok = T3.RPC.ack(rpc, id)
    {:t3_rpc, ^id, {:done, _}} -> :ok
    {:t3_rpc, ^id, {:error, error}} -> IO.puts(Exception.message(error))
  after
    5_000 -> IO.puts("No update within five seconds")
  end
  :ok = T3.RPC.unsubscribe(rpc, id)
after
  T3.RPC.close(rpc)
end
```

Alternatively supply an environment `token:` directly, with caller-supplied
`dpop:` proof when required. T3 rejects MCP OAuth client credentials on this
surface. `T3.RPC.Methods` exposes every catalog method; `call/4` and `subscribe/4`
accept arbitrary method strings. Streams require explicit ACK after consuming a
chunk; each subscription delivers at most one unacknowledged chunk at a time, in
arrival order. Chunks the server sends before the ACK wait in a per-subscription
queue (`:max_queued_chunks`, default 64; exceeding it fails only that
subscription), and `{:done, _}`/`{:error, _}` arrive only after the last chunk
before them is acknowledged. Deadlines, bounded pending requests, subscriber monitoring, cancellation,
connection cleanup and server-request replies are implemented. Calls are never
replayed after disconnect. Constructing/signing DPoP proofs remains caller-owned.

## Guest shares, browser and device streams

Additional routes outside the typed HTTP contract are covered by `T3.HTTP.Raw`,
`Guest`, `Media` and `DeviceHub`. These include guest redemption/messages/history,
SSE updates, asset downloads/ranges, capability uploads, browser file pickers,
OTLP traces, screenshots, accessibility and device MJPEG/AVCC/WebRTC signalling.
Guest cookies, share parameters and media credentials are supplied explicitly.

```elixir
T3.HTTP.Guest.stream(http, fn
  {:event, event} -> IO.puts(event.data); :cont
  _ -> :cont
end, query: %{"share" => share_id}, headers: [{"cookie", guest_cookie}], timeout: 60_000)

multipart = T3.HTTP.multipart(%{}, [{"files", "/absolute/path/to/file.png"}])
T3.HTTP.Media.preview_upload(http, multipart,
  query: %{"threadId" => thread_id, "tabId" => tab_id, "chooser" => chooser_id})
```

`HTTP.stream/5` provides binary chunks or incremental SSE events with callback
backpressure, byte/event bounds and hard deadlines. `start_stream/5` and
`cancel_stream/1` manage cancellable Tasks. Callback `self()` is its isolated
worker; capture the caller PID when forwarding events. Media bytes are not
transcoded, and WebRTC signalling does not itself decode/play a WebRTC session.

For preview JPEG frames or device raw WebSockets, use a media ticket and the
separate raw transport (not Effect RPC):

```elixir
{:ok, response} = T3.HTTP.Auth.web_socket_ticket_for(http, "media")
{:ok, socket} = T3.WebSocket.Routes.preview(websocket_origin, thread_id, tab_id,
  ticket: response.body["ticket"])
try do
  receive do
    {:t3_web_socket, ^socket, ref, {:binary, jpeg}} ->
      consume_jpeg(jpeg)
      :ok = T3.WebSocket.Routes.preview_ack(socket, ref)
    {:t3_web_socket, ^socket, ref, {:text, _status}} ->
      :ok = T3.WebSocket.ack(socket, ref)
    {:t3_web_socket, ^socket, {:closed, _}} -> :ok
    {:t3_web_socket, ^socket, {:error, error}} -> IO.puts(Exception.message(error))
  after
    5_000 -> IO.puts("No frame within five seconds")
  end
after
  T3.WebSocket.close(socket)
end
```

Other raw routes cover device discovery, simulator and emulator channels.
`T3.WebSocket` preserves text/binary frames and supports send/ACK/ping/pong,
backlog/partial-message limits, owner monitoring and idle/lifetime deadlines.
Local ACK releases delivery memory; preview ACK also sends its server protocol ACK.

## Local CLI

```elixir
cli = T3.CLI.new(executable: "t3", timeout: 30_000)
T3.CLI.version(cli)
T3.CLI.commands(cli) # discover this installed version
T3.CLI.project(cli, ["--help"])
T3.CLI.run(cli, ["any-command", "literal argument with spaces"])
T3.CLI.run(cli, ["thread", "send", thread_id, "-"], input: "message via stdin")
```

Arguments are passed without a shell. Command-family helpers and a generic runner
support the installed executable, with bounded output/deadlines, streaming,
stdin/EOF and cancellation. Linux/macOS are supported; there is no PTY emulator
or arbitrary inherited-file-descriptor API. CLI commands can differ by release.
The SDK does not upgrade or start T3 automatically. Set `T3CODE_CLI_PATH` to select
the executable when it is not on `PATH`. See `T3.CLI` documentation for interactive
process IO.

## Authentication and lifecycle

MCP sign-in explicitly requests `orchestration:read` by default. To request writes,
pass `scope: "orchestration:read orchestration:operate"`; T3 approval still sets
the allowed permission mode. HTTPS/WSS are required except on loopback.

For apps with their own callback, use `T3.OAuth.begin/2` and `complete/2`. Store the
flow privately and consume it once. Tokens are secret-wrapped. T3.Application
runs a shared in-memory store; Finch and OAuth store options can be configured.
Loopback OAuth enables Conduit's explicit development exception;
private HTTPS OAuth hosts may need `oauth_options: [allow_private: ["your-CIDR"]]`.
The simple MCP facade uses the signed-in bearer token; it does not automatically
refresh an existing connection. Reauthorize and reconnect when needed, or use
Conduit's managed OAuth APIs for refresh. Do not log callbacks or secret results.

After an ambiguous mutation timeout, inspect T3 state before retrying: work may
have started. The SDK preserves T3's original wire payloads and relies on the
server for TypeScript schema validation; it does not invent local typed models
or elevate permissions. Static inventories describe the pinned upstream contract,
not a guarantee of access to every operation on every installed server.

## Development and package inventory

```sh
mix t3.interfaces
mix t3.interfaces --json
mix format --check-formatted
mix compile --warnings-as-errors
mix test --warnings-as-errors
mix docs --warnings-as-errors
mix hex.build
```

Version 0.4.0 adds `:telemetry` events and configurable `T3.Application` Finch/OAuth
store options. Finch 0.24 and 0.25 are supported. Tests cover actual ephemeral
HTTP/WebSocket fixtures and subprocesses, complete
catalog routing, session handling, OAuth, streaming back-pressure, cancellation,
errors and bounds. The running T3 server's metadata, OAuth discovery/registration,
CLI version/help and unauthenticated WebSocket protocol responses were checked.
Authenticated live HTTP/RPC operations and destructive operations were not run.

Conduit is pinned to `~> 0.11.0`; it includes Plug/Bandit, server-related runtime
processes and an exact NimbleOptions 1.1.1 dependency.

The package/application name is `t3`, maintained in `dl-alexandre/t3-elixir`.

## CI, live testing and release readiness

The local fixture suite excludes live tests by default. See [LIVE_TESTING.md](LIVE_TESTING.md)
for opt-in read-only probes and [RELEASE.md](https://github.com/dl-alexandre/t3-elixir/blob/main/RELEASE.md) for the CI matrix and publication
checklist. GitHub Actions checks Elixir 1.18 / OTP 27, 1.19 / OTP 28 and
1.20.5 / OTP 29.1.2 on Linux, plus 1.20.5 / OTP 29.1.2 on macOS.
