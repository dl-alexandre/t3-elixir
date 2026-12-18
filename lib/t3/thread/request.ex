defmodule T3.Thread.Request do
  @moduledoc """
  The single pending request summarized by a shell row.

  A nonblocking question can stay open while work continues. `user_only`
  means only a person can respond. It is independent of `blocking`.
  Older servers can omit both flags. Match explicitly on `true`, `false`
  and `:unknown`. A positive count alone cannot identify a request.
  """

  @type flag :: boolean() | :unknown
  @type t :: %__MODULE__{
          pending: flag(),
          blocking: flag(),
          user_only: flag(),
          id: String.t() | nil,
          kind: String.t() | nil,
          created_at: String.t() | nil
        }
  defstruct [:id, :kind, :created_at, pending: :unknown, blocking: :unknown, user_only: :unknown]

  @active ~w(preparing starting running waiting)
  @input ~w(user_input permission command file-read file-change mcp-elicitation)

  @doc """
  Interpret the merged shell row. Explicit clears, a zero count and ordinary
  requests left over from ended runs are treated as absent. A user-only link
  card can outlive its run. T3 summarizes link and secret cards identically.
  """
  @spec from_shell(map()) :: t()
  def from_shell(row) do
    case Map.fetch(row, "pendingRuntimeRequest") do
      {:ok, nil} ->
        none()

      {:ok, %{} = summary} ->
        if row["pendingRequestCount"] == 0 or stale?(row, summary) do
          none()
        else
          %__MODULE__{
            pending: true,
            id: summary["id"],
            kind: summary["kind"],
            created_at: created_at(summary),
            blocking: flag(summary["blocking"]),
            user_only: flag(summary["userOnly"])
          }
        end

      _ ->
        case row["pendingRequestCount"] do
          0 -> none()
          n when is_integer(n) and n > 0 -> %__MODULE__{pending: true}
          _ -> %__MODULE__{}
        end
    end
  end

  @doc "Whether a blocking request needs input or approval. Async questions do not block."
  @spec waiting_for_user(t()) :: flag()
  def waiting_for_user(%__MODULE__{blocking: false}), do: false
  def waiting_for_user(%__MODULE__{kind: "auth_refresh"}), do: false
  def waiting_for_user(%__MODULE__{blocking: true, user_only: true}), do: true
  def waiting_for_user(%__MODULE__{blocking: true, kind: kind}) when kind in @input, do: true
  def waiting_for_user(%__MODULE__{}), do: :unknown

  defp none, do: %__MODULE__{pending: false, blocking: false, user_only: false}
  defp created_at(summary), do: summary["createdAt"] || summary["requestedAt"]
  defp flag(value) when is_boolean(value), do: value
  defp flag(_), do: :unknown

  defp stale?(row, summary) do
    cond do
      summary["userOnly"] == true and ended?(row) ->
        # A link stays open until a later user-authored message supersedes it.
        superseded?(created_at(summary), row["latestUserAuthoredMessageAt"])

      is_binary(summary["runId"]) and is_binary(row["latestRunId"]) ->
        summary["runId"] not in [row["latestRunId"], row["activeRunId"]] or ended?(row)

      true ->
        ended?(row)
    end
  end

  defp superseded?(created, authored) when is_binary(created) and is_binary(authored) do
    with {:ok, card, _} <- DateTime.from_iso8601(created),
         {:ok, message, _} <- DateTime.from_iso8601(authored) do
      DateTime.compare(message, card) == :gt
    else
      _ -> false
    end
  end

  defp superseded?(_, _), do: false

  defp ended?(row),
    do:
      T3.Shell.Event.ended_status?(row["status"]) and row["activityRunStatus"] not in @active and
        not is_binary(row["activeRunId"])
end
