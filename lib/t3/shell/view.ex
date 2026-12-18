defmodule T3.Shell.View do
  @moduledoc false
  @extra ~w(itemCount creationSource runtimeMode createdBy updatedAt worktreePath)
  @effort ~w(reasoningEffort effort)

  def fields(view, opts, base) do
    opts = Keyword.validate!(opts, retain: [])
    extra = opts[:retain]

    unless view in [:board, :metadata] and is_list(extra) and Enum.all?(extra, &(&1 in @extra)),
      do: raise(ArgumentError, "invalid shell view or retained fields")

    if view == :metadata,
      do: List.delete(base, "latestVisibleMessage") ++ extra,
      else: base ++ extra
  end

  def trim(row, fields) do
    row
    |> Map.take(fields)
    |> select("pendingBackgroundTasks", fn tasks ->
      if is_list(tasks), do: Enum.map(tasks, &take(&1, ~w(taskId kind awaited))), else: nil
    end)
    |> select(
      "pendingRuntimeRequest",
      &take(&1, ~w(id kind runId createdAt requestedAt blocking userOnly))
    )
    |> select(
      "lineage",
      &take(&1, ~w(parentThreadId rootThreadId relationshipToParent sideChat workflowStep))
    )
    |> select("latestVisibleMessage", &take(&1, ~w(id createdAt updatedAt role text)))
    |> select("modelSelection", fn model ->
      model |> take(~w(instanceId provider model options)) |> select("options", &effort/1)
    end)
    |> T3.Board.Prepared.detach()
  end

  defp select(%{} = map, key, fun) when is_map_key(map, key), do: Map.update!(map, key, fun)
  defp select(map, _, _), do: map

  defp take(map, fields) when is_map(map), do: Map.take(map, fields)
  defp take(_, _), do: nil

  defp effort(options) when is_list(options) do
    for %{"id" => id, "value" => value} <- options,
        id in @effort,
        do: %{"id" => id, "value" => if(is_binary(value), do: value)}
  end

  defp effort(options) when is_map(options),
    do: options |> Map.take(@effort) |> Map.filter(fn {_, v} -> is_binary(v) end)

  defp effort(_), do: nil
end
