defmodule T3.RPCFixture.Socket do
  @behaviour WebSock
  def init(state), do: {:ok, state}

  def handle_in({body, [opcode: :text]}, state) do
    frame = JSON.decode!(body)
    send(state.owner, {:rpc_frame, self(), frame})

    case frame do
      %{"_tag" => "Request", "id" => id, "tag" => "echo", "payload" => payload} ->
        success(state, id, payload)

      %{"_tag" => "Request", "id" => id, "tag" => "fail"} ->
        push(state, %{
          "_tag" => "Exit",
          "requestId" => id,
          "exit" => %{
            "_tag" => "Failure",
            "cause" => [%{"_tag" => "Fail", "error" => %{"message" => "bad request"}}]
          }
        })

      %{"_tag" => "Request", "id" => id, "tag" => "stream"} ->
        push(%{state | stream: id}, %{"_tag" => "Chunk", "requestId" => id, "values" => [1, 2]})

      %{"_tag" => "Request", "id" => id, "tag" => "chunks", "payload" => payload} ->
        burst(state, id, payload)

      %{"_tag" => "Ack", "requestId" => id} when id == state.stream ->
        success(state, id, "finished")

      %{"_tag" => "Request", "tag" => "disconnect"} ->
        {:stop, :normal, state}

      %{"_tag" => "Request", "tag" => "server_request"} ->
        push(state, %{
          "_tag" => "Request",
          "id" => "from-server",
          "tag" => "client.prompt",
          "payload" => %{"question" => "hello"},
          "headers" => []
        })

      %{"_tag" => "Ping"} ->
        push(state, %{"_tag" => "Pong"})

      _ ->
        {:ok, state}
    end
  end

  def handle_info({:push, value}, state), do: push(state, value)

  # Send `count` chunks without waiting for any Ack, like the live T3 server does
  # for a snapshot followed by its completion marker. `batch` puts every message
  # in one WebSocket frame; otherwise each message is its own frame. `exit`
  # appends a successful Exit after the chunks.
  defp burst(state, id, payload) do
    messages =
      Enum.map(1..payload["count"], &%{"_tag" => "Chunk", "requestId" => id, "values" => [&1]})

    messages =
      if payload["exit"],
        do:
          messages ++
            [
              %{
                "_tag" => "Exit",
                "requestId" => id,
                "exit" => %{"_tag" => "Success", "value" => "finished"}
              }
            ],
        else: messages

    if payload["batch"],
      do: {:push, {:text, JSON.encode!(messages)}, state},
      else: {:push, Enum.map(messages, &{:text, JSON.encode!(&1)}), state}
  end

  defp success(state, id, value),
    do:
      push(state, %{
        "_tag" => "Exit",
        "requestId" => id,
        "exit" => %{"_tag" => "Success", "value" => value}
      })

  defp push(state, value), do: {:push, {:text, JSON.encode!(value)}, state}
end

defmodule T3.RPCFixture.Plug do
  @behaviour Plug
  import Plug.Conn
  def init(opts), do: opts

  def call(conn, opts) do
    conn = fetch_query_params(conn)
    send(opts[:owner], {:rpc_upgrade, conn.query_params, conn.req_headers})

    if conn.query_params["orchestrationProtocol"] == "2" and
         (get_req_header(conn, "authorization") in [
            ["Bearer synthetic-token"],
            ["DPoP synthetic-token"]
          ] or
            conn.query_params["wsTicket"] == "synthetic-ticket") do
      conn
      |> upgrade_adapter(
        :websocket,
        {T3.RPCFixture.Socket, %{owner: opts[:owner], stream: nil}, []}
      )
      |> halt()
    else
      send_resp(conn, 401, "")
    end
  end
end

