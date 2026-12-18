defmodule T3.BoardChangesTest do
  use ExUnit.Case, async: true
  alias T3.{Board, Shell}

  @opts [host: :local, snippet_length: 5]
  @fixture Path.join(__DIR__, "fixtures/shell_replay.json")
  @external_resource @fixture
  @replay @fixture |> File.read!() |> JSON.decode!()

  test "edits to older messages cannot win and metadata-only changes reach the mirror" do
    initial = Board.apply(%{}, message("first", 1, 1, "hello one"), @opts)
    events = [message("second", 2, 2, "hello two"), message("first", 1, 3, "stale")]
    {rows, changes} = Board.apply_with_changes(initial, events, @opts)
    assert [{:put, {:local, "t"}, row}] = changes
    assert row.last_message_snippet == initial[{:local, "t"}].last_message_snippet
    assert row.__meta__.message.id == "second"
    assert rows === mirror(initial, changes)
    assert {^rows, []} = Board.apply_with_changes(rows, events, @opts)
  end

  test "resets remove missing rows, retain peers and suppress transient or restored keys" do
    [snapshot, _marker, enrichment, rename | _] = @replay
    peer = Board.apply(%{}, snapshot, host: :peer)
    initial = Board.apply(peer, snapshot, @opts)
    add = %{"kind" => "thread.updated", "thread" => %{"id" => "temporary"}}

    assert {^initial, []} =
             Board.apply_with_changes(initial, [rename, add, snapshot, enrichment], @opts)

    {rows, changes} = Board.apply_with_changes(initial, [rename, add, :reset], @opts)
    assert rows == peer
    assert Enum.sort(changes) == [{:delete, {:local, "old"}}, {:delete, {:local, "t"}}]
    assert {^rows, []} = Board.apply_with_changes(rows, [:reset], @opts)
  end

  test "raw shell events and ordered catalog changes yield the same mirror across chunk boundaries" do
    for size <- 1..length(@replay) do
      Enum.reduce(Enum.chunk_every(@replay, size), {Shell.new(), %{}}, fn chunk, {shell, rows} ->
        {shell, changes} = Shell.apply_with_changes(shell, chunk)
        updated = check_chunk(rows, changes)
        assert updated === check_chunk(rows, chunk)
        {shell, updated}
      end)
    end
  end

  test "randomized streams reproduce full rows and only report keys with net changes" do
    :rand.seed(:exsss, {61, 72, 83})

    inputs =
      @replay ++
        [
          %{"kind" => "thread.removed", "threadId" => "t"},
          %{"kind" => "snapshot", "projection" => %{"thread" => %{"id" => "t", "title" => "A"}}},
          message("first", 1, 4, "old"),
          message("second", 2, 2, "new"),
          %{
            "kind" => "event",
            "event" => %{
              "threadId" => "t",
              "type" => "run.created",
              "payload" => %{"id" => "r2", "ordinal" => 2, "status" => "running"}
            }
          },
          %{"kind" => "unknown", "sequence" => 123}
        ]

    peer = Board.apply(%{}, hd(@replay), host: :peer)

    for _ <- 1..50 do
      events = for _ <- 1..80, do: Enum.random(inputs)
      chunks = Enum.chunk_every(events, :rand.uniform(16))
      final = Enum.reduce(chunks, peer, &check_chunk(&2, &1))
      assert final === Board.apply(peer, events, @opts)
    end
  end

  defp check_chunk(initial, events) do
    {rows, changes} = Board.apply_with_changes(initial, events, @opts)
    assert rows === Board.apply(initial, events, @opts)
    assert rows === mirror(initial, changes)
    keys = Enum.uniq(Map.keys(initial) ++ Map.keys(rows))
    assert length(changes) == Enum.count(keys, &(initial[&1] !== rows[&1]))
    rows
  end

  defp mirror(rows, changes) do
    Enum.reduce(changes, rows, fn
      {:put, key, row}, acc -> Map.put(acc, key, row)
      {:delete, key}, acc -> Map.delete(acc, key)
    end)
  end

  defp message(id, created, updated, text) do
    %{
      "kind" => "event",
      "event" => %{
        "type" => "message.updated",
        "threadId" => "t",
        "payload" => %{
          "id" => id,
          "text" => text,
          "createdAt" => "2026-12-17T12:00:0#{created}Z",
          "updatedAt" => "2026-12-17T12:00:0#{updated}Z"
        }
      }
    }
  end
end
