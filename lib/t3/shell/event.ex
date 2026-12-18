defmodule T3.Shell.Event do
  @moduledoc false

  # Decode once for both the catalog and the lightweight Board projection.
  # A malformed snapshot must never turn a populated view into an empty one.
  def decode(%{"resolvedRepositoryIdentityRoots" => roots, "snapshot" => snapshot})
      when is_list(roots) and is_map(snapshot),
      do: {:enrichment, roots, snapshot}

  def decode(%{"resolvedRepositoryIdentityRoots" => _}), do: :ignore
  def decode(%{"kind" => "snapshot", "snapshot" => snapshot}), do: snapshot(snapshot)
  def decode(%{"threads" => _} = data) when not is_map_key(data, "kind"), do: snapshot(data)
  def decode(%{"kind" => "synchronized"}), do: :synchronized
  def decode(%{"kind" => "snapshot-required"}), do: :snapshot_required

  def decode(%{"kind" => "thread.updated", "thread" => %{"id" => id} = row} = item)
      when is_binary(id) and id != "" do
    {:thread, locate(row, item["location"])}
  end

  def decode(%{"kind" => "thread.updated"}), do: :ignore

  def decode(%{"kind" => "thread.removed", "threadId" => id}) when is_binary(id) and id != "",
    do: {:delete, :thread, id}

  def decode(%{"kind" => "project.updated", "project" => %{"id" => id} = row})
      when is_binary(id) and id != "",
      do: {:project, row}

  def decode(%{"kind" => "project.removed", "projectId" => id}) when is_binary(id) and id != "",
    do: {:delete, :project, id}

  def decode(_), do: :other

  defp snapshot(%{"threads" => threads} = snapshot) do
    collections = [
      threads,
      Map.get(snapshot, "archivedThreads", []),
      Map.get(snapshot, "projects", [])
    ]

    if Enum.all?(collections, &valid_rows?/1), do: {:snapshot, snapshot}, else: :ignore
  end

  defp snapshot(_), do: :ignore

  defp valid_rows?(rows) do
    is_list(rows) and
      Enum.all?(rows, fn
        %{"id" => id} when is_binary(id) -> String.trim(id) != ""
        _ -> false
      end)
  end

  def threads(snapshot) do
    Enum.map(snapshot["threads"], &locate(&1, "active")) ++
      Enum.map(Map.get(snapshot, "archivedThreads", []), &locate(&1, "archive"))
  end

  # Legacy updates may carry only the location or only the timestamp.
  defp locate(row, "archive"), do: Map.put(row, "location", "archive")

  defp locate(%{"archivedAt" => at} = row, _) when not is_nil(at),
    do: Map.put(row, "location", "archive")

  defp locate(row, "active"), do: Map.put(row, "location", "active")
  defp locate(%{"archivedAt" => nil} = row, _), do: Map.put(row, "location", "active")
  defp locate(row, _), do: row

  def ended_status?(status),
    do: status in ~w(idle completed interrupted failed cancelled rolled_back)

  def archived(%{"location" => "archive"}, _default), do: true
  def archived(%{"archivedAt" => at}, _default), do: not is_nil(at)
  def archived(%{"location" => "active"}, _default), do: false
  def archived(_, default), do: default
end
