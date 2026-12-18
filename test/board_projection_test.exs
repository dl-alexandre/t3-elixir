defmodule T3.BoardProjectionTest do
  use ExUnit.Case, async: true
  alias T3.Board
  alias T3.Board.{Buffer, Observation}

  @opts [host: :local]
  @a "2026-12-17T10:00:00Z"
  @b "2026-12-17T10:10:00Z"
  @c "2026-12-17T11:00:00Z"
  @tie "2026-12-17T12:00:00+02:00"
  @old %{
    "id" => "r1",
    "status" => "completed",
    "requestedAt" => @a,
    "completedAt" => @b,
    "ordinal" => 1
  }
  @run %{"id" => "r2", "status" => "running", "requestedAt" => @c, "ordinal" => 2}
  @shell %{
    "id" => "t",
    "latestRunId" => "r2",
    "latestRunRequestedAt" => @c,
    "status" => "running"
  }
  @msg %{
    "id" => "m",
    "text" => "first",
    "createdAt" => @a,
    "updatedAt" => @b,
    "role" => "assistant"
  }

  defp detail(run, messages \\ []),
    do: %{"thread" => %{"id" => "t"}, "runs" => List.wrap(run), "messages" => messages}

  defp event(type, payload),
    do: %{
      "kind" => "event",
      "event" => %{"threadId" => "t", "type" => type, "payload" => payload}
    }

  defp project(input, opts \\ @opts) do
    assert {:ok, obs} = Board.project(input, opts)
    obs
  end

  defp join(shell, detail, opts \\ @opts) do
    {:ok, result} =
      Board.reconcile(project({:shell, shell}, opts), project({:detail, detail}, opts))

    result
  end

  test "the newer request wins in either source, independently of activity or empty windows" do
    for opts <- [@opts, [host: :local, run_selection: :latest]] do
      for old <- [@old, %{@old | "completedAt" => "2026-12-18T01:00:00Z"}, nil] do
        result = join(@shell, detail(old), opts)
        assert %{state: "running", last_turn_at: @c} = result.row
        assert result.evidence.run.source == :shell
      end

      shell = %{
        @shell
        | "latestRunId" => "r1",
          "status" => "completed",
          "latestRunRequestedAt" => @a
      }

      assert %{
               row: %{state: "running", last_turn_at: @c},
               evidence: %{run: %{source: :detail, reason: :later_request}}
             } =
               join(Map.put(shell, "latestRunCompletedAt", @b), detail(@run), opts)

      assert join(shell, detail(Map.delete(@run, "id")), opts).row.state == "running"
    end
  end

  test "ambiguous evidence preserves shell, with explicit ordinal and clear decisions" do
    for date <- [nil, "bad", "2026-12-17T13:00:00+02:00"] do
      result = join(@shell, detail(%{@old | "requestedAt" => date}))
      assert result.evidence.run.reason == :incomparable
      assert result.row.state == "running"
    end

    result = join(Map.put(@shell, "latestRunOrdinal", 0), detail(@old))
    assert result.evidence.run.reason == :incomparable

    assert join(Map.put(@shell, "latestRunOrdinal", 2), detail(Map.delete(@old, "requestedAt"))).evidence.run.reason ==
             :higher_ordinal

    assert join(%{"id" => "t", "latestRunId" => nil, "status" => "idle"}, detail(@old)).row.state ==
             "idle"
  end

  test "a new run with sparse evidence cannot inherit the previous status or activity" do
    shell = %{
      "id" => "t",
      "status" => "completed",
      "latestRunId" => "r1",
      "latestRunRequestedAt" => @a,
      "latestRunCompletedAt" => @b,
      "activeRunId" => "other",
      "activityRunStartedAt" => "2026-12-17T13:00:00Z"
    }

    sparse = Map.delete(@run, "status")

    assert %{row: %{state: nil, last_turn_at: @c}, evidence: evidence} =
             join(shell, detail(sparse))

    assert evidence.activity.shell == shell["activityRunStartedAt"]
    refute Map.has_key?(evidence.run.fields, "completedAt")

    clear = %{
      "kind" => "thread.updated",
      "thread" => %{"id" => "t", "latestRunId" => nil},
      "sequence" => 7
    }

    assert join(clear, detail(@run)).evidence.run.reason == :cleared
    later = Map.put(event("run.created", @run), "sequence", 8)
    assert join(clear, later).row.state == "running"

    for bad <- ["invalid", %{"text" => 23}] do
      assert {:error, :invalid_input} =
               Board.project({:shell, Map.put(shell, "latestVisibleMessage", bad)}, @opts)
    end
  end

  test "same-run patches retain known fields and cannot borrow unrelated sequence numbers" do
    shell = %{"kind" => "thread.updated", "thread" => @shell, "sequence" => 10}
    base = %{"kind" => "snapshot", "projection" => detail(@run), "snapshotSequence" => 5}

    end_run =
      event("run.updated", %{
        "id" => "r2",
        "status" => "completed",
        "completedAt" => "2026-12-17T12:00:00Z"
      })

    old = Map.put(end_run, "sequence", 8)
    later = Map.put(end_run, "sequence", 12)

    stale = join(shell, [base, old, Map.put(event("message.updated", @msg), "sequence", 15)])
    assert %{state: "running", last_turn_at: @c} = stale.row

    result = join(shell, [base, later])
    assert result.row.state == "completed"
    assert result.evidence.run.fields["requestedAt"] == @c
    completed = Map.put(@shell, "status", "completed")
    assert join(completed, detail(@run)).row.state == "completed"
    assert join(@shell, [base, end_run]).row.state == "completed"
  end

  test "sparse status changes retain the run ordering needed by the next event" do
    for opts <- [@opts, [host: :local, run_selection: :latest]] do
      events = [
        detail(Map.put(@old, "status", "running")),
        event("run.updated", %{"id" => "r1", "status" => "completed"}),
        event("run.updated", %{"id" => "r1", "completedAt" => @b})
      ]

      prior = project({:detail, events}, opts)
      assert prior.row.state == "completed"
      later = event("run.created", @run)
      {:ok, prepared} = Board.prepare(later, opts)
      next = project({:detail, prepared}, Keyword.put(opts, :previous, prior))
      assert next == project({:detail, events ++ [later]}, opts)
      assert next.run["id"] == "r2"
      assert next.row.state == "running"
      refute Map.has_key?(next.run, "completedAt")
    end
  end

  test "a prepared batch can be applied to an observation without retaining the original projection" do
    initial = project({:detail, detail(@run, [@msg])})

    events = [
      event("run.updated", %{"id" => "r2", "status" => "completed"}),
      event("message.updated", %{@msg | "text" => "newer", "updatedAt" => @c}),
      event("message.updated", %{@msg | "text" => "late", "updatedAt" => @a})
    ]

    {:ok, items} = Board.prepare(events, @opts)
    next = project({:detail, items}, host: :local, previous: initial)
    assert next === project({:detail, [detail(@run, [@msg]) | events]})
    assert next.run["requestedAt"] == @c
    assert next.row.last_message_snippet == "newer"

    assert {:error, :identity_mismatch} =
             Board.prepare(detail(Map.put(@run, "threadId", "other")), @opts)

    for input <- [
          detail(nil, [Map.put(@msg, "textOmitted", true)]),
          Map.put(detail(@run), "visibleTurnItems", [%{"item" => %{"deferredWork" => %{}}}])
        ] do
      assert {:error, :unsupported_input} = Board.prepare(input, @opts)
    end

    unknown = %{"kind" => "event", "event" => %{"type" => "future"}, "sequence" => 123}
    assert {:ok, prepared} = Board.prepare(unknown, @opts)
    assert Board.apply(%{}, prepared, @opts) == %{}
  end

  test "clears, absent previews and filtering remain distinct and edits are independent of run selection" do
    projection = detail(@old, [@msg])
    obs = project({:shell, Map.put(@shell, "latestVisibleMessage", nil)})
    assert Observation.field(obs, :message) == :cleared
    assert Observation.field(obs, "startedAt") == :missing
    assert join(@shell, projection).row.last_message_snippet == "first"

    assert join(Map.put(@shell, "latestVisibleMessage", nil), projection).row.last_message_snippet ==
             nil

    with_preview = fn m -> Map.put(@shell, "latestVisibleMessage", m) end
    filtered = with_preview.(%{@msg | "role" => "user"})

    assert join(filtered, projection, host: :local, message_roles: ["assistant"]).evidence.message.reason ==
             :filtered

    stale = with_preview.(%{@msg | "updatedAt" => @a, "text" => "stale"})
    assert join(stale, projection).row.last_message_snippet == "first"

    for item <- [
          %{@msg | "text" => "shell", "id" => "z", "createdAt" => @tie},
          Map.delete(%{@msg | "text" => "shell", "id" => "other"}, "createdAt")
        ] do
      assert join(with_preview.(item), projection).row.last_message_snippet == "shell"
    end

    assert join(
             stale,
             detail(@old, [%{@msg | "id" => "new", "createdAt" => @c, "text" => "new"}])
           ).row.last_message_snippet == "new"
  end

  test "a filtered shell update can retain eligible evidence within a membership" do
    opts = [host: :local, message_roles: ["assistant"]]
    shell = Map.put(@shell, "latestVisibleMessage", @msg)

    filtered = %{
      shell
      | "latestVisibleMessage" => %{@msg | "id" => "u", "role" => "user", "text" => "private"}
    }

    initial = project({:shell, shell}, opts)
    empty = project({:detail, detail(@run)}, opts)

    assert %{row: %{last_message_snippet: nil}, evidence: %{message: %{reason: :filtered}}} =
             join(filtered, detail(@run), opts)

    retained =
      Enum.reduce(1..2, initial, fn _, prior ->
        project({:shell, filtered}, Keyword.put(opts, :previous, prior))
      end)

    assert retained.message == :filtered

    assert {:ok,
            %{row: %{last_message_snippet: "first"}, evidence: %{message: %{reason: :filtered}}}} =
             Board.reconcile(retained, empty)

    edited =
      project({:detail, detail(@run, [%{@msg | "updatedAt" => @c, "text" => "edited"}])}, opts)

    assert {:ok, %{row: %{last_message_snippet: "edited"}}} = Board.reconcile(retained, edited)

    clear =
      project(
        {:shell, %{shell | "latestVisibleMessage" => nil}},
        Keyword.put(opts, :previous, retained)
      )

    assert {:ok, %{row: %{last_message_snippet: nil}}} = Board.reconcile(clear, edited)

    assert {:error, :identity_mismatch} =
             Board.project(
               {:shell, %{filtered | "id" => "other"}},
               Keyword.put(opts, :previous, initial)
             )

    assert {:error, :incompatible_input} =
             Board.project({:shell, filtered}, Keyword.put(@opts, :previous, initial))
  end

  test "message ties distinguish identical evidence from conflicting previews" do
    shell = Map.put(@shell, "latestVisibleMessage", Map.delete(@msg, "createdAt"))
    assert join(shell, detail(@run, [@msg])).evidence.message.reason == :same_message

    assert join(shell, detail(@run, [%{@msg | "text" => "conflict"}])).evidence.message.reason ==
             :incomparable
  end

  test "the selected run time stays independent of both source activity clocks" do
    shell = Map.put(@shell, "activityRunStartedAt", "2026-12-17T11:20:00Z")
    run = Map.put(@run, "startedAt", "2026-12-17T11:00:05Z")
    turns = [%{"startedAt" => "2026-12-17T11:30:00Z"}]
    result = join(shell, Map.put(detail(run), "providerTurns", turns))
    assert result.row.last_turn_at == run["startedAt"]

    assert result.evidence.activity == %{
             shell: shell["activityRunStartedAt"],
             detail: hd(turns)["startedAt"]
           }
  end

  test "shell removals are scoped to a list and do not invent a deletion" do
    for location <- ["active", "archive", nil] do
      removal = %{
        "kind" => "thread.removed",
        "threadId" => "t",
        "location" => location,
        "sequence" => 23
      }

      obs = project({:shell, removal})
      assert obs.removed? and not obs.deleted?
      assert obs.sequence == 23

      assert %{
               row: nil,
               evidence: %{removed?: true, deleted?: false, source: :shell, location: ^location}
             } =
               join(removal, detail(@run))

      assert %{row: nil, evidence: %{removed?: true, deleted?: true, source: :detail}} =
               join(removal, event("thread.deleted", %{}))
    end

    assert %{row: nil, evidence: %{removed?: false, deleted?: true, source: :shell}} =
             join(Map.put(@shell, "deletedAt", @c), detail(@run))

    assert %{row: nil, evidence: %{removed?: false, deleted?: true, source: :detail}} =
             join(@shell, event("thread.deleted", %{}))
  end

  test "malformed shell fields produce errors for rows and wrapped events" do
    for {key, value} <- [
          {"latestRunRequestedAt", 5},
          {"latestRunOrdinal", "bad"},
          {"latestVisibleMessage", %{"text" => <<255, 254, 32>>}},
          {"title", %{}},
          {"status", 7},
          {"archivedAt", 5}
        ] do
      row = Map.put(@shell, key, value)
      assert {:error, :invalid_input} = Board.project({:shell, row}, @opts)

      assert {:error, :invalid_input} =
               Board.project({:shell, %{"kind" => "thread.updated", "thread" => row}}, @opts)
    end
  end

  test "identity, policy, archive and tombstone boundaries" do
    s = project({:shell, @shell})

    for {d, opts, why} <- [
          {detail(@old), [host: :peer], :identity_mismatch},
          {put_in(detail(@old), ["thread", "id"], "other"), @opts, :identity_mismatch},
          {detail(@old), [host: :local, snippet_length: 1], :policy_mismatch}
        ] do
      assert {:error, ^why} = Board.reconcile(s, project({:detail, d}, opts))
    end

    assert join(Map.put(@shell, "archivedAt", @a), detail(@run)).row.state == "archived"

    assert join(@shell, [
             detail(@run),
             event("thread.archived", %{"id" => "t"}),
             event("thread.unarchived", %{"id" => "t"})
           ]).row.state == "running"

    assert join(@shell, event("thread.deleted", %{})).row == nil
    assert join(%{"kind" => "thread.removed", "threadId" => "t"}, detail(@run)).row == nil

    assert {:error, :identity_mismatch} =
             Board.project({:detail, [detail(@run), %{"thread" => %{"id" => "x"}}]}, @opts)
  end

  test "preparation detaches a large body, preserves exact snippets, and bounds replacements and chunks" do
    text = :binary.copy("x", 4_200_000)
    id = binary_part(text, 0, 130)
    body = detail(@run, [%{@msg | "text" => text, "id" => id}])
    opts = [host: :local, snippet_length: 2_000]
    assert {:error, :too_large} = Buffer.put(Buffer.new(), body)
    assert {:ok, [item] = items} = Board.prepare(body, opts)
    assert :erlang.external_size(item) < 5_000
    refute inspect(item) =~ String.duplicate("x", 100)
    row = Board.apply(%{}, items, opts)[{:local, "t"}]
    assert :binary.referenced_byte_size(row.last_message_snippet) == 2_000
    assert :binary.referenced_byte_size(row.__meta__.message.id) == 130
    assert row === Board.apply(%{}, body, opts)[{:local, "t"}]
    assert {:error, :too_large} = Buffer.put(Buffer.new(max_bytes: 500), item)
    assert {:ok, b} = Buffer.put(Buffer.new(max_items: 1), item)
    assert {:error, :full} = Buffer.put(b, item)
    assert Buffer.values(b) == items
    size = 2 * :erlang.external_size(item)

    assert {:ok, [^item, ^item]} =
             Board.prepare([body, body], Keyword.put(opts, :max_bytes, size))

    assert {:error, :too_large} =
             Board.prepare([body, body], Keyword.put(opts, :max_bytes, size - 1))

    giant = "a" <> :binary.copy("\u0301", 10_000)

    assert {:error, :too_large} =
             Board.prepare(detail(nil, [%{@msg | "text" => giant}]),
               host: :local,
               snippet_length: 1,
               max_bytes: 4_000
             )

    for text <- ["a bc", " e\u0301  👨‍👩‍👧 a", " \n b\t\tc"] do
      input = event("message.updated", %{@msg | "text" => text})
      opts = [host: :local, snippet_length: 2]
      assert {:ok, p} = Board.prepare(input, opts)
      assert Board.apply(%{}, p, opts) === Board.apply(%{}, input, opts)
    end
  end

  test "the preparation budget matches admission into an empty buffer at every list size" do
    for count <- [1, 2, 7, 40] do
      values = List.duplicate(event("run.updated", @run), count)
      {:ok, prepared} = Board.prepare(values, @opts)
      bytes = Enum.sum(Enum.map(prepared, &:erlang.external_size/1))
      assert {:ok, ^prepared} = Board.prepare(values, host: :local, max_bytes: bytes)
      assert {:ok, _} = Buffer.put(Buffer.new(max_bytes: bytes), prepared)
      assert {:error, :too_large} = Board.prepare(values, host: :local, max_bytes: bytes - 1)
      assert {:error, :too_large} = Buffer.put(Buffer.new(max_bytes: bytes - 1), prepared)
    end
  end

  test "prepared inputs reject incompatible caches, unknown encodings and invalid identities" do
    {:ok, [item]} = Board.prepare(detail(@run), @opts)

    for input <- [
          [detail(@run) | :invalid_tail],
          detail([@run, %{@old | "ordinal" => "bad"}]),
          event("run.updated", %{"id" => "r2", "ordinal" => "bad"}),
          put_in(detail(@run), ["thread", "title"], %{"private" => "data"}),
          event("thread.updated", %{"id" => "t", "title" => 42})
        ] do
      assert {:error, :invalid_input} = Board.prepare(input, @opts)
      assert {:error, :invalid_input} = Board.project({:detail, input}, @opts)
    end

    for opts <- [[host: :peer], [host: :local, message_roles: []]] do
      assert_raise ArgumentError, fn -> Board.apply(%{}, item, opts) end
      assert {:error, :incompatible_input} = Board.project({:detail, item}, opts)
    end

    assert_raise ArgumentError, fn -> Board.apply(%{}, %{item | version: 2}, @opts) end

    for input <- [
          %{"threads" => []},
          Map.put(detail(@run), "idTable", []),
          %{"kind" => "thread.updated", "thread" => @shell}
        ] do
      assert {:error, :unsupported_input} = Board.prepare(input, @opts)
    end

    assert {:error, :identity_mismatch} =
             Board.prepare(event("thread.updated", %{"id" => "peer"}), @opts)
  end

  test "all policy combinations agree with prior rows, arbitrary boundaries, replacements and future events" do
    :rand.seed(:exsss, {64, 63, 62})

    pool = [
      detail([@run, @old], [@msg]),
      %{"kind" => "snapshot", "projection" => detail(nil)},
      event("message.updated", %{@msg | "text" => "edit", "updatedAt" => @tie}),
      event("message.updated", %{@msg | "role" => "user", "createdAt" => @c}),
      event("message.updated", Map.drop(@msg, ["id", "updatedAt"])),
      event("message.updated", %{@msg | "updatedAt" => @c, "text" => "newer"}),
      event("run.updated", @old),
      event("run.created", @run),
      event("provider-turn.updated", %{"startedAt" => @c}),
      event("thread.archived", %{"id" => "t"}),
      event("thread.unarchived", %{"id" => "t"}),
      event("thread.updated", %{"id" => "t", "title" => nil}),
      event("thread.deleted", %{}),
      %{"kind" => "synchronized"}
    ]

    for roles <- [:all, ["assistant"]],
        turns <- [true, false],
        runs <- [:latest, :all],
        time <- [:latest, :completed_or_requested],
        length <- [0, 2, 160] do
      opts = [
        host: :local,
        message_roles: roles,
        provider_turns: turns,
        run_selection: runs,
        activity_timestamp: time,
        snippet_length: length
      ]

      seed = Board.apply(%{}, detail(@old), host: :peer)
      start = Board.apply(seed, detail(@run, [@msg]), opts)
      chunks = Enum.chunk_every(for(_ <- 1..35, do: Enum.random(pool)), :rand.uniform(7))

      Enum.reduce(chunks, start, fn chunk, rows ->
        assert {:ok, items} = Board.prepare(chunk, opts)
        assert {:ok, buf} = Buffer.put(Buffer.new(), items)
        actual = Buffer.values(buf)

        assert Board.apply_with_changes(rows, chunk, opts) ===
                 Board.apply_with_changes(rows, actual, opts)

        assert Board.project({:detail, chunk}, opts) === Board.project({:detail, actual}, opts)
        Board.apply(rows, actual, opts)
      end)
    end
  end
end
