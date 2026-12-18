# Run with mix run bench/board_changes.exs. All inputs are synthetic.
defmodule BoardChangesBench do
  alias T3.Board

  def run do
    IO.puts(
      "Median microseconds per call | apply only | apply + full diff | apply_with_changes | changes"
    )

    for count <- [100, 10_000] do
      threads =
        for n <- 1..count, do: %{"id" => to_string(n), "title" => "Old", "status" => "running"}

      rows = Board.apply(%{}, %{"threads" => threads}, host: :local)

      edits =
        for n <- 1..100 do
          %{
            "kind" => "thread.updated",
            "thread" => %{"id" => to_string(rem(n, 5) + 1), "title" => "Edit #{n}"}
          }
        end

      compare("#{count} rows, one edit", rows, hd(edits))
      compare("#{count} rows, 100 edits to five rows", rows, edits)
      compare("#{count} rows, replacement snapshot", rows, %{"threads" => tl(threads)})
    end
  end

  defp compare(label, rows, events) do
    fold = fn -> Board.apply(rows, events, host: :local) end

    diff = fn ->
      updated = fold.()
      puts = for {key, row} <- updated, row !== rows[key], do: {:put, key, row}
      deletes = for {key, _} <- rows, not Map.has_key?(updated, key), do: {:delete, key}
      {updated, puts ++ deletes}
    end

    track = fn -> Board.apply_with_changes(rows, events, host: :local) end
    {expected, changes} = diff.()
    {^expected, actual} = track.()
    true = Enum.sort(changes) === Enum.sort(actual)
    times = Enum.map([fold, diff, track], &median_us/1)
    IO.puts(Enum.join([label | times] ++ [length(actual)], " | "))
  end

  defp median_us(fun) do
    {warmup, _} = :timer.tc(fun)
    n = max(1, min(5_000, div(15_000, max(1, warmup))))

    samples =
      for _ <- 1..9 do
        :erlang.garbage_collect()
        {us, _} = :timer.tc(fn -> Enum.each(1..n, fn _ -> fun.() end) end)
        us / n
      end

    samples |> Enum.sort() |> Enum.at(4) |> Float.round(2)
  end
end

BoardChangesBench.run()
