defmodule T3.ThreadTest do
  use ExUnit.Case, async: true
  alias T3.Error

  @ids %{"threadId" => "thread-1", "runId" => "run-1"}
  @launch Map.merge(@ids, %{"projectId" => "project-1", "status" => "queued", "link" => "link"})
  @waiting Map.merge(@ids, %{"timedOut" => true, "status" => "running"})

  test "hosted routes encode each raw segment and enforce an explicit origin" do
    path = "/threads/env%2F1/thread%3Aa%2Fb%253A%2E%21%20%C3%A9"
    assert T3.Thread.path("env/1", "thread:a/b%3A.! é") == path

    assert T3.Thread.hosted_url("https://t3.example/", "env/1", "thread:a/b%3A.! é") ==
             "https://t3.example" <> path

    assert T3.Thread.hosted_url("http://[::1]:3773", "e", "a-_") ==
             "http://[::1]:3773/threads/e/a-_"

    assert T3.Thread.hosted_url("HTTPS://APP.example:443", "env", "t") ==
             "https://app.example/threads/env/t"

    assert T3.Thread.hosted_url("http://LOCALHOST:80/", "env", "t") ==
             "http://localhost/threads/env/t"

    assert T3.Thread.hosted_url("https://APP.example:8443/", "env", "t") ==
             "https://app.example:8443/threads/env/t"

    for id <- [nil, "", "  ", " env", "thread ", <<255>>, "..", ".", "a\nb"] do
      assert_raise ArgumentError, fn -> T3.Thread.path(id, "t") end
      assert_raise ArgumentError, fn -> T3.Thread.path("e", id) end
    end

    for origin <- [
          "http://t3.example",
          "https://token@host",
          "https://h/?x",
          "https://h/p",
          "https://h/#x",
          "https://h:70000",
          "https://h:invalid",
          "https://h%2Fother",
          "https://bad host"
        ] do
      assert_raise ArgumentError, fn -> T3.Thread.hosted_url(origin, "e", "t") end
    end
  end

  test "native links retain literal slashes and percent escapes in thread IDs" do
    assert T3.Thread.url("env-1", "thread:a/b%3A1") == "t3-thread://v2/env-1/thread:a/b%3A1"

    assert T3.Thread.url("remote", "thread:delegated-task:mcp%3A1") ==
             "t3-thread://v2/remote/thread:delegated-task:mcp%3A1"
  end

  test "links reject ambiguous environments and malformed IDs" do
    assert_raise ArgumentError, fn -> T3.Thread.url("env/other", "thread-1") end

    for invalid <- [nil, "", " ", "two words", "x\ny", "a?b", "a#b", "x>y", <<255>>] do
      assert_raise ArgumentError, fn -> T3.Thread.url(invalid, "thread-1") end
      assert_raise ArgumentError, fn -> T3.Thread.url("env", invalid) end
    end
  end

  defp project(replies) do
    owner = self()
    responses = start_supervised!({Agent, fn -> replies end})

    tool = fn name, args ->
      send(owner, {:tool, name, args})
      response = Agent.get_and_update(responses, fn [head | tail] -> {head, tail} end)

      case response do
        :denied ->
          %{isError: true, content: [%{type: "text", text: "denied"}]}

        :server_wait ->
          Process.sleep(args["timeoutMs"])
          %{structuredContent: Map.put(@waiting, "next", "end turn"), content: []}

        :slow ->
          Process.sleep(250)
          %{structuredContent: @waiting, content: []}

        {:text, data} ->
          %{content: [%{type: "text", text: JSON.encode!(data)}]}

        data ->
          %{structuredContent: data, content: []}
      end
    end

    server =
      start_supervised!(
        {Bandit,
         plug: {T3.TestFixture, owner: owner, tool: tool},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    {:ok, client} =
      T3.new(url: "http://127.0.0.1:#{port}/json", token: "fixture-token", timeout: 2_000)
      |> T3.connect()

    on_exit(fn -> T3.close(client) end)
    T3.project(client, "project-1")
  end

  test "launch once, wait across server timeouts and return structured output for that run" do
    done =
      Map.merge(@ids, %{"timedOut" => false, "status" => "completed", "output" => %{"n" => 4}})

    project = project([{:text, @launch}, @waiting, done])
    schema = %{"type" => "object"}

    assert {:ok, thread} =
             T3.start_thread(project, "Fix the failing tests",
               title: "Tests",
               output_schema: schema,
               client_request_id: "stable-id"
             )

    assert_receive {:tool, "t3_thread_launch", args}

    assert args == %{
             "title" => "Tests",
             "message" => "Fix the failing tests",
             "clientRequestId" => "stable-id",
             "outputSchema" => schema,
             "projectId" => "project-1"
           }

    refute inspect(thread) =~ "fixture-token"

    assert {:ok, %{status: "completed", output: %{"n" => 4}, raw: ^done}} =
             T3.await(thread,
               timeout: 300_000,
               until_output: true,
               until_delegated_work_settled: true
             )

    for _ <- 1..2 do
      assert_receive {:tool, "t3_thread_wait", wait}

      assert Map.drop(wait, ["timeoutMs"]) ==
               Map.merge(
                 @ids,
                 %{"untilOutput" => true, "untilDelegatedWorkSettled" => true}
               )

      assert wait["timeoutMs"] in 1..1_999
    end

    refute_receive {:tool, _, _}, 20
  end

  test "an interrupted run is an outcome, cancellation only targets the launched run" do
    project =
      project([
        @launch,
        Map.put(@ids, "status", "interrupt_requested"),
        Map.merge(@ids, %{"timedOut" => false, "status" => "interrupted"})
      ])

    {:ok, thread} = T3.start_thread(project, "Check tests\nDetails")

    assert_receive {:tool, "t3_thread_launch",
                    %{"title" => "Check tests", "message" => "Check tests\nDetails"}}

    assert {:ok, %{status: "interrupt_requested"}} = T3.cancel(thread, reason: "Stopped")
    assert_receive {:tool, "t3_thread_interrupt", args}
    assert args == Map.put(@ids, "reason", "Stopped")
    assert {:ok, %{status: "interrupted"}} = T3.await(thread)
  end

  test "next stops waiting, preserves instructions, and does not cancel or relaunch" do
    project = project([@launch, Map.put(@waiting, "next", "end turn")])
    {:ok, thread} = T3.start_thread(project, "Check")
    assert {:error, %Error{kind: :timeout, details: %{"next" => "end turn"}}} = T3.await(thread)
    assert_receive {:tool, "t3_thread_launch", _}
    assert_receive {:tool, "t3_thread_wait", _}
    refute_receive {:tool, _, _}, 20
  end

  test "await follows a restart but all operations keep targeting the original run" do
    pending = Map.put(@waiting, "runId", "continuation")
    done = Map.merge(pending, %{"timedOut" => false, "status" => "completed", "output" => 42})
    project = project([pending, done, Map.put(@ids, "status", "interrupted")])
    thread = T3.thread(project, "thread-1", "run-1")

    assert {:ok, %{run_id: "continuation", status: "completed", output: 42}} = T3.await(thread)

    for _ <- 1..2 do
      assert_receive {:tool, "t3_thread_wait", %{"threadId" => "thread-1", "runId" => "run-1"}}
    end

    assert {:ok, %{run_id: "run-1", status: "interrupted"}} = T3.cancel(thread)
    assert_receive {:tool, "t3_thread_interrupt", @ids}
    refute_receive {:tool, _, _}, 20
  end

  test "a targeted interrupt must identify the requested run and thread" do
    reply = Map.put(@ids, "status", "interrupt_requested")

    project =
      project([
        Map.put(reply, "runId", "different"),
        Map.put(reply, "threadId", "different"),
        %{"threadId" => "thread-1", "runId" => nil, "status" => "no_active_run"}
      ])

    thread = T3.thread(project, "thread-1", "run-1")
    for _ <- 1..3, do: assert({:error, %Error{kind: :protocol}} = T3.cancel(thread))
  end

  test "a server using the requested wait can return next before the transport expires" do
    thread = T3.thread(project([:server_wait]), "thread-1", "run-1")

    assert {:error, %Error{kind: :timeout, code: :next, details: %{"next" => "end turn"}}} =
             T3.await(thread, timeout: 1_000)

    assert_receive {:tool, "t3_thread_wait", %{"timeoutMs" => ms}}
    assert ms in 1..999
    refute_received {:tool, _, _}
  end

  test "immediate timeout replies are paced and share the original deadline" do
    # A fourth request within 250 ms would bypass the minimum 100 ms interval.
    thread = T3.thread(project([@waiting, @waiting, @waiting, :denied]), "thread-1", "run-1")

    assert {:error, %Error{kind: :timeout, code: :deadline, details: nil}} =
             T3.await(thread, timeout: 250)

    assert_receive {:tool, "t3_thread_wait", _}
  end

  test "each wait respects the server cap even with a long transport timeout" do
    project = project([Map.merge(@ids, %{"timedOut" => false, "status" => "failed"})])
    project = put_in(project.client.timeout, 90_000)
    thread = T3.thread(project, "thread-1", "run-1")
    assert {:ok, %{status: "failed"}} = T3.await(thread, timeout: 120_000)
    assert_receive {:tool, "t3_thread_wait", %{"timeoutMs" => 45_000}}
  end

  test "the overall deadline bounds the in-flight tool call" do
    project = project([:slow])
    thread = T3.thread(project, "thread-1", "run-1")

    assert {:error, %Error{kind: :timeout, code: :transport, details: nil}} =
             T3.await(thread, timeout: 100)

    assert_receive {:tool, "t3_thread_wait", %{"timeoutMs" => ms}}
    assert ms in 1..100
    refute_receive {:tool, _, _}, 20
  end

  test "refuses ambiguous run targets and misdirected responses, propagates MCP errors" do
    project =
      project([
        Map.put(@launch, "runId", nil),
        Map.put(@launch, "projectId", "wrong-project"),
        :denied,
        Map.put(@waiting, "threadId", "different"),
        Map.put(@waiting, "runId", nil),
        Map.delete(@waiting, "status"),
        Map.delete(@waiting, "timedOut")
      ])

    assert {:error, %Error{kind: :protocol}} = T3.start_thread(project, "Check")
    assert {:error, %Error{kind: :protocol}} = T3.start_thread(project, "Check")
    assert {:error, %Error{kind: :tool}} = T3.start_thread(project, "Check")
    thread = T3.thread(project, "thread-1", "run-1")
    for _ <- 1..4, do: assert({:error, %Error{kind: :protocol}} = T3.await(thread))
  end

  test "await and cancel reject a missing run ID before contacting T3" do
    project = project([Map.merge(@ids, %{"timedOut" => false, "status" => "completed"})])
    thread = T3.thread(project, "thread-1", "run-1")

    for run_id <- [nil, "", "   "] do
      invalid = %{thread | run_id: run_id}
      assert_raise ArgumentError, ~r/run ID/, fn -> T3.await(invalid) end
      assert_raise ArgumentError, ~r/run ID/, fn -> T3.cancel(invalid) end
    end

    refute_received {:tool, _, _}
  end

  test "subscriptions by ID require a nonblank ID and both callbacks" do
    connect = fn -> flunk("invalid subscriptions must not connect") end
    on_event = fn _ -> :ok end

    for id <- ["", "   ", nil] do
      assert_raise ArgumentError, ~r/thread ID/, fn ->
        T3.Thread.subscription_spec(id, connect: connect, on_event: on_event)
      end

      assert_raise ArgumentError, ~r/thread ID/, fn ->
        T3.subscribe(id, connect: connect, on_event: on_event)
      end
    end

    for opts <- [[connect: connect], [on_event: on_event], [connect: on_event, on_event: connect]] do
      assert {:error, %Error{kind: :configuration}} = T3.subscribe("thread-1", opts)

      assert_raise ArgumentError, ~r/:connect and :on_event/, fn ->
        T3.Thread.subscription_spec("thread-1", opts)
      end
    end
  end

  test "rejects invalid inputs before sending a command and requires explicit stream credentials" do
    project = project([])
    assert_raise ArgumentError, fn -> T3.start_thread(project, "   ") end
    assert_raise ArgumentError, fn -> T3.start_thread(project, "Check", titel: "Oops") end
    assert_raise ArgumentError, fn -> T3.thread(project, "id", "") end
    thread = T3.thread(project, "thread-1", "run-1")
    assert_raise ArgumentError, fn -> T3.await(thread, timeout: -1) end
    assert {:error, %Error{kind: :configuration}} = T3.subscribe(thread)
    refute_receive {:tool, _, _}, 20
  end
end
