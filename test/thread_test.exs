defmodule T3.ThreadTest do
  use ExUnit.Case, async: true
  alias T3.Error

  @ids %{"threadId" => "thread-1", "runId" => "run-1"}
  @launch Map.merge(@ids, %{"projectId" => "project-1", "status" => "queued", "link" => "link"})
  @waiting Map.merge(@ids, %{"timedOut" => true, "status" => "running"})

  defp project(replies) do
    owner = self()
    responses = start_supervised!({Agent, fn -> replies end})

    tool = fn name, args ->
      send(owner, {:tool, name, args})
      response = Agent.get_and_update(responses, fn [head | tail] -> {head, tail} end)

      case response do
        :denied ->
          %{isError: true, content: [%{type: "text", text: "denied"}]}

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

  test "an already idle thread can be cancelled without falling back to another run" do
    project = project([%{"threadId" => "thread-1", "runId" => nil, "status" => "no_active_run"}])
    thread = T3.thread(project, "thread-1", "run-1")
    assert {:ok, %{status: "no_active_run"}} = T3.cancel(thread)
    assert_receive {:tool, "t3_thread_interrupt", @ids}
    refute_receive {:tool, _, _}, 20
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
    assert {:error, %Error{kind: :timeout}} = T3.await(thread, timeout: 100)
    assert_receive {:tool, "t3_thread_wait", %{"timeoutMs" => ms}}
    assert ms in 1..100
    refute_receive {:tool, _, _}, 20
  end

  test "refuses ambiguous run targets and misdirected responses, propagates MCP errors" do
    project =
      project([
        Map.put(@launch, "runId", nil),
        :denied,
        Map.put(@waiting, "runId", "newer"),
        %{"timedOut" => false}
      ])

    assert {:error, %Error{kind: :protocol}} = T3.start_thread(project, "Check")
    assert {:error, %Error{kind: :tool}} = T3.start_thread(project, "Check")
    thread = T3.thread(project, "thread-1", "run-1")
    assert {:error, %Error{kind: :protocol}} = T3.await(thread)
    assert {:error, %Error{kind: :protocol}} = T3.await(thread)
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