defmodule T3.RPCTest do
  use ExUnit.Case, async: true
  alias T3.{RPC, Error}

  setup do
    server =
      start_supervised!(
        {Bandit,
         plug: {T3.RPCFixture.Plug, owner: self()},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {:ok, url: "ws://127.0.0.1:#{port}/ws"}
  end

  defp rpc(url, opts \\ []) do
    {:ok, pid} =
      RPC.start_link(Keyword.merge([url: url, token: "synthetic-token", owner: self()], opts))

    on_exit(fn -> RPC.close(pid) end)
    pid
  end

  test "unary request, exact payload, typed failure and keepalive", %{url: url} do
    pid = rpc(url)
    assert {:ok, %{"projectId" => "one"}} = RPC.call(pid, "echo", %{"projectId" => "one"})
    assert_receive {:rpc_upgrade, %{"orchestrationProtocol" => "2"}, headers}
    assert {"authorization", "Bearer synthetic-token"} in headers

    assert_receive {:rpc_frame, _,
                    %{"_tag" => "Request", "headers" => [], "payload" => %{"projectId" => "one"}}}

    assert {:error, %Error{kind: :rpc, details: [%{"error" => %{"message" => "bad request"}}]}} =
             RPC.call(pid, "fail")

    assert :ok = RPC.ping(pid)
    assert {:ok, 42} = RPC.call(pid, "echo", 42)
  end

  test "ticket authentication stays in upgrade and connection status is redacted", %{url: url} do
    pid = rpc(url, token: nil, ticket: "synthetic-ticket")
    assert_receive {:rpc_upgrade, %{"wsTicket" => "synthetic-ticket"}, headers}
    refute List.keymember?(headers, "authorization", 0)
    refute inspect(:sys.get_status(pid)) =~ "synthetic-ticket"
    assert {:ok, %{}} = RPC.call(pid, "echo")
  end

  describe "T3.Thread.projection/3" do
    test "uses the caller's connection and returns the matching wire projection", %{url: url} do
      pid = rpc(url)
      projection = %{"thread" => %{"id" => "one"}, "runs" => [], "extra" => true}

      assert {:ok, ^projection} =
               projection_reply(pid, %{"_tag" => "Success", "value" => projection})

      assert {:ok, "still open"} = RPC.call(pid, "echo", "still open")
    end

    test "rejects a missing or mismatched identity even on a successful exit", %{url: url} do
      pid = rpc(url)

      for data <- [%{"thread" => %{"id" => "two"}}, %{"thread" => nil}, %{}, nil] do
        assert {:error, %Error{kind: :protocol, details: ^data} = error} =
                 projection_reply(pid, %{"_tag" => "Success", "value" => data})

        refute Error.thread_not_found?(error)
      end
    end

    test "classifies only a typed missing projection for this thread, keeping the cause", %{
      url: url
    } do
      pid = rpc(url)
      cause = missing_projection("one")

      assert {:error,
              %Error{
                kind: :not_found,
                code: :thread_not_found,
                details: %Error{kind: :rpc, details: ^cause} = original
              } = error} =
               projection_reply(pid, %{"_tag" => "Failure", "cause" => cause})

      assert Error.thread_not_found?(error)
      assert Error.thread_not_found?(original)
      refute inspect(error) =~ "private-response"
      refute inspect(original) =~ "private-response"
      refute Exception.message(error) =~ "private-response"

      assert {:error, %Error{kind: :protocol} = other} =
               projection_reply(pid, %{"_tag" => "Failure", "cause" => missing_projection("two")})

      refute Error.thread_not_found?(other)
    end

    test "never guesses absence from generic, ambiguous or unrelated failures", %{url: url} do
      pid = rpc(url)
      [failure] = missing_projection("one")
      auth = put_in(failure, ["error", "_tag"], "EnvironmentAuthorizationError")

      for cause <- [
            [auth],
            [failure, auth],
            [%{"_tag" => "Fail", "error" => %{"not_found" => false}}],
            [
              put_in(failure, ["error", "cause"], %{
                "message" => "thread not found",
                "code" => 404
              })
            ],
            [put_in(failure, ["error", "cause", "cause", "name"], "ProjectNotFoundError")],
            [put_in(failure, ["error", "cause", "threadId"], "other")],
            [put_in(failure, ["error", "cause", "cause", "threadId"], "other")],
            [put_in(failure, ["error", "threadId"], "")],
            %{"name" => "ProjectionStoreThreadNotFoundError"}
          ] do
        assert {:error, %Error{kind: :rpc, details: ^cause} = error} =
                 projection_reply(pid, %{"_tag" => "Failure", "cause" => cause})

        refute Error.thread_not_found?(error)
      end

      refute Error.thread_not_found?(%Error{kind: :not_found, code: :project_not_found})

      for kind <- [:http, :transport, :timeout, :auth] do
        refute Error.thread_not_found?(%Error{kind: kind, code: 404, details: [failure]})
      end

      refute Error.thread_not_found?(%{"not_found" => false})
    end

    test "validates options before sending and preserves transport timeouts", %{url: url} do
      pid = rpc(url)

      for id <- ["", " \n", nil],
          do: assert_raise(ArgumentError, fn -> T3.Thread.projection(pid, id) end)

      assert_raise ArgumentError, fn -> T3.Thread.projection(pid, "one", after_sequence: 2) end
      refute_received {:rpc_frame, _, _}

      assert {:error, %Error{kind: :timeout} = timeout} =
               T3.Thread.projection(pid, "one", timeout: 25)

      refute Error.thread_not_found?(timeout)
      assert_receive {:rpc_frame, _, %{"_tag" => "Request", "id" => id}}
      assert_receive {:rpc_frame, _, %{"_tag" => "Interrupt", "requestId" => ^id}}
      assert {:ok, 1} = RPC.call(pid, "echo", 1)
    end
  end

  defp projection_reply(pid, exit) do
    task = Task.async(fn -> T3.Thread.projection(pid, "one", timeout: 5_000) end)

    assert_receive {:rpc_frame, socket,
                    %{
                      "_tag" => "Request",
                      "tag" => "orchestration.getThreadProjection",
                      "id" => request_id,
                      "payload" => payload
                    }}

    assert payload == %{"threadId" => "one"}
    send(socket, {:push, %{"_tag" => "Exit", "requestId" => request_id, "exit" => exit}})
    Task.await(task)
  end

  defp missing_projection(id) do
    [
      %{
        "_tag" => "Fail",
        "error" => %{
          "_tag" => "OrchestrationV2GetThreadProjectionError",
          "threadId" => id,
          "message" => "private-response",
          "cause" => %{
            "name" => "OrchestratorProjectionError",
            "cause" => %{"name" => "ProjectionStoreThreadNotFoundError"}
          }
        }
      }
    ]
  end

  test "subscription chunks are acknowledged explicitly and completed", %{url: url} do
    pid = rpc(url)
    assert {:ok, id} = RPC.subscribe(pid, "stream")
    assert_receive {:t3_rpc, ^id, {:chunk, [1, 2]}}
    refute_receive {:t3_rpc, ^id, {:done, _}}, 20
    assert :ok = RPC.ack(pid, id)
    assert_receive {:t3_rpc, ^id, {:done, "finished"}}
    assert {:error, %Error{kind: :protocol}} = RPC.ack(pid, id)
  end

  test "unsubscribe and owner death send Interrupt", %{url: url} do
    pid = rpc(url)
    {:ok, id} = RPC.subscribe(pid, "hold")
    assert :ok = RPC.unsubscribe(pid, id)
    assert_receive {:rpc_frame, _, %{"_tag" => "Interrupt", "requestId" => ^id}}
    parent = self()

    owner =
      spawn(fn ->
        {:ok, request} = RPC.subscribe(pid, "hold")
        send(parent, {:owned, request})

        receive do
          :quit -> :ok
        end
      end)

    assert_receive {:owned, owned_id}
    send(owner, :quit)
    assert_receive {:rpc_frame, _, %{"_tag" => "Interrupt", "requestId" => ^owned_id}}
  end

  test "deadlines cancel requests without replay", %{url: url} do
    pid = rpc(url)
    assert {:error, %Error{kind: :timeout}} = RPC.call(pid, "hold", %{}, timeout: 20)
    assert_receive {:rpc_frame, _, %{"_tag" => "Request", "id" => id}}
    assert_receive {:rpc_frame, _, %{"_tag" => "Interrupt", "requestId" => ^id}}
    refute_receive {:rpc_frame, _, %{"_tag" => "Request"}}, 20
  end

  test "disconnect fails pending calls and subscriptions", %{url: url} do
    pid = rpc(url)
    {:ok, id} = RPC.subscribe(pid, "hold")
    assert {:error, %Error{kind: kind}} = RPC.call(pid, "disconnect")
    assert kind in [:closed, :transport]
    assert_receive {:t3_rpc, ^id, {:error, %Error{}}}
    assert {:error, %Error{kind: :closed}} = RPC.call(pid, "echo")
  end

  test "server-originated requests can be answered", %{url: url} do
    pid = rpc(url)
    {:ok, id} = RPC.subscribe(pid, "server_request")

    assert_receive {:t3_rpc_request, ^pid, "from-server", "client.prompt",
                    %{"question" => "hello"}}

    assert :ok = RPC.respond(pid, "from-server", {:ok, "answer"})

    assert_receive {:rpc_frame, _,
                    %{
                      "_tag" => "Exit",
                      "requestId" => "from-server",
                      "exit" => %{"_tag" => "Success", "value" => "answer"}
                    }}

    RPC.unsubscribe(pid, id)
  end

  test "limits are validated and pending work is bounded", %{url: url} do
    assert {:error, %Error{kind: :configuration}} = RPC.start_link(url: url, timeout: 0)
    assert {:error, %Error{kind: :configuration}} = RPC.start_link(url: "ws://example.com/ws")
    pid = rpc(url, max_pending: 1)
    {:ok, id} = RPC.subscribe(pid, "hold")
    assert {:error, %Error{kind: :overloaded}} = RPC.call(pid, "echo")
    RPC.unsubscribe(pid, id)
  end

  test "DPoP credentials use the matching authorization scheme", %{url: url} do
    pid = rpc(url, dpop: "synthetic-proof")
    assert_receive {:rpc_upgrade, _, headers}
    assert {"authorization", "DPoP synthetic-token"} in headers
    assert {"dpop", "synthetic-proof"} in headers
    assert {:ok, %{}} = RPC.call(pid, "echo")
  end

  test "scoped protocol errors fail only their named requests", %{url: url} do
    pid = rpc(url)
    {:ok, first} = RPC.subscribe(pid, "hold")
    {:ok, second} = RPC.subscribe(pid, "hold")
    assert_receive {:rpc_frame, socket, %{"id" => ^first}}

    send(
      socket,
      {:push,
       %{
         "_tag" => "ClientProtocolError",
         "requestIds" => [first],
         "error" => %{"message" => "invalid"}
       }}
    )

    assert_receive {:t3_rpc, ^first, {:error, %Error{kind: :protocol}}}
    refute_receive {:t3_rpc, ^second, _}, 20
    assert :ok = RPC.unsubscribe(pid, second)
  end

  test "upgrade packet preserves an immediately following server frame" do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

    {:ok, port} = :inet.port(listener)

    server =
      spawn(fn ->
        {:ok, socket} = :gen_tcp.accept(listener)
        {:ok, request} = :gen_tcp.recv(socket, 0, 2000)
        [_, key] = Regex.run(~r/sec-websocket-key: ([^\r]+)\r/i, request)

        accept =
          :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11") |> Base.encode64()

        body =
          JSON.encode!(%{
            "_tag" => "Request",
            "id" => "early",
            "tag" => "hello",
            "payload" => %{}
          })

        frame = <<0x81, byte_size(body)>> <> body

        :gen_tcp.send(
          socket,
          "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{accept}\r\n\r\n" <>
            frame
        )

        receive do
          :done -> :gen_tcp.close(socket)
        end
      end)

    on_exit(fn ->
      :gen_tcp.close(listener)
      send(server, :done)
    end)

    {:ok, pid} = RPC.start_link(url: "ws://127.0.0.1:#{port}/ws", owner: self())
    assert_receive {:t3_rpc_request, ^pid, "early", "hello", %{}}
    assert :ok = RPC.close(pid)
    send(server, :done)
  end

  test "unfinished oversized RPC frames are bounded before a final fragment" do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

    {:ok, port} = :inet.port(listener)

    server =
      spawn(fn ->
        {:ok, socket} = :gen_tcp.accept(listener)
        {:ok, request} = :gen_tcp.recv(socket, 0, 2000)
        [_, key] = Regex.run(~r/sec-websocket-key: ([^\r]+)\r/i, request)

        accept =
          :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11") |> Base.encode64()

        frame = <<0x01, 40>> <> String.duplicate("a", 40)

        :gen_tcp.send(
          socket,
          "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{accept}\r\n\r\n" <>
            frame
        )

        :gen_tcp.recv(socket, 0, 2000)
        :gen_tcp.close(socket)
      end)

    on_exit(fn ->
      :gen_tcp.close(listener)
      if Process.alive?(server), do: Process.exit(server, :kill)
    end)

    {:ok, pid} = RPC.start_link(url: "ws://127.0.0.1:#{port}/ws", max_message_bytes: 4)
    monitor = Process.monitor(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}
  end

  for batch <- [true, false] do
    @tag batch: batch
    test "back-to-back chunks are delivered one per ack (batch: #{batch})", %{
      url: url,
      batch: batch
    } do
      pid = rpc(url)
      {:ok, other} = RPC.subscribe(pid, "hold")
      {:ok, id} = RPC.subscribe(pid, "chunks", %{"count" => 3, "batch" => batch})

      assert_receive {:t3_rpc, ^id, {:chunk, [1]}}
      refute_receive {:t3_rpc, ^id, _}, 50
      assert {:ok, "alive"} = RPC.call(pid, "echo", "alive")

      assert :ok = RPC.ack(pid, id)
      assert_receive {:t3_rpc, ^id, {:chunk, [2]}}
      refute_receive {:t3_rpc, ^id, _}, 20
      assert :ok = RPC.ack(pid, id)
      assert_receive {:t3_rpc, ^id, {:chunk, [3]}}
      assert :ok = RPC.ack(pid, id)
      assert {:error, %Error{kind: :protocol}} = RPC.ack(pid, id)

      for _ <- 1..3, do: assert_receive({:rpc_frame, _, %{"_tag" => "Ack", "requestId" => ^id}})
      refute_receive {:t3_rpc, ^other, _}, 20
      assert Process.alive?(pid)
      assert :ok = RPC.unsubscribe(pid, other)
      assert :ok = RPC.unsubscribe(pid, id)
    end
  end

  test "an Exit after queued chunks is delivered after the last ack", %{url: url} do
    pid = rpc(url)
    {:ok, id} = RPC.subscribe(pid, "chunks", %{"count" => 2, "exit" => true})

    assert_receive {:t3_rpc, ^id, {:chunk, [1]}}
    refute_receive {:t3_rpc, ^id, _}, 50
    assert :ok = RPC.ack(pid, id)
    assert_receive {:t3_rpc, ^id, {:chunk, [2]}}
    refute_receive {:t3_rpc, ^id, _}, 20
    assert :ok = RPC.ack(pid, id)
    assert_receive {:t3_rpc, ^id, {:done, "finished"}}

    assert_receive {:rpc_frame, _, %{"_tag" => "Ack", "requestId" => ^id}}
    assert_receive {:rpc_frame, _, %{"_tag" => "Ack", "requestId" => ^id}}
    refute_receive {:rpc_frame, _, %{"requestId" => ^id}}, 50
    assert :sys.get_state(pid).pending == %{}
    assert {:error, %Error{kind: :protocol}} = RPC.ack(pid, id)
  end

  test "a held Exit is not overtaken by the subscription deadline", %{url: url} do
    pid = rpc(url)
    {:ok, id} = RPC.subscribe(pid, "chunks", %{"count" => 1, "exit" => true}, timeout: 50)

    assert_receive {:t3_rpc, ^id, {:chunk, [1]}}
    refute_receive {:t3_rpc, ^id, _}, 150
    assert :ok = RPC.ack(pid, id)
    assert_receive {:t3_rpc, ^id, {:done, "finished"}}
    refute_receive {:rpc_frame, _, %{"_tag" => "Interrupt"}}, 20
    assert :sys.get_state(pid).pending == %{}
  end

  test "exceeding the chunk queue bound fails only that subscription", %{url: url} do
    assert {:error, %Error{kind: :configuration}} =
             RPC.start_link(url: url, token: "synthetic-token", max_queued_chunks: 0)

    pid = rpc(url, max_queued_chunks: 2)
    {:ok, other} = RPC.subscribe(pid, "hold")
    caller = Task.async(fn -> RPC.call(pid, "slow") end)
    assert_receive {:rpc_frame, socket, %{"_tag" => "Request", "tag" => "slow", "id" => slow}}

    # One delivered + two queued fit; the fourth chunk exceeds the bound.
    {:ok, id} = RPC.subscribe(pid, "chunks", %{"count" => 4, "batch" => true})
    assert_receive {:t3_rpc, ^id, {:chunk, [1]}}

    assert_receive {:t3_rpc, ^id,
                    {:error,
                     %Error{
                       kind: :overloaded,
                       message: "RPC subscription chunk queue limit exceeded"
                     }}}

    assert_receive {:rpc_frame, _, %{"_tag" => "Interrupt", "requestId" => ^id}}
    refute_receive {:t3_rpc, ^id, _}, 20
    assert {:error, %Error{kind: :protocol}} = RPC.ack(pid, id)

    send(
      socket,
      {:push, %{"_tag" => "Exit", "requestId" => slow, "exit" => %{"_tag" => "Success"}}}
    )

    assert {:ok, nil} = Task.await(caller)
    assert {:ok, 1} = RPC.call(pid, "echo", 1)
    refute_receive {:t3_rpc, ^other, _}, 20
    assert Map.keys(:sys.get_state(pid).pending) == [other]
  end

  test "unsubscribe and owner exit drop queued chunks", %{url: url} do
    pid = rpc(url)
    {:ok, id} = RPC.subscribe(pid, "chunks", %{"count" => 3, "exit" => true})
    assert_receive {:t3_rpc, ^id, {:chunk, [1]}}
    assert :ok = RPC.unsubscribe(pid, id)
    refute_receive {:t3_rpc, ^id, _}, 50
    assert :sys.get_state(pid).pending == %{}
    assert {:error, %Error{kind: :protocol}} = RPC.ack(pid, id)

    parent = self()

    owner =
      spawn(fn ->
        {:ok, request} = RPC.subscribe(pid, "chunks", %{"count" => 3, "batch" => true})
        assert_receive {:t3_rpc, ^request, {:chunk, [1]}}
        send(parent, {:owned, request})

        receive do
          :quit -> :ok
        end
      end)

    assert_receive {:owned, owned_id}
    send(owner, :quit)
    assert_receive {:rpc_frame, _, %{"_tag" => "Interrupt", "requestId" => ^owned_id}}
    assert :sys.get_state(pid).pending == %{}
    assert {:ok, "alive"} = RPC.call(pid, "echo", "alive")
  end

  test "a chunk for a unary call is still a protocol error", %{url: url} do
    pid = rpc(url)
    monitor = Process.monitor(pid)
    {:ok, id} = RPC.subscribe(pid, "hold")
    caller = Task.async(fn -> RPC.call(pid, "slow") end)
    assert_receive {:rpc_frame, socket, %{"tag" => "slow", "id" => slow}}
    send(socket, {:push, %{"_tag" => "Chunk", "requestId" => slow, "values" => [1]}})
    assert {:error, %Error{kind: :protocol}} = Task.await(caller)
    assert_receive {:t3_rpc, ^id, {:error, %Error{kind: :protocol}}}
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}
  end

  test "catalog covers all pinned methods with generated helpers" do
    methods = RPC.Catalog.methods()
    assert length(methods) == 261
    assert Enum.count(methods, & &1["stream"]) == 35
    assert {:ok, %{"stream" => true}} = RPC.Catalog.fetch("orchestration.subscribeShell")
    Code.ensure_loaded!(RPC.Methods)
    assert function_exported?(RPC.Methods, :server_get_config, 3)
    assert function_exported?(RPC.Methods, :orchestration_subscribe_shell, 3)
  end
end
