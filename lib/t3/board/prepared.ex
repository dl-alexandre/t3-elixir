defmodule T3.Board.Prepared do
  @moduledoc """
  Opaque, temporary board input for one host and reduction policy. Use
  `T3.Board.prepare/2` to build it. Never persist it as a resume checkpoint
  or use it as an event log. Applying a different policy raises ArgumentError.
  """
  alias T3.Board
  alias T3.Board.Policy
  alias T3.RPC.Cursor

  @derive {Inspect, only: [:version, :kind]}
  defstruct [:host, :policy, :kind, :id, :sequence, :ops, :run, :message, :archive, version: 1]
  @opaque t :: %__MODULE__{}
  @times ~w(id ordinal status requestedAt workStartedAt startedAt completedAt)
  @message ~w(id createdAt updatedAt role)

  @doc false
  def prepare(values, opts) do
    host = Keyword.fetch!(opts, :host)
    policy = Policy.new(opts)
    limit = limit!(opts)
    # One version byte, LIST_EXT, count and NIL_EXT. Discount each element's
    # standalone version byte. The empty list has its own two-byte encoding.
    Enum.reduce_while(List.wrap(values), {[], 7}, fn item, {items, bytes} ->
      case build(item, host, policy) do
        {:ok, prepared} ->
          total = bytes + :erlang.external_size(prepared) - 1

          if total <= limit,
            do: {:cont, {[detach(prepared) | items], total}},
            else: {:halt, {:error, :too_large}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:error, _} = error -> error
      {[], _} when limit < 2 -> {:error, :too_large}
      {items, _} -> {:ok, Enum.reverse(items)}
    end
  end

  @doc false
  def limit!(opts) do
    case Keyword.get(opts, :max_bytes, 4_194_304) do
      n when is_integer(n) and n > 0 -> n
      _ -> raise ArgumentError, "expected a positive :max_bytes"
    end
  end

  @doc false
  def operations!(%__MODULE__{version: 1, host: host, policy: policy, ops: ops}, host, policy),
    do: ops

  def operations!(_, _, _),
    do: raise(ArgumentError, "prepared board input has a different host, policy or version")

  defp build(%__MODULE__{version: 1, host: host, policy: policy} = item, host, policy),
    do: {:ok, item}

  defp build(%__MODULE__{}, _, _), do: {:error, :incompatible_input}

  defp build(item, host, policy) do
    with {:ok, kind, id, body} <- identify(item),
         :ok <- ordinary(item, body),
         :ok <- validate_records(kind, id, body),
         true <- is_nil(id) or (is_binary(id) and String.valid?(id) and String.trim(id) != "") do
      {ops, run, message} = Board.detail(item, policy)
      thread = if kind == :snapshot, do: body["thread"], else: body["payload"] || %{}

      archive =
        case {kind, body["type"]} do
          {:event, "thread.archived"} -> true
          {:event, "thread.unarchived"} -> false
          {:snapshot, _} when is_map_key(thread, "archivedAt") -> not is_nil(thread["archivedAt"])
          _ -> :missing
        end

      preview =
        cond do
          message != %{} and ops != [] -> Map.take(message, @message)
          kind == :snapshot and body["messages"] not in [nil, []] -> :filtered
          body["type"] == "message.updated" and ops == [] -> :filtered
          true -> :missing
        end

      {:ok,
       %__MODULE__{
         host: host,
         policy: policy,
         kind: kind,
         id: id,
         sequence: Cursor.sequence(item),
         ops: ops,
         run: Map.take(run, @times),
         message: preview,
         archive: archive
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_input}
    end
  rescue
    _ in [ArgumentError, FunctionClauseError, BadMapError, Protocol.UndefinedError, KeyError] ->
      {:error, :invalid_input}
  end

  defp identify(%{"resolvedRepositoryIdentityRoots" => _}), do: {:error, :unsupported_input}

  defp identify(%{"kind" => "snapshot", "projection" => %{"thread" => %{"id" => id}} = p})
       when not is_nil(id),
       do: {:ok, :snapshot, id, p}

  defp identify(%{"thread" => %{"id" => id}} = p)
       when not is_map_key(p, "kind") and not is_map_key(p, "threads") and not is_nil(id),
       do: {:ok, :snapshot, id, p}

  defp identify(%{"kind" => "event", "event" => %{"type" => type} = event} = item)
       when is_binary(type) and not is_map_key(item, "thread") do
    payload = if is_map(event["payload"]), do: event["payload"], else: %{}
    id = event["threadId"]
    record = if String.starts_with?(type, "thread."), do: payload["id"], else: payload["threadId"]

    cond do
      id != nil and record != nil and id != record ->
        {:error, :identity_mismatch}

      is_nil(id || record) and
          type in [
            "run.created",
            "run.updated",
            "message.updated",
            "provider-turn.updated",
            "thread.deleted"
          ] ->
        {:error, :invalid_input}

      is_nil(id || record) ->
        {:ok, :marker, nil, event}

      true ->
        {:ok, :event, id || record, event}
    end
  end

  defp identify(%{"kind" => kind} = item)
       when kind in ["synchronized", "snapshot-required", "unknown-event"] and
              not is_map_key(item, "thread"),
       do: {:ok, :marker, nil, item}

  defp identify(_), do: {:error, :unsupported_input}

  defp validate_records(:snapshot, id, body) do
    Enum.reduce_while(~w(runs messages providerTurns), :ok, fn key, :ok ->
      records = Map.get(body, key, [])

      cond do
        not is_list(records) or not Enum.all?(records, &is_map/1) ->
          {:halt, {:error, :invalid_input}}

        Enum.any?(records, &(Map.get(&1, "threadId", id) != id)) ->
          {:halt, {:error, :identity_mismatch}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp validate_records(_, _, _), do: :ok

  defp ordinary(item, body) do
    marked =
      Enum.any?(~w(messages turnItems visibleTurnItems subagents), fn key ->
        rows = body[key]
        is_list(rows) and Enum.any?(rows, &marked?/1)
      end)

    if encoded?(item) or encoded?(body) or marked or marked?(body["payload"]),
      do: {:error, :unsupported_input},
      else: :ok
  end

  defp marked?(%{} = item), do: omitted?(item) or omitted?(item["item"])
  defp marked?(_), do: false

  defp omitted?(%{} = item),
    do:
      Enum.any?(~w(textOmitted filesOmitted promptOmitted resultOmitted), &(item[&1] == true)) or
        not is_nil(item["deferredWork"])

  defp omitted?(_), do: false

  defp encoded?(body),
    do:
      is_map(body) and
        (Map.has_key?(body, "idTable") or body["turnItemsOmitLocalVisible"] == true or
           body["deferWork"] == true or body["dedupeBodies"] == true or body["compactIds"] == true)

  # Map keys, policy strings and short IDs may also point into a large frame.
  @doc false
  def detach(value) when is_binary(value) do
    if :binary.referenced_byte_size(value) > byte_size(value),
      do: :binary.copy(value),
      else: value
  end

  def detach(value) when is_map(value) do
    value |> Map.to_list() |> Map.new(fn {k, v} -> {detach(k), detach(v)} end)
  end

  def detach(value) when is_list(value), do: Enum.map(value, &detach/1)

  def detach(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> detach() |> List.to_tuple()

  def detach(value), do: value
end
