defmodule T3.Thread.Model do
  @moduledoc """
  Selected provider instance, model and reasoning effort from the shell.
  Values remain strings. Arbitrary provider options stay on the source row.
  """
  @type t :: %__MODULE__{
          provider_instance_id: String.t() | nil,
          model: String.t() | nil,
          effort: String.t() | nil
        }
  defstruct [:provider_instance_id, :model, :effort]

  @doc "Accept option lists and legacy option maps. Prefer reasoningEffort over effort."
  @spec from_shell(map()) :: t()
  def from_shell(row) do
    selection = if is_map(row["modelSelection"]), do: row["modelSelection"], else: %{}
    options = options(selection["options"])

    %__MODULE__{
      provider_instance_id:
        string(selection["instanceId"]) || string(selection["provider"]) ||
          string(row["providerInstanceId"]),
      model: string(selection["model"]),
      effort: string(options["reasoningEffort"]) || string(options["effort"])
    }
  end

  defp options(list) when is_list(list) do
    for %{"id" => id, "value" => value} <- list, into: %{}, do: {id, value}
  end

  defp options(options) when is_map(options), do: options
  defp options(_), do: %{}
  defp string(value) when is_binary(value), do: value
  defp string(_), do: nil
end
