defmodule T3.ShellViewTest do
  use ExUnit.Case, async: true
  alias T3.{Board, Shell}
  alias T3.Thread.{Status, Request, Model, Lineage}

  @fixture Path.join(__DIR__, "fixtures/shell_replay.json")
  @external_resource @fixture
  @items @fixture |> File.read!() |> JSON.decode!()
  @opts [
    compact: :board,
    retain: ~w(itemCount creationSource runtimeMode createdBy updatedAt worktreePath)
  ]
  defp patch(fields), do: %{"kind" => "thread.updated", "thread" => Map.put(fields, "id", "t")}

  test "compacted changes match full catalog reduction at every prefix" do
    [snapshot, marker, enrichment | tail] = @items

    task = %{
      "taskId" => "pull-request-watch:1",
      "kind" => "monitor",
      "awaited" => true,
      "command" => "private"
    }

    request = %{
      "id" => "q",
      "runId" => "r1",
      "kind" => "user_input",
      "userOnly" => true,
      "blocking" => false,
      "requestedAt" => "2026-12-18T01:00:00Z",
      "prompt" => "private"
    }

    fields = %{
      "pendingRuntimeRequest" => request,
      "pendingBackgroundTasks" => [task],
      "itemCount" => 4,
      "modelSelection" => %{
        "options" => [
          %{"id" => "effort", "value" => "high"},
          %{"id" => "prompt", "value" => "private"}
        ]
      },
      "latestVisibleMessage" => %{
        "id" => "m",
        "text" => "preview",
        "role" => "user",
        "extra" => "private"
      }
    }

    seq =
      [
        snapshot,
        marker,
        enrichment,
        patch(fields),
        patch(%{"pendingRequestCount" => 0}),
        patch(%{"pendingRequestCount" => 1}),
        patch(%{
          "latestRunId" => "r2",
          "modelSelection" => %{"options" => %{"reasoningEffort" => "max", "prompt" => "private"}}
        }),
        patch(%{"archivedAt" => "now"}),
        patch(%{"archivedAt" => nil}),
        {:status, :disconnected},
        {:status, :connected}
      ] ++
        tail ++
        [%{"kind" => "snapshot-required"}, marker, %{"threads" => []}]

    Enum.reduce(seq, {Shell.new(), Shell.new(), %{}, %{}}, fn item, {full, small, rows, slim} ->
      {full, changes} = Shell.apply_with_changes(full, item)
      {small, delta} = Shell.apply_with_changes(small, item, @opts)
      assert small === Shell.compact(full, :board, retain: @opts[:retain])
      refute inspect(delta) =~ "private"

      for {id, row} <- full.threads, helper <- [Status, Request, Model, Lineage] do
        assert helper.from_shell(row) === helper.from_shell(small.threads[id])
      end

      rows = Board.apply(rows, changes, host: :local)
      slim = Board.apply(slim, delta, host: :local)
      assert slim === rows
      {full, small, rows, slim}
    end)
  end

  test "compact keys and changes cannot keep the discarded source frame alive" do
    id = binary_part(:binary.copy("a", 1_000_000), 100, 128)
    message = %{"kind" => "thread.updated", "thread" => %{"id" => id}}
    converted = Shell.new() |> Shell.apply(message) |> Shell.compact(:board, [])

    {small, [{:put, :thread, put, _}]} =
      Shell.apply_with_changes(Shell.new(), message, compact: :board)

    removal = %{"kind" => "thread.removed", "threadId" => id}
    {_, [{:delete, :thread, removed}]} = Shell.apply_with_changes(small, removal, compact: :board)

    for key <- [put, removed] ++ Map.keys(small.threads) ++ Map.keys(converted.threads) do
      assert key == id
      assert :binary.referenced_byte_size(key) == byte_size(id)
    end
  end

  test "omitted fields suppress identical puts while cursor and retained extras still advance" do
    payload =
      patch(%{
        "title" => "T",
        "createdBy" => "user",
        "itemCount" => 1,
        "latestVisibleMessage" => %{"text" => "sensitive"}
      })

    opts = [compact: :metadata, retain: ["itemCount"]]
    {shell, [{:put, :thread, "t", row}]} = Shell.apply_with_changes(Shell.new(), payload, opts)
    assert row == %{"id" => "t", "title" => "T", "itemCount" => 1}
    assert {shell, []} = Shell.apply_with_changes(shell, Map.put(payload, "sequence", 10), opts)
    assert shell.sequence == 10

    assert {_, [{:put, :thread, "t", %{"itemCount" => nil}}]} =
             Shell.apply_with_changes(shell, patch(%{"itemCount" => nil}), opts)

    assert_raise ArgumentError, fn ->
      Shell.apply_with_changes(shell, payload, compact: :metadata, retain: ["prompt"])
    end
  end
end
