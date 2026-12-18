defmodule T3.Board.Buffer do
  @moduledoc """
  Pure, bounded storage for one board subscription and connection generation.

  `put/2` admits a complete chunk or leaves the previous value intact. On
  `:full`, consume the old buffer before retrying. On `:too_large`, the chunk
  cannot fit even on its own. Process it directly in order or recover explicitly.
  Never repeatedly defer an oversized chunk.

  `values/1` reads the compacted events without clearing them. Replace the
  buffer after consumption. Admission is volatile. Use the original chunks
  for stream signals and checkpoints. See `T3.Board.compact/1`.
  """
  @derive {Inspect, only: [:count, :bytes, :max_items, :max_bytes]}
  defstruct [:max_items, :max_bytes, :tail_edit, reversed: [], count: 0, bytes: 0]

  @opaque t :: %__MODULE__{}

  @doc """
  Defaults to 512 retained items and 4 MiB. Bytes are the sum of
  `:erlang.external_size/1` for retained items, an external encoding estimate.
  Heap usage, input chunks and shared backing binaries can differ.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    opts = Keyword.validate!(opts, max_items: 512, max_bytes: 4_194_304)

    for {key, value} <- opts do
      unless is_integer(value) and value > 0, do: raise(ArgumentError, "expected positive #{key}")
    end

    struct!(__MODULE__, opts)
  end

  @doc "Atomically admit one map or an ordered list of board inputs."
  @spec put(t(), map() | list()) :: {:ok, t()} | {:error, :full | :too_large}
  def put(%__MODULE__{} = buffer, item) when is_map(item), do: put(buffer, [item])

  def put(%__MODULE__{} = buffer, values) when is_list(values) do
    case admit(buffer, values) do
      :overflow when buffer.count == 0 ->
        {:error, :too_large}

      :overflow ->
        empty = new(max_items: buffer.max_items, max_bytes: buffer.max_bytes)
        if admit(empty, values) == :overflow, do: {:error, :too_large}, else: {:error, :full}

      admitted ->
        {:ok, admitted}
    end
  end

  @doc "Return retained inputs in stream order."
  @spec values(t()) :: list()
  def values(%__MODULE__{reversed: reversed}), do: Enum.reverse(reversed)

  @doc false
  def compact(item) when is_map(item), do: [item]

  def compact(values) when is_list(values) do
    {items, _} =
      Enum.reduce(values, {[], nil}, fn item, {items, previous} ->
        case step(item, previous) do
          :skip -> {items, previous}
          {:replace, edit} -> {[item | tl(items)], edit}
          {:append, edit} -> {[item | items], edit}
        end
      end)

    Enum.reverse(items)
  end

  # Only the final item can still be replaced. Check the byte limit on
  # finalized items so a large interim edit can shrink within one chunk.
  defp admit(buffer, values) do
    Enum.reduce_while(values, buffer, fn item, acc ->
      case step(item, acc.tail_edit) do
        :skip ->
          {:cont, acc}

        {:replace, edit} ->
          [old | rest] = acc.reversed
          bytes = acc.bytes - :erlang.external_size(old) + :erlang.external_size(item)
          {:cont, %{acc | reversed: [item | rest], tail_edit: edit, bytes: bytes}}

        {:append, _} when acc.count >= acc.max_items or acc.bytes > acc.max_bytes ->
          {:halt, :overflow}

        {:append, edit} ->
          {:cont,
           %{
             acc
             | reversed: [item | acc.reversed],
               tail_edit: edit,
               count: acc.count + 1,
               bytes: acc.bytes + :erlang.external_size(item)
           }}
      end
    end)
    |> case do
      %__MODULE__{bytes: bytes, max_bytes: max} when bytes > max -> :overflow
      result -> result
    end
  end

  # Equal creation time and role make both edits eligible against exactly
  # the same prior row. For the same ID the later update wins, including ties.
  defp step(item, previous) do
    case {edit(item), previous} do
      {{key, time} = current, {key, old}} when time >= old -> {:replace, current}
      {{key, _}, {key, _}} -> :skip
      {current, _} -> {:append, current}
    end
  end

  defp edit(
         %{
           "kind" => "event",
           "event" => %{
             "type" => "message.updated",
             "threadId" => thread,
             "payload" =>
               %{
                 "id" => id,
                 "role" => role,
                 "text" => text,
                 "createdAt" => created,
                 "updatedAt" => updated
               } = payload
           }
         } = item
       )
       when is_binary(thread) and thread != "" and is_binary(id) and id != "" and
              role in ["assistant", "user", "system"] and is_binary(text) and
              is_binary(created) and is_binary(updated) and not is_map_key(item, "thread") and
              not is_map_key(item, "resolvedRepositoryIdentityRoots") do
    with ^thread <- Map.get(payload, "threadId", thread),
         {:ok, _, _} <- DateTime.from_iso8601(created),
         {:ok, time, _} <- DateTime.from_iso8601(updated) do
      {{thread, id, role, created}, DateTime.to_unix(time, :microsecond)}
    else
      _ -> nil
    end
  end

  defp edit(_), do: nil
end
