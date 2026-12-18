defmodule T3.ThreadStatusTest do
  use ExUnit.Case, async: true
  alias T3.Thread.{Lineage, Model, Request, Status}

  @request %{"id" => "q", "kind" => "user_input", "blocking" => true, "userOnly" => false}
  @row %{
    "id" => "t",
    "latestRunId" => "r",
    "status" => "running",
    "pendingRuntimeRequest" => @request
  }

  test "a completed latest run, live activity and a held completion are independent" do
    row = %{
      "status" => "completed",
      "activityRunStatus" => "waiting",
      "settledOverride" => "active",
      "latestRunBackgroundWake" => true,
      "pendingBackgroundTasks" => [%{"kind" => "monitor", "taskId" => "build"}],
      "pendingRuntimeRequest" => @request,
      "archivedAt" => nil
    }

    assert %Status{
             run_status: :completed,
             activity_run_status: :waiting,
             settled: false,
             archived: false,
             completion_held: true,
             pending_background_tasks: 1,
             blocking_request: true,
             waiting_for_user: true
           } = Status.from_shell(row)

    assert Status.from_shell(%{row | "pendingBackgroundTasks" => []}).completion_held == false
  end

  test "holds distinguish awaited work, ordinary monitors, PR watches and future task kinds" do
    for {kind, id, wake, awaited, expected} <- [
          {"subagent", "s", false, false, true},
          {"background_task", "task", false, false, true},
          {"command", "server", true, false, false},
          {"command", "server", false, true, true},
          {"monitor", "build", false, false, false},
          {"monitor", "build", true, false, true},
          {"monitor", "pull-request-watch:1", true, false, false},
          {"monitor", "pull-request-watch:1", true, true, true},
          {"future-kind", "x", false, false, :unknown}
        ] do
      task = %{"kind" => kind, "taskId" => id}
      task = if awaited, do: Map.put(task, "awaited", true), else: task

      assert Status.from_shell(%{
               "pendingBackgroundTasks" => [task],
               "latestRunBackgroundWake" => wake
             }).completion_held == expected
    end

    assert Status.from_shell(%{"pendingBackgroundTasks" => [%{}, %{"kind" => "subagent"}]}).completion_held
  end

  test "missing data and future values cannot imply idle, no work, or settlement" do
    assert %Status{
             run_status: :unknown,
             activity_run_status: :unknown,
             settled: :unknown,
             archived: :unknown,
             completion_held: :unknown,
             blocking_request: :unknown,
             pending_background_tasks: :unknown,
             waiting_for_user: :unknown
           } =
             Status.from_shell(%{"status" => "future-state", "pendingBackgroundTasks" => nil})

    assert %Status{activity_run_status: nil, run_status: :rolled_back, settled: false} =
             Status.from_shell(%{
               "status" => "rolled_back",
               "activityRunStatus" => nil,
               "settledAt" => nil
             })
  end

  test "explicit settlement wins, older rows use instants instead of lexical timestamp order" do
    row = %{"settledAt" => "2026-12-12T12:01:00+02:00", "unsettledAt" => "2026-12-12T11:00:00Z"}
    assert Status.from_shell(row).settled == false
    assert Status.from_shell(Map.put(row, "settledOverride", "settled")).settled == true
    prior = %{row | "unsettledAt" => "2026-12-12T10:00:00Z"}
    assert Status.from_shell(prior).settled == true
    assert Status.from_shell(Map.put(prior, "settledOverride", "active")).settled == false
    assert Status.from_shell(%{row | "unsettledAt" => "bad"}).settled == :unknown
  end

  test "blocking, user-only and asynchronous input have different meanings" do
    assert %Status{
             blocking_request: true,
             waiting_for_user: true,
             request: %Request{user_only: false}
           } = Status.from_shell(@row)

    async = put_in(@row, ["pendingRuntimeRequest", "blocking"], false)

    assert %Status{
             blocking_request: false,
             waiting_for_user: false,
             request: %Request{pending: true}
           } = Status.from_shell(async)

    auth = put_in(@row, ["pendingRuntimeRequest", "kind"], "auth_refresh")
    assert %Status{blocking_request: true, waiting_for_user: false} = Status.from_shell(auth)

    assert %Request{blocking: :unknown, user_only: :unknown, pending: true} =
             Request.from_shell(%{"pendingRuntimeRequest" => %{"kind" => "permission"}})

    assert %Request{pending: true, blocking: :unknown} =
             Request.from_shell(%{"pendingRequestCount" => 2})
  end

  test "a user-only link can survive the run, unlike leftover run requests" do
    completed = %{@row | "status" => "completed"}
    assert Request.from_shell(completed).pending == false
    link = put_in(completed, ["pendingRuntimeRequest", "userOnly"], true)

    assert %Status{
             run_status: :completed,
             waiting_for_user: true,
             request: %Request{user_only: true}
           } = Status.from_shell(link)

    assert Request.from_shell(put_in(@row, ["pendingRuntimeRequest", "runId"], "old")).pending ==
             false

    assert Request.from_shell(Map.put(@row, "pendingRequestCount", 0)).pending == false
    assert Request.from_shell(%{@row | "pendingRuntimeRequest" => nil}).pending == false
  end

  test "a later user-authored message supersedes a link request" do
    link = %{
      "kind" => "user_input",
      "userOnly" => true,
      "blocking" => true,
      "createdAt" => "2026-12-01T02:00:00Z"
    }

    row = %{
      "status" => "completed",
      "pendingRuntimeRequest" => link,
      "latestUserAuthoredMessageAt" => "2026-12-01T03:00:00+01:00"
    }

    assert Request.from_shell(row).pending == true
    later = %{row | "latestUserAuthoredMessageAt" => "2026-12-01T02:00:01Z"}
    assert Request.from_shell(later).pending == false
  end

  test "a user-only card uses the same timestamp for display and supersession" do
    card = %{"userOnly" => true, "blocking" => false, "requestedAt" => "2026-12-01T02:00:00Z"}

    row = %{
      "status" => "completed",
      "pendingRuntimeRequest" => card,
      "latestUserAuthoredMessageAt" => "2026-12-01T03:00:01+01:00"
    }

    assert Request.from_shell(row).pending == false
    newer = put_in(row, ["pendingRuntimeRequest", "createdAt"], "2026-12-01T02:00:02Z")
    assert %Request{pending: true, created_at: "2026-12-01T02:00:02Z"} = Request.from_shell(newer)
  end

  test "a new count after a clear restores pending work without reviving an old request" do
    shell = T3.Shell.apply(T3.Shell.new(), %{"threads" => [@row]})

    for clear <- [%{"pendingRequestCount" => 0}, %{"pendingRuntimeRequest" => nil}] do
      cleared = update(shell, clear)
      assert Request.from_shell(cleared.threads["t"]).pending == false

      counted = update(cleared, %{"pendingRequestCount" => 1})

      assert %Request{pending: true, blocking: :unknown, user_only: :unknown, id: nil} =
               Request.from_shell(counted.threads["t"])

      assert Status.from_shell(counted.threads["t"]).waiting_for_user == :unknown
    end

    retained = update(shell, %{"pendingRequestCount" => 2})
    assert %Request{id: "q", blocking: true} = Request.from_shell(retained.threads["t"])
    explicit = update(shell, %{"pendingRuntimeRequest" => nil, "pendingRequestCount" => 1})
    assert Request.from_shell(explicit.threads["t"]).pending == false
  end

  test "a sparse completion retires the same run's activity but preserves a concurrent wait" do
    for {active, pending} <- [{"r", false}, {"other", true}] do
      row = Map.merge(@row, %{"activeRunId" => active, "activityRunStatus" => "waiting"})
      shell = T3.Shell.apply(T3.Shell.new(), %{"threads" => [row]})
      finished = update(shell, %{"status" => "completed"})
      assert Request.from_shell(finished.threads["t"]).pending == pending
    end
  end

  test "sparse updates never revive a stale request or carry a wake flag to the next run" do
    shell =
      T3.Shell.apply(T3.Shell.new(), %{
        "threads" => [Map.put(@row, "latestRunBackgroundWake", true)]
      })

    for patch <- [
          %{"pendingRequestCount" => 0},
          %{"pendingRuntimeRequest" => nil},
          %{"status" => "cancelled"}
        ] do
      closed = update(shell, patch)
      assert Request.from_shell(closed.threads["t"]).pending == false

      assert Request.from_shell(update(closed, %{"status" => "running"}).threads["t"]).pending ==
               false

      fresh = update(closed, %{"pendingRuntimeRequest" => @request, "status" => "waiting"})
      assert Request.from_shell(fresh.threads["t"]).pending == true
    end

    next =
      update(shell, %{
        "latestRunId" => "r2",
        "pendingBackgroundTasks" => [%{"kind" => "monitor", "taskId" => "job"}]
      })

    assert %Status{request: %Request{pending: :unknown}, completion_held: :unknown} =
             Status.from_shell(next.threads["t"])
  end

  defp update(shell, attrs) do
    T3.Shell.apply(shell, %{"kind" => "thread.updated", "thread" => Map.put(attrs, "id", "t")})
  end

  test "lineage keeps independent flags and nested explicit clears take precedence" do
    row = %{
      "parentThreadId" => "stale",
      "relationshipToParent" => "fork",
      "lineage" => %{
        "rootThreadId" => "root",
        "parentThreadId" => "parent",
        "relationshipToParent" => "subagent",
        "workflowStep" => true
      }
    }

    assert %Lineage{
             root_thread_id: "root",
             parent_thread_id: "parent",
             relationship_to_parent: :subagent,
             workflow_step: true,
             side_chat: false
           } = Lineage.from_shell(row)

    cleared = %{
      row
      | "lineage" => %{"parentThreadId" => nil, "relationshipToParent" => nil, "sideChat" => true}
    }

    assert %Lineage{parent_thread_id: nil, relationship_to_parent: nil, side_chat: true} =
             Lineage.from_shell(cleared)

    assert Lineage.from_shell(Map.delete(row, "lineage")).relationship_to_parent == :fork

    assert Lineage.from_shell(%{"relationshipToParent" => "new"}).relationship_to_parent ==
             :unknown
  end

  test "canonical model options and legacy maps normalize without retaining private provider options" do
    row = %{
      "providerInstanceId" => "default",
      "modelSelection" => %{
        "instanceId" => "selected",
        "model" => "m",
        "options" => [
          %{"id" => "effort", "value" => "regular"},
          %{"id" => "reasoningEffort", "value" => "high"},
          %{"id" => "other", "value" => "secret"}
        ]
      }
    }

    assert %Model{provider_instance_id: "selected", model: "m", effort: "high"} =
             model = Model.from_shell(row)

    refute inspect(model) =~ "secret"
    legacy = %{"provider" => "legacy", "options" => %{"effort" => "max"}}

    assert %Model{provider_instance_id: "legacy", effort: "max"} =
             Model.from_shell(%{"modelSelection" => legacy})

    assert Model.from_shell(%{row | "modelSelection" => nil}).provider_instance_id == "default"
  end
end
