defmodule T3.Thread.Lineage do
  @moduledoc """
  Parent and root links, side chats and workflow steps from a shell row.
  A fork or subagent can also carry other lineage flags. Missing lineage
  cannot establish that a thread is a root.
  """
  @type id :: String.t() | nil | :unknown
  @type t :: %__MODULE__{
          parent_thread_id: id(),
          root_thread_id: id(),
          relationship_to_parent: :fork | :subagent | nil | :unknown,
          side_chat: boolean() | :unknown,
          workflow_step: boolean() | :unknown
        }
  defstruct parent_thread_id: :unknown,
            root_thread_id: :unknown,
            relationship_to_parent: :unknown,
            side_chat: :unknown,
            workflow_step: :unknown

  @doc "Read nested lineage, falling back to flat fields only when a key is absent."
  @spec from_shell(map()) :: t()
  def from_shell(row) do
    lineage = if is_map(row["lineage"]), do: row["lineage"], else: %{}
    # The contract's optional sideChat and workflowStep flags default to false.
    default = if Map.has_key?(lineage, "relationshipToParent"), do: false, else: :unknown
    fields = Map.merge(row, lineage)

    %__MODULE__{
      parent_thread_id: id(fields, "parentThreadId"),
      root_thread_id: id(fields, "rootThreadId"),
      relationship_to_parent: relationship(Map.get(fields, "relationshipToParent", :unknown)),
      side_chat: flag(Map.get(fields, "sideChat", default)),
      workflow_step: flag(Map.get(fields, "workflowStep", default))
    }
  end

  defp id(fields, key) do
    case Map.fetch(fields, key) do
      {:ok, value} when is_binary(value) or is_nil(value) -> value
      _ -> :unknown
    end
  end

  defp relationship("subagent"), do: :subagent
  defp relationship("fork"), do: :fork
  defp relationship(nil), do: nil
  defp relationship(_), do: :unknown
  defp flag(value) when is_boolean(value), do: value
  defp flag(_), do: :unknown
end
