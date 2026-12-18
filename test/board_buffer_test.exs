defmodule T3.BoardBufferTest do
  use ExUnit.Case, async: true
  alias T3.Board
  alias T3.Board.Buffer

  @created "2026-12-17T10:00:00Z"
  @early "2026-12-17T10:01:00Z"
  @late "2026-12-17T10:02:00Z"
  @tie "2026-12-17T12:02:00+02:00"
  @marker %{"kind" => "synchronized"}
  @opts [host: :local]
  @fixture Path.join(__DIR__, "fixtures/shell_replay.json")
  @external_resource @fixture
  @replay @fixture |> File.read!() |> JSON.decode!()

  defp event(type, payload),
    do: %{
      "kind" => "event",
      "event" => %{"type" => type, "threadId" => "t", "payload" => payload}
    }

  defp edit(at, text, overrides \\ %{}),
    do:
      event(
        "message.updated",
        Map.merge(
          %{
            "id" => "m",
            "role" => "assistant",
            "createdAt" => @created,
            "updatedAt" => at,
            "text" => text
          },
          overrides
        )
      )

  test "consecutive edits keep the latest instant across chunk boundaries and break ties by arrival" do
    newer = edit(@late, "newer")
    older = edit(@early, "older")
    tied = edit(@tie, "tie")
    assert Board.compact([newer, older]) == [newer]
    {:ok, first} = Buffer.put(Buffer.new(max_items: 1), [newer])
    {:ok, next} = Buffer.put(first, [older, tied])
    assert Buffer.values(next) == [tied]

    assert Board.apply(%{}, Buffer.values(next), @opts) ===
             Board.apply(%{}, [newer, older, tied], @opts)

    refute inspect(first) =~ "newer"
  end

  test "sparse edits, different creation times, different roles and stream barriers retain order" do
    a = edit(@early, "first")
    b = edit(@late, "second")

    for changed <- [
          %{"createdAt" => @late},
          %{"role" => "user"},
          %{"updatedAt" => nil},
          %{"id" => "other"},
          %{"threadId" => "other"}
        ] do
      item = edit(@late, "second", changed)
      assert Board.compact([a, item]) == [a, item]
    end

    for barrier <- [
          @marker,
          %{"kind" => "snapshot-required"},
          %{"threads" => []},
          %{"kind" => "future"},
          event("thread.deleted", %{})
        ] do
      assert Board.compact([a, barrier, b]) == [a, barrier, b]
    end

    seed = edit(@early, "seed", %{"id" => "z", "createdAt" => @early})
    rows = Board.apply(%{}, seed, @opts)
    edits = [edit(@early, "first", %{"createdAt" => @late}), b]

    assert Board.apply(rows, Board.compact(edits), @opts)[{:local, "t"}].last_message_snippet ==
             "second"

    assert Board.apply(rows, b, @opts) == rows
  end

  test "single-map admissions compact together and enforce the same bounds as chunks" do
    newer = edit(@late, "winner")
    older = edit(@early, "loser")
    {:ok, first} = Buffer.put(Buffer.new(max_items: 1), newer)
    {:ok, next} = Buffer.put(first, older)
    assert Buffer.values(next) == Board.compact(newer)
    assert {:error, :full} = Buffer.put(next, @marker)
    assert Board.apply(%{}, Buffer.values(next), @opts) == Board.apply(%{}, [newer, older], @opts)
  end

  test "admission is atomic, distinguishes capacity from oversized input and counts replacement bytes" do
    short = edit(@late, "ok")
    large = edit(@early, String.duplicate("x", 5000))
    limit = :erlang.external_size(short)
    buffer = Buffer.new(max_items: 2, max_bytes: limit)
    assert {:error, :too_large} = Buffer.put(buffer, [large])
    assert {:ok, full} = Buffer.put(buffer, [large, short])
    assert {:error, :full} = Buffer.put(full, [@marker])
    assert {:error, :too_large} = Buffer.put(full, [@marker, large])
    assert Buffer.values(full) == [short]
    {:ok, one} = Buffer.put(Buffer.new(max_items: 2), [short])
    assert {:error, :full} = Buffer.put(one, [@marker, @marker])
    assert {:error, :too_large} = Buffer.put(one, List.duplicate(@marker, 3))
    assert Buffer.values(one) == [short]
    assert_raise ArgumentError, fn -> Buffer.new(max_bytes: 0) end
  end

  test "signals separate enrichment and replay completion from replacement" do
    [snapshot, _, enrichment | _] = @replay
    detail = %{"kind" => "snapshot", "projection" => %{"thread" => %{"id" => "t"}}}

    assert T3.RPC.Stream.signals([enrichment, edit(@late, "x"), @marker]) ==
             [{0, :project_enrichment}, {2, :synchronized}]

    assert T3.RPC.Stream.signals([snapshot, %{"kind" => "snapshot-required"}, detail, @marker]) ==
             [
               {0, :shell_snapshot},
               {1, :snapshot_required},
               {2, :thread_snapshot},
               {3, :synchronized}
             ]

    assert T3.RPC.Stream.signals([%{"kind" => "snapshot", "snapshot" => %{"threads" => nil}}]) ==
             []

    assert T3.RPC.Stream.signals([put_in(detail, ["projection", "thread", "id"], "  ")]) == []
  end

  test "bare projections establish readiness but deleted threads and shell deltas do not" do
    projection = %{"thread" => %{"id" => "t", "deletedAt" => nil}}
    deleted = put_in(projection, ["thread", "deletedAt"], @late)
    delta = Map.put(projection, "kind", "thread.updated")
    assert T3.RPC.Stream.signals(projection) == [{0, :thread_snapshot}]

    assert T3.RPC.Stream.signals([deleted, delta, projection, @marker]) == [
             {2, :thread_snapshot},
             {3, :synchronized}
           ]

    for input <- [deleted, %{"kind" => "snapshot", "projection" => deleted}] do
      assert T3.RPC.Stream.signals(input) == []
      assert Board.apply(%{}, [projection, input], @opts) == %{}
    end
  end

  test "snippet length is validated before a partial batch or empty snapshot is reduced" do
    for invalid <- [-1, 1.5, nil] do
      assert_raise ArgumentError, ~r/snippet_length/, fn ->
        Board.apply(%{}, [], host: :local, snippet_length: invalid)
      end
    end

    rows = Board.apply(%{}, edit(@early, "preview"), host: :local, snippet_length: 0)
    assert rows[{:local, "t"}].last_message_snippet == ""
  end

  test "latest-only activity replaces an older run when both IDs are absent" do
    opts = [host: :local, run_selection: :latest]

    for ordinals <- [true, false] do
      old = %{"status" => "completed", "requestedAt" => @created, "completedAt" => @late}
      new = %{"status" => "running", "requestedAt" => @early}

      {old, new} =
        if ordinals,
          do: {Map.put(old, "ordinal", 1), Map.put(new, "ordinal", 2)},
          else: {old, new}

      events = [event("run.created", old), event("run.created", new), event("run.updated", old)]
      projection = %{"thread" => %{"id" => "t"}, "runs" => [old, new]}

      for input <- [events, projection] do
        row = Board.apply(%{}, input, opts)[{:local, "t"}]
        assert {row.state, row.last_turn_at} == {"running", @early}
      end

      finished = Map.merge(new, %{"status" => "completed", "completedAt" => @late})
      rows = Board.apply(%{}, events ++ [event("run.updated", finished)], opts)
      assert rows[{:local, "t"}].state == "completed"
      assert rows[{:local, "t"}].last_turn_at == @late
    end
  end

  test "seeded sequences preserve arbitrary prior caches, flush boundaries and future edits for all policies" do
    :rand.seed(:exsss, {63, 61, 42})

    edits =
      for time <- [@early, @late, @tie, nil],
          created <- [@created, @early],
          do: edit(time, inspect({time, created}), %{"createdAt" => created})

    pool =
      edits ++
        @replay ++
        [
          edit(@late, "old", %{"id" => "historical", "createdAt" => "2025-01-01T12:00:00Z"}),
          edit(@late, "other", %{"role" => "user"}),
          event("thread.archived", %{"id" => "t"}),
          event("thread.unarchived", %{"id" => "t"}),
          event("thread.deleted", %{}),
          event("run.created", %{
            "id" => "r",
            "requestedAt" => @created,
            "ordinal" => 2,
            "status" => "running"
          }),
          event("run.updated", %{
            "id" => "old",
            "ordinal" => 1,
            "completedAt" => @late,
            "status" => "completed"
          }),
          event("provider-turn.updated", %{"startedAt" => @late}),
          %{"kind" => "snapshot", "projection" => %{"thread" => %{"id" => "t"}}}
        ]

    random = fn -> Enum.random(pool) end

    for roles <- [:all, ["assistant"]],
        runs <- [:latest, :all],
        turns <- [true, false],
        time <- [:latest, :completed_or_requested],
        _ <- 1..10 do
      opts =
        @opts ++
          [
            message_roles: roles,
            run_selection: runs,
            provider_turns: turns,
            activity_timestamp: time
          ]

      seed = Board.apply(%{}, hd(@replay), host: :peer)
      prior = Board.apply(seed, for(_ <- 1..8, do: random.()), opts)
      sequence = for _ <- 1..36, do: random.()

      Enum.reduce(Enum.chunk_every(sequence, :rand.uniform(18)), prior, fn values, rows ->
        buffer =
          Enum.reduce(Enum.chunk_every(values, :rand.uniform(5)), Buffer.new(), fn chunk, acc ->
            {:ok, next} = Buffer.put(acc, chunk)
            next
          end)

        compressed = Buffer.values(buffer)
        assert compressed === Board.compact(values)

        assert Board.apply_with_changes(rows, values, opts) ===
                 Board.apply_with_changes(rows, compressed, opts)

        direct = Board.apply(rows, values, opts)
        assert direct === Board.apply(rows, compressed, opts)
        direct
      end)
    end
  end

  test "latest-only activity resets on a new run and compares request instants without ordinals" do
    first = %{
      "id" => "old",
      "requestedAt" => @created,
      "completedAt" => @late,
      "status" => "completed"
    }

    next = %{"id" => "new", "requestedAt" => @early, "status" => "running"}
    opts = [host: :local, run_selection: :latest, activity_timestamp: :completed_or_requested]
    projection = %{"thread" => %{"id" => "t"}, "runs" => [next, first]}

    events = [
      event("run.created", first),
      event("run.created", next),
      event("run.updated", first)
    ]

    shell = [
      %{"threads" => [%{"id" => "t", "latestRunId" => "old", "latestRunCompletedAt" => @late}]},
      %{
        "kind" => "thread.updated",
        "thread" => %{
          "id" => "t",
          "latestRunId" => "new",
          "status" => "running",
          "latestRunRequestedAt" => @early,
          "latestRunStartedAt" => @late
        }
      }
    ]

    for inputs <- [projection, events, shell] do
      row = Board.apply(%{}, inputs, opts)[{:local, "t"}]
      assert {row.last_turn_at, row.state} == {@early, "running"}
    end
  end

  test "a sparse run change cannot inherit the last run's completion through the shell" do
    old = %{
      "id" => "t",
      "status" => "completed",
      "latestRunId" => "r1",
      "latestRunRequestedAt" => @created,
      "latestRunStartedAt" => @created,
      "latestRunCompletedAt" => @early
    }

    patch = %{
      "kind" => "thread.updated",
      "thread" => %{
        "id" => "t",
        "latestRunId" => "r2",
        "status" => "running",
        "latestRunRequestedAt" => @late
      }
    }

    values = [%{"threads" => [old]}, patch]
    {shell, changes} = T3.Shell.apply_with_changes(T3.Shell.new(), values)

    for selection <- [:all, :latest], events <- [values, changes] do
      opts = [host: :local, activity_timestamp: :completed_or_requested, run_selection: selection]
      assert Board.apply(%{}, events, opts)[{:local, "t"}].last_turn_at == @late
    end

    refute Map.has_key?(shell.threads["t"], "latestRunCompletedAt")
    refute Map.has_key?(shell.threads["t"], "latestRunStartedAt")
  end

  test "excluded times in sparse shell updates do not erase thread detail" do
    run = %{"id" => "r1", "status" => "running", "requestedAt" => @created}
    projection = %{"thread" => %{"id" => "t"}, "runs" => [run]}

    activity = %{
      "kind" => "thread.updated",
      "thread" => %{"id" => "t", "activityRunStartedAt" => @late}
    }

    for policy <- [[run_selection: :latest], [activity_timestamp: :completed_or_requested]] do
      opts = @opts ++ policy
      rows = Board.apply(%{}, [projection, activity], opts)
      assert rows[{:local, "t"}].last_turn_at == @created
    end
  end

  test "projection and incremental inputs agree on role, activity and latest-run selection" do
    run = %{
      "id" => "r",
      "ordinal" => 2,
      "requestedAt" => @created,
      "startedAt" => @early,
      "status" => "running"
    }

    old = %{"id" => "o", "ordinal" => 1, "completedAt" => @late, "status" => "completed"}
    turn = %{"completedAt" => @late}
    assistant = edit(@early, "assistant")
    user = edit(@late, "user", %{"id" => "other", "role" => "user", "createdAt" => @late})

    projection = %{
      "thread" => %{"id" => "t"},
      "runs" => [run, old],
      "providerTurns" => [turn],
      "messages" => Enum.map([assistant, user], &get_in(&1, ["event", "payload"]))
    }

    events = [
      event("run.created", old),
      event("run.created", run),
      event("run.updated", old),
      event("provider-turn.updated", turn),
      assistant,
      user
    ]

    opts =
      @opts ++
        [
          message_roles: ["assistant"],
          provider_turns: false,
          run_selection: :latest,
          activity_timestamp: :completed_or_requested
        ]

    for inputs <- [projection, events] do
      {rows, [{:put, _, row}]} = Board.apply_with_changes(%{}, inputs, opts)
      assert rows == Board.apply(%{}, inputs, opts)

      assert {row.state, row.last_turn_at, row.last_message_snippet} ==
               {"running", @created, "assistant"}

      default = Board.apply(%{}, inputs, @opts)[{:local, "t"}]
      assert {default.last_turn_at, default.last_message_snippet} == {@late, "user"}
    end

    assert Board.apply(%{}, %{projection | "runs" => [run]}, host: :local, provider_turns: false)[
             {:local, "t"}
           ].last_turn_at == @early

    assert Board.apply(%{}, event("provider-turn.updated", turn),
             host: :local,
             provider_turns: false
           ) == %{}

    assert_raise ArgumentError, fn ->
      Board.apply(%{}, events, host: :local, run_selection: :typo)
    end
  end
end
