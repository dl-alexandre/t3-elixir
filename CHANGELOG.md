# Changelog

## 0.6.4 — 2026-12-18

- Keep separate shell and detail observations with `T3.Board.project/2`.
  Use `reconcile/2` to select run and message evidence independently.
  An older detail window can no longer override a provably newer shell
  run when using this opt-in path. A shell removal identifies the list a
  thread left. Only a confirmed deletion sets `evidence.deleted?`.
- **Sorting change for adopters of reconciliation.** The combined row's
  `last_turn_at` belongs to the selected run. Consumers sorting by broader
  activity can keep using the times in `evidence.activity.shell` and
  `evidence.activity.detail`. Existing `Board.apply/3` output is unchanged.
- Prepare detached, policy-bound thread inputs with `T3.Board.prepare/2`.
  Preparation and buffer admission charge the same bytes per item. Ordinary
  snippets also release their backing message binary.
- Compact changed shell rows with `T3.Shell.apply_with_changes/3`.
  Choose a board view or omit message previews in a metadata view.
- Track subscription progress and invalidate late polls with the pure
  `T3.RPC.Subscription` reducer. It reports `:begin_required` when a new
  connection needs a generation. Existing Reader callbacks are unchanged.
- Classify command outcomes and produce bounded diagnostic fields with
  `T3.Error.outcome/1`, `tags/1` and `safe_summary/1`. Pass `:command` as
  the second argument to `outcome` or `safe_summary` for known writes.
- Read one history window at a time with `T3.Thread.History`. Expand a
  deferred group through its anchor with the experimental `History.work/3`. Inspect
  pending requests observed in a projection with
  `T3.Thread.Request.from_projection/1`. Coverage remains explicit.

## 0.6.3 — 2026-12-17

- Preserve board ordering across chunks with `T3.Board.compact/1` and
  `T3.Board.Buffer`. Admission reports full buffers and oversized chunks
  explicitly. Inspect original stream boundaries with `T3.RPC.Stream.signals/1`.
- Filter message roles, provider turns, runs and activity timestamps with
  opt-in board options. Keep a smaller shell view with `T3.Shell.compact/2`.
  Sparse shell updates switching to a different latest run now discard
  the previous run's timestamps. Latest-run selection uses ordinals or
  request times to distinguish runs when IDs are missing.
- Open a one-shot local connection with `T3.LocalAuth.with_rpc/2`. Observe
  cleanup failures and separate reader timings for credential acquisition,
  connection, subscription setup and synchronization. Setup errors carry
  `:setup_failed`. Local credential issuance reads only CLI stdout and
  attempts revocation if a session ID parses but credential validation fails.
- Launch, dispatch and settle through `T3.RPC.Thread` with caller-owned IDs
  and no automatic retries. Readers reject `launchThread`, `dispatchCommand`,
  `forceStopThread` and `stopWorkflow` in the orchestration namespace as
  subscription, catch-up and health check methods.
- Reject invalid JSON inputs to RPC calls, subscriptions and replies with
  `:invalid_json` while keeping the connection and pending calls alive.
- Build hosted thread links with `T3.Thread.path/2` and
  `T3.Thread.hosted_url/3`. Native links keep their existing encoding.

## 0.6.1 — 2026-12-17

- A positive request count after an earlier clear now reports pending work.
  The request ID and blocking flags remain unknown until a summary arrives.
- A later user message now supersedes a completed run's user-only card even
  when the card supplies only `requestedAt`.
- Use `T3.Board.apply_with_changes/3` to mirror the final changed rows and
  deletions from a batch. The reducer processes every input in order.
- Read the public environment ID with `T3.HTTP.Metadata.environment_id/1`
  and build native thread links with `T3.Thread.url/2`.

## 0.6.0 — 2026-12-17

- Fold shell snapshots, enrichment, replay and live updates per environment
  with `T3.Shell.new/0` and `T3.Shell.apply/2`. Track synchronization
  separately from receipt of an authoritative snapshot.
- Feed mirrors or `T3.Board.apply/3` with ordered changes from
  `T3.Shell.apply_with_changes/2`. Existing board rows and calls remain
  supported. Legacy archive moves can now use the location alone.
