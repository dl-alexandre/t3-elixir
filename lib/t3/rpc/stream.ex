defmodule T3.RPC.Stream do
  @moduledoc """
  Inspect original orchestration chunks before board compaction. A synchronization
  marker ends catch-up for a subscription. It can arrive without a snapshot on
  replay and says nothing about archived or filtered inventory.
  """
  alias T3.Shell.Event

  @type signal ::
          :thread_snapshot
          | :shell_snapshot
          | :project_enrichment
          | :snapshot_required
          | :synchronized

  @doc """
  Return ordered `{zero_based_index, signal}` pairs for one map or a chunk.
  A bare catch-up projection counts as a thread snapshot. A deleted thread
  cannot establish snapshot readiness. Reset readiness on reconnect.
  """
  @spec signals(map() | list()) :: [{non_neg_integer(), signal()}]
  def signals(item) when is_map(item), do: signals([item])

  def signals(values) when is_list(values) do
    for {item, index} <- Enum.with_index(values), signal = signal(item), do: {index, signal}
  end

  defp signal(item) do
    case Event.decode(item) do
      {:snapshot, _} ->
        :shell_snapshot

      {:enrichment, _, _} ->
        :project_enrichment

      :synchronized ->
        :synchronized

      :snapshot_required ->
        :snapshot_required

      :other ->
        projection_signal(item)

      _ ->
        nil
    end
  end

  defp projection_signal(%{"kind" => "snapshot", "projection" => projection}),
    do: projection_signal(projection)

  defp projection_signal(%{"thread" => %{"id" => id} = thread} = item)
       when not is_map_key(item, "kind") and is_binary(id) do
    if is_nil(thread["deletedAt"]) and String.trim(id) != "", do: :thread_snapshot
  end

  defp projection_signal(_), do: nil
end
