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

  def handle_info(:disconnect, state), do: {:stop, :normal, state}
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

  test "invalid JSON cannot disconnect a pending call or subscription", %{url: url} do
    pid = rpc(url, max_pending: 3)
    task = Task.async(fn -> RPC.call(pid, "hold") end)
    assert_receive {:rpc_frame, socket, %{"tag" => "hold", "id" => id}}
    {:ok, sub} = RPC.subscribe(pid, "stream")
    assert_receive {:t3_rpc, ^sub, {:chunk, [1, 2]}}

    for bad <- [{"private", 1}, <<255>>, %{"items" => [self()]}] do
      assert {:error, %Error{kind: :configuration, code: :invalid_json} = error} =
               RPC.call(pid, "echo", bad)

      refute inspect(error) =~ "private"
      assert {:error, %Error{kind: :configuration}} = RPC.subscribe(pid, "bad", bad)
      assert {:error, %Error{kind: :configuration}} = RPC.Methods.server_get_config(pid, bad)
    end

    assert :ok = RPC.ack(pid, sub)
    assert_receive {:t3_rpc, ^sub, {:done, "finished"}}

    send(
      socket,
      {:push,
       %{"_tag" => "Exit", "requestId" => id, "exit" => %{"_tag" => "Success", "value" => 42}}}
    )

    assert Task.await(task) == {:ok, 42}
    assert {:ok, "usable"} = RPC.call(pid, "echo", "usable")
    refute_received {:rpc_frame, _, %{"tag" => "bad"}}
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

  describe "native thread writes" do
    alias T3.RPC.Thread

    @launch [
      command_id: "launch",
      project_id: "p",
      thread_id: "t",
      title: "Fixture",
      model_selection: %{"instanceId" => "local", "model" => "example"},
      runtime_mode: "approval-required",
      interaction_mode: "default",
      workspace_strategy: %{"type" => "root"},
      reuse_existing_thread: false,
      initial_message: %{"messageId" => "intro", "text" => "private", "attachments" => []}
    ]
    @dispatch [
      command_id: "send",
      message_id: "m",
      created_by: "agent",
      creation_source: "server",
      mode: {:steer_active, "r"}
    ]

    test "launch retains IDs and validates both target identities and optional sequence", %{
      url: url
    } do
      pid = rpc(url)
      invoke = fn -> Thread.launch(pid, @launch) end

      reply = %{
        "threadId" => "t",
        "projection" => %{"thread" => %{"id" => "t", "projectId" => "p"}},
        "resumed" => false
      }

      for good <- [reply, Map.merge(reply, %{"sequence" => 0, "resumed" => true})] do
        {payload, {:ok, ^good}} = command_reply(invoke, "orchestration.launchThread", good)
        assert payload["threadId"] == "t"
        assert payload["projectId"] == "p"
        assert payload["initialMessage"] == @launch[:initial_message]
        assert payload["commandId"] == "launch"
        assert payload["reuseExistingThread"] == false
      end

      for bad <- [
            Map.put(reply, "threadId", "other"),
            Map.put(reply, "sequence", -1),
            put_in(reply, ["projection", "thread", "id"], "other"),
            put_in(reply, ["projection", "thread", "projectId"], "other"),
            Map.delete(reply, "resumed"),
            %{"secret" => "private"}
          ] do
        {_, {:error, %Error{kind: :protocol, code: :outcome_unknown, details: ^bad} = error}} =
          command_reply(invoke, "orchestration.launchThread", bad)

        refute inspect(error) =~ "private"
      end
    end

    test "dispatch preserves caller IDs and run guards across explicit repeats", %{url: url} do
      pid = rpc(url)

      for mode <- [
            :start_immediately,
            :defer_start,
            :queue_after_active,
            {:restart_active, "r"},
            {:steer_active, "r"}
          ] do
        opts = Keyword.put(@dispatch, :mode, mode)
        invoke = fn -> Thread.dispatch(pid, "t", "hello", opts) end

        expected =
          case mode do
            {type, id} -> %{"type" => Atom.to_string(type), "targetRunId" => id}
            other -> %{"type" => Atom.to_string(other)}
          end

        for _ <- 1..2 do
          {payload, {:ok, %{"sequence" => 8}}} =
            command_reply(invoke, "orchestration.dispatchCommand", %{"sequence" => 8})

          assert payload == %{
                   "type" => "message.dispatch",
                   "threadId" => "t",
                   "commandId" => "send",
                   "messageId" => "m",
                   "text" => "hello",
                   "attachments" => [],
                   "createdBy" => "agent",
                   "creationSource" => "server",
                   "dispatchMode" => expected
                 }
        end
      end
    end

    test "settlement sends an unambiguous UTC timestamp", %{url: url} do
      pid = rpc(url)

      invoke = fn ->
        Thread.settle(pid, "t", command_id: "s", settled_at: "2026-01-01 10:00:00.123+02:00")
      end

      {payload, {:ok, _}} =
        command_reply(invoke, "orchestration.dispatchCommand", %{"sequence" => 0})

      assert payload["settledAt"] == "2026-01-01T08:00:00.123Z"

      for bad <- [nil, "2026-01-01T10:00:00", "invalid"] do
        assert {:error, %Error{code: :invalid_command}} =
                 Thread.settle(pid, "t", command_id: "s", settled_at: bad)
      end
    end

    test "writes on an already closed local connection report that nothing was sent", %{url: url} do
      pid = rpc(url)
      monitor = Process.monitor(pid)
      :ok = RPC.close(pid)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}

      for target <- [pid, :unregistered_t3_test_connection] do
        assert {:error, %Error{kind: :closed, code: :not_sent}} = Thread.launch(target, @launch)

        assert {:error, %Error{kind: :closed, code: :not_sent}} =
                 Thread.settle(target, "t", command_id: "s")

        assert {:error, %Error{kind: :closed, code: :not_sent}} =
                 Thread.dispatch(target, "t", "hello", @dispatch)
      end
    end

    test "settle preserves stale target and permission failures, rejects malformed successes", %{
      url: url
    } do
      pid = rpc(url)

      invoke = fn ->
        Thread.settle(pid, "t", command_id: "settle", expected_latest_run_id: "run")
      end

      {payload, {:ok, %{"sequence" => 0}}} =
        command_reply(invoke, "orchestration.dispatchCommand", %{"sequence" => 0})

      assert payload == %{
               "type" => "thread.settle",
               "threadId" => "t",
               "expectedLatestRunId" => "run",
               "commandId" => "settle"
             }

      for bad <- [%{}, %{"sequence" => nil}, %{"sequence" => -1}, %{"sequence" => 1.1}] do
        assert {_, {:error, %Error{code: :outcome_unknown}}} =
                 command_reply(invoke, "orchestration.dispatchCommand", bad)
      end

      for tag <- ["OrchestrationV2DispatchCommandError", "EnvironmentAuthorizationError"] do
        cause = [%{"_tag" => "Fail", "error" => %{"_tag" => tag, "message" => "private"}}]

        {_, {:error, %Error{kind: :rpc, details: ^cause} = error}} =
          command_reply(invoke, "orchestration.dispatchCommand", {:failure, cause})

        refute inspect(error) =~ "private"
      end
    end

    test "interrupted or malformed replies do not establish a write rejection", %{url: url} do
      pid = rpc(url)
      invoke = fn -> Thread.settle(pid, "t", command_id: "settle") end

      for cause <- [
            nil,
            [],
            [%{"_tag" => "Interrupt"}],
            [%{"_tag" => "Die", "defect" => "private"}],
            [
              %{"_tag" => "Fail", "error" => %{"_tag" => "EnvironmentAuthorizationError"}},
              %{"_tag" => "Die"}
            ]
          ] do
        {_,
         {:error,
          %Error{code: :outcome_unknown, details: %Error{kind: :rpc, details: ^cause}} = error}} =
          command_reply(invoke, "orchestration.dispatchCommand", {:failure, cause})

        refute inspect(error) =~ "private"
      end
    end

    test "configuration errors never reach the wire", %{url: url} do
      pid = rpc(url)

      for invalid <- [
            [],
            Keyword.delete(@launch, :command_id),
            Keyword.put(@launch, :project_id, " "),
            Keyword.put(@launch, :initial_message, %{"text" => "private"}),
            Keyword.put(
              @launch,
              :initial_message,
              Map.put(@launch[:initial_message], :messageId, "other")
            ),
            Keyword.put(@launch, :workspace_strategy, %{"type" => "root", type: "worktree"}),
            Keyword.put(
              @launch,
              :model_selection,
              Map.put(@launch[:model_selection], "options", [self()])
            ),
            Keyword.put(@launch, :thread_id, nil),
            Keyword.put(@launch, :runtime_mode, "unsafe"),
            [command_id: "extra"] ++ @launch
          ] do
        assert {:error, %Error{code: :invalid_command}} = Thread.launch(pid, invalid)
      end

      for mode <- [:steer_active, {:restart_active, ""}, {:defer_start, "r"}, :unknown] do
        assert {:error, %Error{code: :invalid_command}} =
                 Thread.dispatch(pid, "t", "private", Keyword.put(@dispatch, :mode, mode))
      end

      assert {:error, %Error{kind: :configuration}} =
               Thread.settle(pid, "t", command_id: "c", expected_latest_run_id: nil)

      assert {:error, %Error{kind: :configuration}} = Thread.settle(pid, "", command_id: "c")

      assert {:error, %Error{kind: :configuration}} =
               Thread.dispatch(
                 pid,
                 "t",
                 "private",
                 Keyword.put(@dispatch, :attachments, [%{"file" => self()}])
               )

      refute_receive {:rpc_frame, _, %{"_tag" => "Request"}}
    end

    test "timeout and disconnect after send never replay a write", %{url: url} do
      pid = rpc(url)

      assert {:error,
              %Error{kind: :timeout, code: :outcome_unknown, details: %Error{kind: :timeout}}} =
               Thread.dispatch(pid, "t", "hello", [timeout: 20] ++ @dispatch)

      assert_receive {:rpc_frame, _,
                      %{"_tag" => "Request", "payload" => %{"commandId" => "send"}}}

      task = Task.async(fn -> Thread.settle(pid, "t", command_id: "settle") end)

      assert_receive {:rpc_frame, socket,
                      %{"_tag" => "Request", "payload" => %{"commandId" => "settle"}}}

      send(socket, :disconnect)
      assert {:error, %Error{code: :outcome_unknown}} = Task.await(task)
      refute_receive {:rpc_frame, _, %{"_tag" => "Request"}}
    end
  end

  defp command_reply(fun, method, result) do
    task = Task.async(fun)

    assert_receive {:rpc_frame, socket, %{"tag" => ^method, "id" => id, "payload" => payload}},
                   1_000

    exit =
      case result do
        {:failure, cause} -> %{"_tag" => "Failure", "cause" => cause}
        value -> %{"_tag" => "Success", "value" => value}
      end

    send(socket, {:push, %{"_tag" => "Exit", "requestId" => id, "exit" => exit}})
    {payload, Task.await(task)}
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

    assert {:error, %Error{kind: :configuration, code: :invalid_json}} =
             RPC.respond(pid, "from-server", {:ok, <<255>>})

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
