defmodule T3.Error do
  @moduledoc "A transport, HTTP, protocol, OAuth, or tool failure. Details may contain server data."
  @derive {Inspect, except: [:details]}
  defexception [:kind, :code, :details, message: "T3 request failed"]
  @type t :: %__MODULE__{kind: atom(), code: term(), details: term(), message: String.t()}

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
