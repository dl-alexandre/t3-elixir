defmodule T3.Error do
  @moduledoc "A transport, HTTP, protocol, OAuth, or tool failure. Details may contain server data."
  @derive {Inspect, except: [:details]}
  defexception [:kind, :code, :details, message: "T3 request failed"]
  @type t :: %__MODULE__{kind: atom(), code: term(), details: term(), message: String.t()}

  @type outcome :: :not_sent | :rejected | :outcome_unknown | :unknown
  @type context :: :unknown | :command
  @type summary :: %{kind: atom(), tags: [atom()], outcome: outcome()}
  @kinds ~w(configuration timeout transport closed overloaded protocol rpc http cli stream
            local_auth oauth tool not_found authentication authorization)a
  @codes ~w(not_sent outcome_unknown invalid_command invalid_json setup_failed
            issue_failed ticket_failed revoke_failed thread_not_found invalid_history
            invalid_cursor unavailable origin_mismatch page_limit)a

  @doc """
  Fixed diagnostic labels derived from structured errors. No scanning of
  messages or arbitrary nested causes. Use the projection helper to check
  missing-thread identity against the requested ID.
  """
  @spec tags(t()) :: [atom()]
  def tags(%__MODULE__{} = error) do
    code = if error.code in @codes and error.code != :thread_not_found, do: error.code

    tag =
      cond do
        thread_not_found?(error) -> :thread_not_found
        error.kind == :http and error.code in [401, 403] -> :authorization
        true -> declared(error)
      end

    [kind(error), code, tag] |> Enum.reject(&is_nil/1) |> Enum.uniq()
  end

  @doc """
  Classify evidence about a native write. Pass `:command` as the second
  argument only for known command calls (authorization failures also occur
  on reads). A setup failure precedes the scoped callback. A rejection may
  follow partial changes. No outcome establishes retry safety.
  """
  @spec outcome(t()) :: outcome()
  @spec outcome(t(), context()) :: outcome()
  def outcome(error, context \\ :unknown)

  def outcome(%__MODULE__{}, context) when context not in [:unknown, :command],
    do: raise(ArgumentError, "expected :unknown or :command as the error context")

  def outcome(%__MODULE__{code: :outcome_unknown}, _), do: :outcome_unknown

  def outcome(%__MODULE__{code: code}, _)
      when code in [:not_sent, :setup_failed, :invalid_command], do: :not_sent

  def outcome(%__MODULE__{} = error, context) do
    case declared(error) do
      :command_failure -> :rejected
      :authorization when context == :command -> :rejected
      _ -> :unknown
    end
  end

  @doc """
  Bounded operational metadata without raw messages, codes, identities or
  payloads. Pass the same optional command context as for `outcome/2`.
  """
  @spec safe_summary(t()) :: summary()
  @spec safe_summary(t(), context()) :: summary()
  def safe_summary(%__MODULE__{} = error, context \\ :unknown),
    do: %{kind: kind(error), tags: tags(error), outcome: outcome(error, context)}

  defp kind(%{kind: kind}) when kind in @kinds, do: kind
  defp kind(_), do: :unknown

  defp declared(%{kind: :rpc, details: [%{"_tag" => "Fail", "error" => %{"_tag" => tag}}]}) do
    case tag do
      "EnvironmentAuthorizationError" -> :authorization
      "OrchestrationV2DispatchCommandError" -> :command_failure
      "OrchestrationV2ThreadLaunchError" -> :command_failure
      _ -> nil
    end
  end

  defp declared(_), do: nil

  @doc """
  Recognize a missing thread projection from `T3.Thread.projection/3` or a
  raw `T3.RPC.call/4` failure. Generic 404s, messages and unrelated missing
  resources do not identify a missing thread. Prefer the projection helper
  when the response must also match a specific thread ID.
  """
  @spec thread_not_found?(term()) :: boolean()
  def thread_not_found?(%__MODULE__{kind: :not_found, code: :thread_not_found}), do: true
  def thread_not_found?(error), do: missing_thread_id(error) != nil

  # Match the single Effect failure and its typed cause. An unrelated or
  # compound failure must never become a reason to remove a cached thread.
  @doc false
  @spec missing_thread_id(term()) :: String.t() | nil
  def missing_thread_id(%__MODULE__{kind: :rpc, details: [%{"_tag" => "Fail", "error" => error}]}) do
    case error do
      %{
        "_tag" => "OrchestrationV2GetThreadProjectionError",
        "threadId" => id,
        "cause" =>
          %{
            "name" => "OrchestratorProjectionError",
            "cause" => %{"name" => "ProjectionStoreThreadNotFoundError"} = store
          } = projection
      }
      when is_binary(id) ->
        if String.trim(id) != "" and Map.get(projection, "threadId", id) == id and
             Map.get(store, "threadId", id) == id,
           do: id

      _ ->
        nil
    end
  end

  def missing_thread_id(_), do: nil
end
