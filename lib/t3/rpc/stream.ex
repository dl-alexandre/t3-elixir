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

  @doc "Return ordered `{zero_based_index, signal}` pairs. Reset readiness on reconnect."
  @spec signals(list()) :: [{non_neg_integer(), signal()}]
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
        case item do
          %{"kind" => "snapshot", "projection" => %{"thread" => %{"id" => id}}}
          when is_binary(id) ->
            if String.trim(id) != "", do: :thread_snapshot

          _ ->
            nil
        end

      _ ->
        nil
    end
  end
end
