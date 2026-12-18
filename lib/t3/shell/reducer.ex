defmodule T3.Shell.Reducer do
  @moduledoc false
  alias T3.RPC.Cursor
  alias T3.Shell.Event
  alias T3.Thread.Request

  def fold(shell, {:chunk, _key, values}, changes), do: fold(shell, values, changes)

  def fold(shell, {:status, _}, changes),
    do: {%{shell | snapshot_received?: false, synchronized?: false}, changes}

  def fold(shell, values, changes) do
    Enum.reduce(List.wrap(values), {shell, changes}, fn item, acc ->
      reduce(Event.decode(item), item, acc)
    end)
  end

  defp reduce({:snapshot, snapshot}, _, {old, changes}) do
    shell = %T3.Shell{snapshot_received?: true, sequence: Cursor.sequence(snapshot)}
    acc = {shell, record(changes, :reset)}

    acc =
      Enum.reduce(Map.get(snapshot, "projects", []), acc, fn project, acc ->
        put(acc, :project, retain_identity(old.projects[project["id"]], project))
      end)

    Enum.reduce(Event.threads(snapshot), acc, &put(&2, :thread, &1))
  end

  defp reduce(:snapshot_required, _, {shell, changes}) do
    {%{shell | snapshot_required?: true, snapshot_received?: false, synchronized?: false},
     changes}
  end

  defp reduce(_, _, {%{snapshot_required?: true}, _} = acc), do: acc

  defp reduce(:synchronized, _, {shell, changes}), do: {%{shell | synchronized?: true}, changes}

  # Enrichment can be ahead of replay. Never let it advance sequence or
  # overwrite unrelated fields with an out-of-order project record.
  defp reduce({:enrichment, roots, %{"projects" => projects}}, _, acc) when is_list(projects) do
    roots = MapSet.new(roots)

    Enum.reduce(projects, acc, fn
      %{"id" => id, "workspaceRoot" => root, "repositoryIdentity" => identity}, {shell, _} = acc
      when is_binary(root) ->
        case shell.projects[id] do
          %{"workspaceRoot" => ^root} = project ->
            if MapSet.member?(roots, root) or is_nil(project["repositoryIdentity"]) do
              put(acc, :project, Map.put(project, "repositoryIdentity", identity))
            else
              acc
            end

          _ ->
            acc
        end

      _, acc ->
        acc
    end)
  end

  defp reduce({:enrichment, _, _}, _, acc), do: acc
  defp reduce(event, _, acc) when event in [:ignore, :other], do: acc

  defp reduce(event, item, {shell, changes} = acc) do
    case Cursor.sequence(item) do
      nil -> delta(event, acc)
      sequence when is_integer(shell.sequence) and sequence <= shell.sequence -> acc
      sequence -> delta(event, {%{shell | sequence: sequence}, changes})
    end
  end

  defp delta({:delete, kind, id}, acc), do: delete(acc, kind, id)

  defp delta({:project, %{"id" => id} = patch}, {shell, _} = acc) do
    previous = shell.projects[id] || %{}

    previous =
      if Map.get(patch, "workspaceRoot", previous["workspaceRoot"]) == previous["workspaceRoot"],
        do: previous,
        else: Map.delete(previous, "repositoryIdentity")

    put(acc, :project, retain_identity(previous, Map.merge(previous, patch)))
  end

  defp delta({:thread, %{"id" => id} = patch}, {shell, _} = acc) do
    previous = shell.threads[id] || %{}

    previous =
      if patch["location"] == "active" and previous["location"] == "archive",
        do: Map.delete(previous, "archivedAt"),
        else: previous

    # A sparse terminal update ends activity on that run. A different
    # concurrent activity run can still be waiting for input.
    previous =
      if Event.ended_status?(patch["status"]) and
           previous["activeRunId"] == previous["latestRunId"] and
           Map.get(patch, "latestRunId", previous["latestRunId"]) == previous["latestRunId"] do
        Map.drop(previous, ~w(activeRunId activityRunStatus))
      else
        previous
      end

    # A new latest run cannot inherit the previous run's request or timestamps.
    # The activity run can be a different, concurrently active run.
    previous =
      cond do
        Map.has_key?(patch, "latestRunId") and patch["latestRunId"] != previous["latestRunId"] ->
          Map.drop(
            previous,
            ~w(pendingRuntimeRequest pendingRequestCount latestRunBackgroundWake
               latestRunRequestedAt latestRunStartedAt latestRunCompletedAt)
          )

        Map.has_key?(patch, "pendingRuntimeRequest") ->
          Map.delete(previous, "pendingRequestCount")

        # A positive count supersedes an earlier clear, but cannot identify the new request.
        is_nil(previous["pendingRuntimeRequest"]) and
            match?(n when is_integer(n) and n > 0, patch["pendingRequestCount"]) ->
          Map.delete(previous, "pendingRuntimeRequest")

        true ->
          previous
      end

    row = Map.merge(previous, patch)

    row =
      if is_map(row["pendingRuntimeRequest"]) and Request.from_shell(row).pending == false,
        do: Map.put(row, "pendingRuntimeRequest", nil),
        else: row

    put(acc, :thread, row)
  end

  # A resolution can still be in flight on a project update or fresh snapshot.
  defp retain_identity(
         %{"workspaceRoot" => root, "repositoryIdentity" => identity},
         %{"workspaceRoot" => root} = project
       )
       when not is_nil(identity) do
    if is_nil(project["repositoryIdentity"]),
      do: Map.put(project, "repositoryIdentity", identity),
      else: project
  end

  defp retain_identity(_, project), do: project

  defp collection(:thread), do: :threads
  defp collection(:project), do: :projects

  defp put(acc, kind, %{"id" => id, "deletedAt" => at}) when not is_nil(at),
    do: delete(acc, kind, id)

  defp put({shell, changes} = acc, kind, %{"id" => _} = row) do
    key = collection(kind)
    rows = Map.fetch!(shell, key)

    row =
      case {kind, changes} do
        {:thread, {_, fields}} -> T3.Shell.View.trim(row, fields)
        _ -> row
      end

    # Use the detached ID from the trimmed row for both the map and the change.
    id = row["id"]

    if rows[id] === row do
      acc
    else
      {Map.put(shell, key, Map.put(rows, id, row)), record(changes, {:put, kind, id, row})}
    end
  end

  defp delete({shell, changes} = acc, kind, id) do
    key = collection(kind)
    rows = Map.fetch!(shell, key)

    if Map.has_key?(rows, id) do
      {Map.put(shell, key, Map.delete(rows, id)), record(changes, {:delete, kind, id})}
    else
      acc
    end
  end

  defp record(nil, _), do: nil

  defp record({changes, fields}, {:delete, :thread, id}),
    do: {[{:delete, :thread, T3.Board.Prepared.detach(id)} | changes], fields}

  defp record({changes, fields}, change), do: {[change | changes], fields}
  defp record(changes, change), do: [change | changes]
end
