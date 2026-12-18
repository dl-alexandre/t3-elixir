defmodule T3.Live.NativeThreadTest do
  use ExUnit.Case, async: false
  alias T3.{Board, CLI, Error, LocalAuth, RPC, Shell}
  alias T3.RPC.{Stream, Thread}

  @moduletag :live
  @moduletag skip:
               System.get_env("T3_LIVE_DISPOSABLE_THREADS") != "1" or
                 Enum.any?(
                   ~w(T3_LIVE_HTTP_URL T3_LIVE_BASE_DIR T3_LIVE_PROJECT_ROOT),
                   &(System.get_env(&1) in [nil, ""])
                 )

  test "scoped commands, duplicate receipts and synchronized thread snapshots on a disposable project" do
    base = System.fetch_env!("T3_LIVE_BASE_DIR")
    root = System.fetch_env!("T3_LIVE_PROJECT_ROOT")
    assert Path.type(base) == :absolute and File.dir?(base)
    assert Path.type(root) == :absolute and File.dir?(root)
    cli = CLI.new(executable: System.get_env("T3_LIVE_CLI", "t3"), env: [{"T3CODE_HOME", base}])
    opts = [cli: cli, base_dir: base, base_url: System.fetch_env!("T3_LIVE_HTTP_URL"), ttl: "2m"]
    write_opts = Keyword.put(opts, :scopes, ["orchestration:read", "orchestration:operate"])
    thread = "sdk-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    assert :ok =
             LocalAuth.with_rpc(write_opts, fn rpc ->
               shell =
                 Shell.apply(Shell.new(), initial_items(rpc, "orchestration.subscribeShell", %{}))

               assert [%{"workspaceRoot" => ^root, "id" => project}] = Map.values(shell.projects)
               exercise_commands(rpc, project, thread)
             end)

    if token = System.get_env("T3_LIVE_ENVIRONMENT_TOKEN") do
      http = T3.HTTP.new(base_url: opts[:base_url], token: token)

      for view <- [:activity, :work, :conversation] do
        assert {:ok, window} = T3.Thread.History.open(http, thread, view: view)
        assert window.projection["thread"]["id"] == thread
        assert window.coverage == :view_exhausted
        assert :done = T3.Thread.History.next(http, window)
      end
    end

    assert :ok =
             LocalAuth.with_rpc(opts, fn rpc ->
               items =
                 initial_items(rpc, "orchestration.subscribeThread", %{"threadId" => thread})

               assert {0, :thread_snapshot} in Stream.signals(items)
               assert {:ok, prepared} = Board.prepare(items, host: :disposable)
               assert {:ok, buffer} = Board.Buffer.put(Board.Buffer.new(), prepared)
               rows = Board.apply(%{}, Board.Buffer.values(buffer), host: :disposable)
               assert rows == Board.apply(%{}, items, host: :disposable)
               assert Map.has_key?(rows, {:disposable, thread})

               assert {:error,
                       %Error{
                         kind: :rpc,
                         details: [%{"error" => %{"_tag" => "EnvironmentAuthorizationError"}}]
                       }} =
                        Thread.settle(rpc, thread, command_id: thread <> "-denied")

               :ok
             end)
  end

  defp initial_items(rpc, method, payload) do
    {:ok, id} = RPC.subscribe(rpc, method, Map.put(payload, "requestCompletionMarker", true))

    try do
      chunks =
        Enum.reduce_while(1..10, [], fn _, chunks ->
          assert_receive {:t3_rpc, ^id, {:chunk, values}}, 5_000
          done = Enum.any?(Stream.signals(values), fn {_, signal} -> signal == :synchronized end)
          chunks = [values | chunks]
          assert :ok = RPC.ack(rpc, id)
          if done, do: {:halt, chunks}, else: {:cont, chunks}
        end)

      items = chunks |> Enum.reverse() |> Enum.concat()
      assert Enum.any?(Stream.signals(items), fn {_, signal} -> signal == :synchronized end)
      items
    after
      RPC.unsubscribe(rpc, id)
    end
  end

  defp exercise_commands(rpc, project, thread) do
    launch = [
      command_id: thread <> "-launch",
      thread_id: thread,
      project_id: project,
      title: "Disposable SDK check",
      model_selection: %{"instanceId" => "codex", "model" => "gpt-5"},
      runtime_mode: "approval-required",
      interaction_mode: "default",
      workspace_strategy: %{"type" => "root"}
    ]

    assert {:ok, %{"resumed" => false, "threadId" => ^thread}} = Thread.launch(rpc, launch)
    assert {:ok, %{"resumed" => true, "threadId" => ^thread}} = Thread.launch(rpc, launch)

    settle = [command_id: thread <> "-settle"]
    assert {:ok, %{"sequence" => first}} = Thread.settle(rpc, thread, settle)
    assert {:ok, %{"sequence" => ^first}} = Thread.settle(rpc, thread, settle)

    dispatch = [
      command_id: thread <> "-dispatch",
      message_id: thread <> "-message",
      mode: :defer_start,
      created_by: "user",
      creation_source: "server"
    ]

    assert {:ok, %{"sequence" => second}} =
             Thread.dispatch(rpc, thread, "Disposable fixture", dispatch)

    assert {:ok, %{"sequence" => ^second}} =
             Thread.dispatch(rpc, thread, "Disposable fixture", dispatch)

    assert {:error,
            %Error{
              kind: :rpc,
              details: [%{"error" => %{"_tag" => "OrchestrationV2DispatchCommandError"}}]
            }} =
             Thread.settle(rpc, thread,
               command_id: thread <> "-stale",
               expected_latest_run_id: "invalid"
             )

    :ok
  end
end