- Interpret merged rows with `T3.Thread.Status`, `T3.Thread.Request`,
  `T3.Thread.Lineage` and `T3.Thread.Model`. Unknown flags use `:unknown`.
  See the [migration guide](docs/BOARD_READER.md#reduce-a-shell-catalog).

## 0.6.0-rc.1 — 2026-12-17

- First release candidate for the shell catalog and lifecycle helpers.
  The stable release retains the same runtime code.

## 0.5.2 — 2026-12-17

- Read a bounded thread projection by ID with `T3.Thread.projection/3`.
  The helper checks the returned identity and leaves the RPC connection open.
- Recognize confirmed missing projections with `T3.Error.thread_not_found?/1`.
  The original RPC error remains in `details`. Inspect now hides error details.
- Supervise the active shell with `T3.Shell.subscription_spec/1`. Every
  connection requests a fresh snapshot by default. Resume is opt-in.
- Preserve omitted status, activity, message and ordering fields in sparse
  `thread.updated` events, including across archive transitions.

## 0.5.1 — 2026-12-17

- Subscribe by thread ID with `T3.Thread.subscription_spec/2` or `T3.subscribe/2`.
  Supply `:connect` and `:on_event` to follow a thread across runs using native
  RPC alone. Existing run handles keep their supervisor child IDs.
- Pass `:key` to customize the chunk and cursor key, and `:id` to override a
  supervisor child ID. Both subscription forms share the same resumable reader.
- Reject thread commands used as repeating health checks.
- Reject missing or blank run IDs before sending a wait or cancellation
  request, even when a caller builds or modifies a handle manually.

## 0.5.0 — 2026-12-17

- Bind an MCP client with `T3.project/3` and launch a run with
  `T3.start_thread/3`. Reattach with `T3.thread/3`, wait with `T3.await/2`
  and interrupt the selected run with `T3.cancel/2`. Waits follow restarts,
  preserve structured output and distinguish server instructions, deadlines
  and transport timeouts.
- Add `T3.subscribe/2`, bounded `T3.unsubscribe/2` and `T3.Thread.subscription_spec/2`
  with named readers, cursor persistence and five reconnects by default.
- Add optional retry limits to `T3.RPC.Reader`. Report the failure stage,
  sanitized reason and scheduled delay in telemetry, and signal exhausted retries.
- Report upstream contract drift and warn when tracked sources change again.
- Require Mint 1.12.1 or later and HPAX 1.1.1 or later within their 1.x series
  to include upstream HTTP and TLS security fixes. Update both dependencies
  if your application locks older versions.

## 0.4.2 — 2026-12-02

- Fix `T3.RPC` stopping the connection when the server sends a second
  subscription `Chunk` before the first is acknowledged. The live server does
  this for a fresh `orchestration.subscribeThread` with
  `"requestCompletionMarker" => true` (snapshot and `synchronized` marker back to
  back), and it made `T3.RPC.Reader`'s `{:error, :busy}` deferral unsafe. Such
  chunks now wait in a per-subscription FIFO queue and are delivered one at a
  time after each `ack/2`; a subscription `Exit` is held until the last chunk
  before it is acknowledged. The new `:max_queued_chunks` option (default 64)
  bounds the queue; exceeding it fails only that subscription with an
  `:overloaded` error and interrupts it.

## 0.4.1 — 2026-11-27

- Stabilize the test suite on hosted CI runners by raising the default
  `assert_receive` timeout to 5 seconds; this fixes intermittent macOS failures
  seen on the 0.4.0 tag build. No library behaviour changes.

## 0.4.0 — 2026-11-26

- Sync the upstream contract to `d8a52dda31d8e2fe65b183cc97d1e4457d9c2396`:
  93 MCP tools, 59 HTTP routes, 261 RPC methods (35 streams), 46 raw HTTP routes,
  and the `t3 v0.1.12` CLI inventory. Add issue, feedback, theme and workflow
  MCP modules plus HTTP voice and peer-link helpers.
- Add dynamic MCP client version metadata and resilient named `:owner` handling
  in `T3.RPC.WorkQueue`.
- Fall back to `T3CODE_CLI_PATH` when selecting the `T3.CLI` executable.
- Make `T3.Application` supervision children configurable, including Finch and
  OAuth store options.
- Add `:telemetry` instrumentation and expand `@spec` coverage.
- Update CI compatibility for Elixir `~> 1.18` and Finch 0.25, retaining Finch
  0.24 support.
- Set the HexDocs `source_ref` and add a Changelog link.

## 0.3.0 — 2026-11-05

- Add opt-in stream resume checkpoints using supported `afterSequence` inputs,
  with load/save hooks and cursor helpers that ignore enrichment high-waters.
- Add bounded asynchronous work admission with deferred ACK/backpressure.
- Add opt-in reusable bearer RPC ticket caching bounded by server/session expiry.
- Clarify remote environment credentials, sequence ordering and full inventory.
- Correct ticket documentation: bearer tickets are reusable; DPoP proofs are not.

## 0.2.0 — 2026-11-05

- Add supervised RPC readers with reconnect, re-subscription, catch-up reads,
  bounded backoff, optional health checks and consumption-before-ACK callbacks.
- Add local service authentication with scoped CLI-issued session caching,
  lazy renewal, revocation and fresh RPC tickets without browser sign-in.
- Add host-aware board rows and reducers for live shell/thread stream payloads.
- Document confirmed live stream shapes and complete board supervision/ACK examples.

## 0.1.0 — 2026-11-05

- Add publication guides for authentication, troubleshooting and contributing.
- Validate documentation examples and links; fix fast CLI exit handling found by CI.

- Name the Hex package and OTP application `t3`; use the `t3-elixir` repository.

- Target OTP 29 and Elixir 1.20; pin the project to OTP 29.1.2 / Elixir 1.20.5.

- Verify Elixir 1.20.5 / OTP 29.1.2 and update current-runtime CI targets.

- Configure Linux/macOS CI on Elixir 1.20 / OTP 29; add release-readiness checks.
- Add opt-in read-only live tests, excluded from normal test runs.

- Cover all 71 known MCP tools with canonical and category helpers.
- Add authenticated discovery, catalog comparison, context notes and pagination bounds.
- Implement all 38 declared HTTP routes with named modules, binary uploads and generic access.
- Add real Effect WebSocket RPC, all 211 method helpers and 27 stream methods.
- Support explicit stream acknowledgements, deadlines, cancellation and disconnect cleanup.
- Add 45 raw HTTP operations, guest SSE, multipart uploads and binary media streaming.
- Add 4 raw WebSocket media/device routes with explicit ACK/backlog bounds.
- Add shell-free CLI execution, command discovery, streaming stdin/output and process termination.
- Use ConduitMCP, Finch, Mint.WebSocket and Exile rather than reimplement their protocols.
- Pin upstream contract revision and publish a full offline interface inventory.
- Generate ExDoc documentation and a local Hex archive; require Elixir 1.20.
