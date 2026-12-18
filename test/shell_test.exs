defmodule T3.ShellTest do
  use ExUnit.Case, async: true
  alias T3.{Board, Shell}
  alias T3.Thread.{Model, Request, Status}

  @fixture Path.join(__DIR__, "fixtures/shell_replay.json")
  @external_resource @fixture
  @items @fixture |> File.read!() |> JSON.decode!()

  test "board compaction preserves future sparse merges, readiness and thread facts at every prefix" do
    [snapshot, marker, enrichment, rename | tail] = @items
    patch = fn fields -> %{"kind" => "thread.updated", "thread" => Map.put(fields, "id", "t")} end
    task = %{"taskId" => "pull-request-watch:1", "kind" => "monitor", "awaited" => true}

    held =
      patch.(%{
        "pendingBackgroundTasks" => [task],
        "unused" => "large",
        "activeRunId" => "r1",
        "activityRunStatus" => "waiting",
        "settledOverride" => "active"
      })

    events = [
      snapshot,
      held,
      marker,
      {:status, :disconnected},
      {:status, :connected},
      enrichment,
      rename,
      patch.(%{"pendingRequestCount" => 0}),
      patch.(%{"latestRunId" => "r2", "pendingRequestCount" => 1}),
      patch.(%{
        "pendingRuntimeRequest" => %{"runId" => "r2", "kind" => "user_input", "blocking" => true}
      }),
      patch.(%{"activeRunId" => nil, "activityRunStatus" => nil, "status" => "completed"}),
      patch.(%{
        "lineage" => nil,
        "parentThreadId" => "p",
        "modelSelection" => nil,
        "providerInstanceId" => "legacy"
      })
      | tail
    ]

    Enum.reduce(events, {Shell.new(), Shell.new(), %{}, %{}}, fn item,
                                                                 {full, slim, board, mirror} ->
      {full, changes} = Shell.apply_with_changes(full, item)
      {slim, compact_changes} = Shell.apply_with_changes(slim, item)
      slim = Shell.compact(slim, :board)
      assert slim === Shell.compact(full, :board)
      board = Board.apply(board, changes, host: :a)
      mirror = Board.apply(mirror, compact_changes, host: :a)
      assert mirror === board

      for {id, row} <- full.threads, helper <- [Status, Request, Model, T3.Thread.Lineage] do
        assert helper.from_shell(slim.threads[id]) === helper.from_shell(row)
      end

      if item == rename do
        refute Map.has_key?(slim.threads["t"], "unused")
        assert Status.from_shell(slim.threads["t"]).completion_held
        assert slim.threads["t"]["pendingBackgroundTasks"] == [task]
      end

      {full, slim, board, mirror}
    end)
  end

  test "reconnect retains the cache, enrichment cannot skip replay, and a marker is independent" do
    [snapshot, marker, enrichment, rename | _] = @items
    live = Shell.apply(Shell.new(), {:chunk, :catalog, [snapshot, marker]})
    assert live.synchronized? and live.snapshot_received?
    refute inspect(live) =~ "In progress"

    offline = Shell.apply(live, {:status, :disconnected})
    refute offline.snapshot_received? or offline.synchronized?
    assert offline.threads == live.threads

    resumed = offline |> Shell.apply({:status, :connected}) |> Shell.apply(enrichment)
    assert resumed.sequence == 10
    assert resumed.projects["p"]["title"] == "Local"
    assert resumed.projects["p"]["repositoryIdentity"] == %{"key" => "example"}
    assert resumed.threads == live.threads
    refute resumed.snapshot_received? or resumed.synchronized?

    {caught_up, changes} = Shell.apply_with_changes(resumed, [rename, marker])
    assert [{:put, :thread, "t", row}] = changes
    assert row["title"] == "After"
    assert row["latestVisibleMessage"]["text"] == "In progress"
    assert Status.from_shell(row).run_status == :running
    assert Request.from_shell(row).blocking == false
    assert Model.from_shell(row).effort == "high"
    assert caught_up.sequence == 12
    assert caught_up.synchronized?
    refute caught_up.snapshot_received?

    assert {^caught_up, []} =
             Shell.apply_with_changes(caught_up, [
               put_in(rename, ["thread", "title"], "Duplicate"),
               %{"kind" => "thread.removed", "sequence" => 11, "threadId" => "t"}
             ])

    marker_only = Shell.apply(Shell.new(), marker)
    assert marker_only.synchronized?
    refute marker_only.snapshot_received?
  end

  test "change records reproduce the catalog for single items and arbitrary chunk boundaries" do
    expected = Shell.apply(Shell.new(), @items)

    for n <- 1..length(@items) do
      {result, _} =
        Enum.reduce(Enum.chunk_every(@items, n), {Shell.new(), %{}}, fn items, {shell, mirror} ->
          {next, changes} = Shell.apply_with_changes(shell, items)

          mirror =
            Enum.reduce(changes, mirror, fn
              :reset, _ -> %{}
              {:put, kind, id, row}, acc -> Map.put(acc, {kind, id}, row)
              {:delete, kind, id}, acc -> Map.delete(acc, {kind, id})
            end)

          threads = for {{:thread, id}, row} <- mirror, into: %{}, do: {id, row}
          projects = for {{:project, id}, row} <- mirror, into: %{}, do: {id, row}
          assert {threads, projects} == {next.threads, next.projects}
          {next, mirror}
        end)

      assert result == expected
    end
  end

  test "new snapshots replace stale rows, while a refused resume preserves them until replacement" do
    [snapshot, marker | _] = @items
    shell = Shell.apply(Shell.new(), [snapshot, marker])

    for invalid <- [
          %{"threads" => nil},
          %{"threads" => [%{"id" => " "}]},
          %{"threads" => [], "archivedThreads" => [%{}]},
          %{"projects" => []},
          %{"threads" => [], "projects" => false}
        ] do
      assert Shell.apply(shell, %{"kind" => "snapshot", "snapshot" => invalid}) == shell
    end

    refused = Shell.apply(shell, [%{"kind" => "snapshot-required"}, marker])
    assert refused.snapshot_required?
    refute refused.synchronized? or refused.snapshot_received?
    assert refused.threads == shell.threads

    {fresh, changes} =
      Shell.apply_with_changes(refused, %{"threads" => [%{"id" => "t"}], "snapshotSequence" => 2})

    assert [:reset, {:put, :thread, "t", row}] = changes
    assert fresh.threads == %{"t" => row}
    refute Map.has_key?(row, "title")
    assert fresh.sequence == 2
    assert fresh.snapshot_received?
    refute fresh.snapshot_required? or fresh.synchronized?
  end

  test "project resolution only enriches matching roots and cannot revive a removed project" do
    [snapshot, _, enrichment | _] = @items
    shell = Shell.apply(Shell.new(), [snapshot, enrichment])
    clear = put_in(enrichment, ["snapshot", "projects", Access.at(0), "repositoryIdentity"], nil)
    assert Shell.apply(shell, clear).projects["p"]["repositoryIdentity"] == nil

    update = %{
      "kind" => "project.updated",
      "sequence" => 20,
      "project" => %{"id" => "p", "repositoryIdentity" => nil, "title" => "New"}
    }

    renamed = Shell.apply(shell, update)
    assert renamed.projects["p"]["repositoryIdentity"] == %{"key" => "example"}
    assert renamed.projects["p"]["title"] == "New"

    moved =
      Shell.apply(renamed, %{
        "kind" => "project.updated",
        "project" => %{"id" => "p", "workspaceRoot" => "/other"}
      })

    refute moved.projects["p"]["repositoryIdentity"]
    assert Shell.apply(moved, enrichment) == moved

    removed =
      Shell.apply(renamed, %{"kind" => "project.removed", "sequence" => 23, "projectId" => "p"})

    assert Shell.apply(removed, enrichment) == removed
    refute Map.has_key?(removed.projects, "p")
    assert removed.threads == shell.threads
  end

  test "catalog and board agree on row state, explicit clears and archive transitions" do
    Enum.reduce(@items, {Shell.new(), %{}}, fn item, {shell, board} ->
      {shell, changes} = Shell.apply_with_changes(shell, item)
      mirrored = Board.apply(board, changes, host: :one)
      board = Board.apply(board, item, host: :one)
      assert mirrored == board
      assert map_size(shell.threads) == map_size(board)

      for {id, row} <- shell.threads do
        expected = if Status.from_shell(row).archived == true, do: "archived", else: row["status"]
        assert board[{:one, id}].state == expected

        assert board[{:one, id}].last_message_snippet ==
                 get_in(row, ["latestVisibleMessage", "text"])
      end

      {shell, board}
    end)
  end

  test "location-only moves and explicit deletion reach both views" do
    start = %{
      "threads" => [],
      "archivedThreads" => [
        %{"id" => "x", "archivedAt" => "2026-12-01T00:00:00Z", "status" => "running"}
      ]
    }

    active = %{"kind" => "thread.updated", "location" => "active", "thread" => %{"id" => "x"}}
    archive = %{active | "location" => "archive"}
    shell = Shell.apply(Shell.new(), [start, active])
    assert Status.from_shell(shell.threads["x"]).archived == false
    assert Shell.apply(shell, archive).threads["x"]["location"] == "archive"
    board = Board.apply(%{}, [start, active], host: :h)
    assert board[{:h, "x"}].state == "running"
    assert Board.apply(board, archive, host: :h)[{:h, "x"}].state == "archived"
    deleted = put_in(active, ["thread", "deletedAt"], "2026-12-02T00:00:00Z")
    assert {removed, [{:delete, :thread, "x"}]} = Shell.apply_with_changes(shell, deleted)
    refute Map.has_key?(removed.threads, "x")
    assert Board.apply(board, deleted, host: :h) == %{}
  end
end
