defmodule T3.LocalAuthTest.Socket do
  @behaviour WebSock
  def init(state), do: {:ok, state}
  def handle_in(_, state), do: {:ok, state}
  def handle_info(_, state), do: {:ok, state}
end

defmodule T3.LocalAuthTest.TicketFixture do
  import Plug.Conn
  def init(opts), do: opts

  def call(%{request_path: "/ws"} = conn, :denied), do: send_resp(conn, 401, "private")

  def call(%{request_path: "/ws"} = conn, owner) do
    send(owner, {:auth, get_req_header(conn, "authorization")})
    conn |> upgrade_adapter(:websocket, {T3.LocalAuthTest.Socket, nil, []}) |> halt()
  end

  def call(conn, opts) do
    {owner, expires_at} =
      if is_pid(opts),
        do: {opts, DateTime.utc_now() |> DateTime.add(300) |> DateTime.to_iso8601()},
        else: {opts.owner, opts.expires_at}

    send(owner, {:ticket_request, conn.request_path, get_req_header(conn, "authorization")})
    ticket = "private-ticket-#{System.unique_integer([:positive])}"

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, JSON.encode!(%{"ticket" => ticket, "expiresAt" => expires_at}))
  end
end

defmodule T3.LocalAuthTest do
  use ExUnit.Case, async: true
  alias T3.{CLI, LocalAuth}

  setup do
    dir = Path.join(System.tmp_dir!(), "t3-local-auth-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    exe = Path.join(dir, "t3-fixture")

    File.write!(exe, """
    #!/bin/sh
    printf '%s\n' "$*" >> "$FIXTURE_DIR/commands"
    if [ "$3" = "revoke" ] && [ -f "$FIXTURE_DIR/fail_revoke" ]; then exit 2; fi
    if [ "$3" = "issue" ]; then
      if [ -f "$FIXTURE_DIR/warn" ]; then printf 'diagnostic on stderr\n' >&2; fi
      count=0
      if [ -f "$FIXTURE_DIR/count" ]; then read -r count < "$FIXTURE_DIR/count"; fi
      count=$((count + 1))
      printf '%s' "$count" > "$FIXTURE_DIR/count"
      if [ "$FIXTURE_FAIL" = "yes" ]; then
        printf 'private-failed-token'; exit 7
      fi
      printf '{"sessionId":"session-%s","token":"private-token-%s","expiresAt":"%s"}' "$count" "$count" "$FIXTURE_EXPIRY"
    fi
    """)

    File.chmod!(exe, 0o700)
    expiry = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()
    cli = CLI.new(executable: exe, env: [{"FIXTURE_DIR", dir}, {"FIXTURE_EXPIRY", expiry}])
    on_exit(fn -> File.rm_rf!(dir) end)
    %{cli: cli, dir: dir}
  end

  defp scoped(cli, owner \\ self()) do
    server =
      start_supervised!(
        {Bandit,
         plug: {T3.LocalAuthTest.TicketFixture, owner},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    [base_url: "http://127.0.0.1:#{port}", cli: cli]
  end

  test "rejects remote origins before issuance and revokes after a failed handshake", %{
    cli: cli,
    dir: dir
  } do
    opts = scoped(cli, :denied)
    remote = Keyword.put(opts, :base_url, "https://example.com")

    for origin <- ["http://localhost:invalid", "http://127.0.0.1:70000"] do
      assert {:error, %T3.Error{kind: :configuration}} =
               LocalAuth.with_rpc(Keyword.put(opts, :base_url, origin), fn _ -> flunk() end)
    end

    assert {:error,
            %T3.Error{
              kind: :configuration,
              code: :setup_failed,
              details: %T3.Error{code: :non_local_origin}
            }} =
             LocalAuth.with_rpc(remote, fn _ -> flunk() end)

    refute File.exists?(Path.join(dir, "commands"))

    assert {:error, %T3.Error{code: :setup_failed, details: %T3.Error{} = original} = error} =
             LocalAuth.with_rpc(opts, fn _ -> flunk() end)

    assert error.kind == original.kind
    refute inspect(error) =~ "private"
    assert File.read!(Path.join(dir, "commands")) =~ "auth session revoke session-1"
  end

  test "only setup failures get tagged, even if the callback reports a transport failure", %{
    cli: cli
  } do
    opts = scoped(cli)
    result = {:error, %T3.Error{kind: :transport, code: :outcome_unknown}}
    assert ^result = LocalAuth.with_rpc(opts, fn _ -> result end)
  end

  test "CLI diagnostics cannot corrupt a valid session or prevent revocation", %{
    cli: cli,
    dir: dir
  } do
    File.touch!(Path.join(dir, "warn"))
    assert :ok = LocalAuth.with_rpc(scoped(cli), fn _ -> :ok end)
    assert_receive {:auth, ["Bearer private-token-1"]}
    assert File.read!(Path.join(dir, "commands")) =~ "auth session revoke session-1"
  end

  test "an invalid credential is revoked using the parsed session and original base directory", %{
    cli: cli,
    dir: dir
  } do
    for {expiry, n} <- [{"2000-01-01T00:00:00Z", 1}, {"invalid", 2}] do
      cli = %{cli | env: List.keystore(cli.env, "FIXTURE_EXPIRY", 0, {"FIXTURE_EXPIRY", expiry})}
      opts = [cli: cli, base_dir: dir, base_url: "http://localhost"]

      assert {:error, %T3.Error{code: :setup_failed, details: %T3.Error{code: :issue_failed}}} =
               LocalAuth.with_rpc(opts, fn _ -> flunk() end)

      assert File.read!(Path.join(dir, "commands")) =~
               "auth session revoke session-#{n} --base-dir #{dir}"
    end
  end

  test "scopes RPC lifetime to the callback, even on nonlocal returns", %{cli: cli, dir: dir} do
    opts = scoped(cli)
    assert {:ok, pid} = LocalAuth.with_rpc(opts, fn pid -> {:ok, pid} end)
    assert_receive {:auth, ["Bearer private-token-1"]}
    refute Process.alive?(pid)
    assert {:error, :business} = LocalAuth.with_rpc(opts, fn _ -> {:error, :business} end)
    assert catch_throw(LocalAuth.with_rpc(opts, fn _ -> throw(:original) end)) == :original
    assert catch_exit(LocalAuth.with_rpc(opts, fn _ -> exit(:original) end)) == :original

    assert {:error, %T3.Error{kind: :configuration}} =
             LocalAuth.with_rpc([timeout: -1] ++ opts, fn _ -> flunk() end)

    commands = File.read!(Path.join(dir, "commands"))
    assert commands =~ "--ttl 1m"
    assert commands =~ "--scope orchestration:read"
    for i <- 1..5, do: assert(commands =~ "auth session revoke session-#{i}")
  end

  test "reports both cleanup failures without masking exceptions or leaking data", %{
    cli: cli,
    dir: dir
  } do
    opts = scoped(cli)
    event = [:t3, :local_auth, :cleanup]
    ref = make_ref()
    :ok = :telemetry.attach(ref, event, &T3.TelemetryTestHandler.handle/4, self())
    on_exit(fn -> :telemetry.detach(ref) end)
    File.touch!(Path.join(dir, "fail_revoke"))

    assert_raise RuntimeError, "original", fn ->
      LocalAuth.with_rpc(opts, fn rpc ->
        :ok = T3.RPC.close(rpc)
        raise "original"
      end)
    end

    for stage <- [:close, :revoke] do
      assert_receive {:telemetry_event, ^event, %{count: 1}, metadata}
      assert metadata == %{stage: stage, outcome: :error}
    end
  end

  test "issues explicit scopes with literal arguments and hides token", %{cli: cli, dir: dir} do
    assert {:ok, credential} = LocalAuth.issue(cli: cli, base_dir: "/tmp/t3 data", ttl: "7d")
    assert credential.session_id == "session-1"
    refute inspect(credential) =~ "private-token"
    assert :ok = LocalAuth.revoke(credential, cli: cli, base_dir: "/tmp/t3 data")
    commands = File.read!(Path.join(dir, "commands"))
    assert commands =~ "--scope orchestration:read"
    assert commands =~ "--ttl 7d"
    assert commands =~ "--base-dir /tmp/t3 data"
    assert commands =~ "auth session revoke session-1"
  end

  test "reuses a session across reconnects, supports invalidation and revokes shutdown", %{
    cli: cli,
    dir: dir
  } do
    auth = start_supervised!({LocalAuth, cli: cli, base_url: "http://127.0.0.1:3773"})
    assert {:ok, first} = LocalAuth.connection_options(auth)
    assert first[:url] == "ws://127.0.0.1:3773/ws"
    assert first[:token] == "private-token-1"
    assert {:ok, ^first} = LocalAuth.connection_options(auth)
    assert File.read!(Path.join(dir, "count")) == "1"
    refute inspect(:sys.get_status(auth)) =~ "private-token"
    assert :ok = LocalAuth.invalidate(auth)
    assert {:ok, options} = LocalAuth.connection_options(auth)
    assert options[:token] == "private-token-2"
    stop_supervised!(LocalAuth)
    commands = File.read!(Path.join(dir, "commands"))
    assert commands =~ "auth session revoke session-1"
    assert commands =~ "auth session revoke session-2"
  end

  test "renews near expiry and revokes prior owned session", %{cli: cli, dir: dir} do
    auth =
      start_supervised!(
        {LocalAuth, cli: cli, base_url: "http://[::1]:3773", renew_before: 7_200_000}
      )

    assert {:ok, first} = LocalAuth.connection_options(auth)
    assert first[:url] == "ws://[::1]:3773/ws"
    assert {:ok, second} = LocalAuth.connection_options(auth)
    refute first[:token] == second[:token]
    assert File.read!(Path.join(dir, "commands")) =~ "auth session revoke session-1"
  end

  test "mints a new route-bound ticket per connect but reuses its environment session", %{
    cli: cli,
    dir: dir
  } do
    server =
      start_supervised!(
        {Bandit,
         plug: {T3.LocalAuthTest.TicketFixture, self()},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    auth =
      start_supervised!({LocalAuth, cli: cli, base_url: "http://127.0.0.1:#{port}", ticket: true})

    assert {:ok, first} = LocalAuth.connection_options(auth)
    assert {:ok, second} = LocalAuth.connection_options(auth)
    assert first[:ticket] != second[:ticket]
    refute Keyword.has_key?(first, :token)
    assert first[:url] == "ws://127.0.0.1:#{port}/ws"

    for _ <- 1..2 do
      assert_receive {:ticket_request, "/api/auth/websocket-ticket/rpc",
                      ["Bearer private-token-1"]}
    end

    assert File.read!(Path.join(dir, "count")) == "1"
  end

  test "opt-in ticket caching expires and is invalidated with its parent session", %{
    cli: cli,
    dir: dir
  } do
    {_, url} = ticket_server(DateTime.utc_now() |> DateTime.add(300) |> DateTime.to_iso8601())

    auth =
      start_supervised!(
        {LocalAuth, cli: cli, base_url: url, ticket: true, ticket_cache_ttl: 30_000}
      )

    assert {:ok, first} = LocalAuth.connection_options(auth)
    assert {:ok, ^first} = LocalAuth.connection_options(auth)
    assert :sys.get_state(auth).ticket.until <= System.system_time(:millisecond) + 30_000
    assert_receive {:ticket_request, _, _}
    refute_receive {:ticket_request, _, _}, 20
    refute inspect(:sys.get_status(auth)) =~ first[:ticket]
    :sys.replace_state(auth, fn state -> put_in(state, [:ticket, :until], 0) end)
    assert {:ok, second} = LocalAuth.connection_options(auth)
    refute first[:ticket] == second[:ticket]
    assert File.read!(Path.join(dir, "count")) == "1"
    assert :ok = LocalAuth.invalidate(auth)
    assert {:ok, third} = LocalAuth.connection_options(auth)
    refute second[:ticket] == third[:ticket]
    assert File.read!(Path.join(dir, "commands")) =~ "auth session revoke session-1"
  end

  test "ticket cache respects both server ticket expiry and parent session expiry", %{cli: cli} do
    server_expiry = DateTime.utc_now() |> DateTime.add(30) |> DateTime.to_iso8601()
    {server, url} = ticket_server(server_expiry)

    auth =
      start_supervised!(
        {LocalAuth, cli: cli, base_url: url, ticket: true, ticket_cache_ttl: 3_600_000}
      )

    assert {:ok, _} = LocalAuth.connection_options(auth)
    {:ok, expiry, _} = DateTime.from_iso8601(server_expiry)
    assert :sys.get_state(auth).ticket.until == DateTime.to_unix(expiry, :millisecond)
    stop_supervised!(LocalAuth)
    stop_supervised!(server)

    parent_expiry = DateTime.utc_now() |> DateTime.add(30) |> DateTime.to_iso8601()

    cli = %{
      cli
      | env: List.keyreplace(cli.env, "FIXTURE_EXPIRY", 0, {"FIXTURE_EXPIRY", parent_expiry})
    }

    {_, url} = ticket_server(DateTime.utc_now() |> DateTime.add(300) |> DateTime.to_iso8601())

    auth =
      start_supervised!(
        {LocalAuth,
         cli: cli, base_url: url, ticket: true, ticket_cache_ttl: 3_600_000, renew_before: 0}
      )

    assert {:ok, _} = LocalAuth.connection_options(auth)
    {:ok, expiry, _} = DateTime.from_iso8601(parent_expiry)
    assert :sys.get_state(auth).ticket.until == DateTime.to_unix(expiry, :millisecond)
  end

  test "does not cache tickets without a valid server expiry", %{cli: cli} do
    {_, url} = ticket_server("not-an-expiry")

    auth =
      start_supervised!(
        {LocalAuth, cli: cli, base_url: url, ticket: true, ticket_cache_ttl: 30_000}
      )

    assert {:ok, _} = LocalAuth.connection_options(auth)
    assert {:ok, _} = LocalAuth.connection_options(auth)
    assert :sys.get_state(auth).ticket == nil
    assert_receive {:ticket_request, _, _}
    assert_receive {:ticket_request, _, _}
  end

  test "remote LocalAuth error points callers to environment-token authentication", %{
    cli: cli,
    dir: dir
  } do
    assert {:error, %T3.Error{kind: :configuration, code: :non_local_origin} = error} =
             LocalAuth.start_link(cli: cli, base_url: "https://remote.example")

    assert error.message =~ "environment token"
    refute File.exists?(Path.join(dir, "commands"))
  end

  defp ticket_server(expiry) do
    id = {:ticket_fixture, make_ref()}

    server =
      start_supervised!(%{
        id: id,
        start:
          {Bandit, :start_link,
           [
             [
               plug: {T3.LocalAuthTest.TicketFixture, %{owner: self(), expires_at: expiry}},
               ip: {127, 0, 0, 1},
               port: 0,
               startup_log: false
             ]
           ]}
      })

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {id, "http://127.0.0.1:#{port}"}
  end

  test "fails closed for non-loopback URLs and invalid scope defaults", %{cli: cli, dir: dir} do
    for url <- [
          "https://example.com",
          "http://127.0.0.1:3773/path",
          "http://user@localhost",
          "http://localhost?token=x"
        ] do
      assert {:error, %T3.Error{kind: :configuration}} =
               LocalAuth.start_link(cli: cli, base_url: url)
    end

    assert {:error, %T3.Error{}} = LocalAuth.issue(cli: cli, scopes: [])
    refute File.exists?(Path.join(dir, "commands"))
  end

  test "does not expose command output on issuance failure", %{cli: cli} do
    cli = %{cli | env: [{"FIXTURE_FAIL", "yes"} | cli.env]}
    assert {:error, error} = LocalAuth.issue(cli: cli)
    refute inspect(error) =~ "private-failed-token"
    assert error.details == nil
  end
end
