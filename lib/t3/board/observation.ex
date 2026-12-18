defmodule T3.Board.Observation do
  @moduledoc """
  A single source's evidence for `T3.Board.reconcile/2`. Keep shell and detail
  observations separately. A shell removal records `removed?: true` and
  the affected `location` when supplied. Only a confirmed deletion sets
  `deleted?: true`. Both yield a nil row for the affected view.

  `run` uses wire keys such as `"id"`, `"requestedAt"` and `"completedAt"`.
  Use `field/2` to distinguish absent keys and explicit clears. `message`
  contains only ordering fields and role, or a presence flag. When a shell
  preview is filtered, `retained_message` can hold the ordering fields of
  the previous eligible preview. Sequences are
  evidence on the fields supplied, never an inferred cross-stream watermark.
  """
  alias T3.Board
  alias T3.Board.{Policy, Prepared, Thread}
  alias T3.RPC.Cursor

  @derive {Inspect, only: [:source, :deleted?, :removed?]}
  defstruct [
    :host,
    :thread_id,
    :source,
    :policy,
    :row,
    :sequence,
    :message_sequence,
    :retained_message,
    :location,
    run: %{},
    run_sequences: %{},
    title: :missing,
    archive: :missing,
    message: :missing,
    deleted?: false,
    removed?: false
  ]

  @type presence :: :missing | :cleared | :filtered | {:value, term()}
  @type t :: %__MODULE__{
          host: term(),
          thread_id: String.t(),
          source: :shell | :detail,
          policy: struct(),
          row: Thread.t() | nil,
          sequence: Cursor.t(),
          message_sequence: Cursor.t(),
          retained_message: map() | nil,
          run: map(),
          run_sequences: map(),
          title: presence(),
          archive: presence(),
          message: presence(),
          deleted?: boolean(),
          removed?: boolean(),
          location: String.t() | nil
        }

  @doc "Read :title, :archive, :message or a wire key of the selected run."
  @spec field(t(), :title | :archive | :message | String.t()) :: presence()
  def field(%__MODULE__{} = obs, key) when key in [:title, :archive, :message],
    do: Map.fetch!(obs, key)

  def field(%__MODULE__{} = obs, key) when is_binary(key), do: presence(obs.run, key)

  @run_fields [
    {"latestRunId", "id"},
    {"latestRunOrdinal", "ordinal"},
    {"status", "status"},
    {"latestRunRequestedAt", "requestedAt"},
    {"latestRunStartedAt", "startedAt"},
    {"latestRunCompletedAt", "completedAt"}
  ]

  @doc false
  def project({source, value}, opts) when source in [:shell, :detail] do
    host = Keyword.fetch!(opts, :host)
    policy = Policy.new(opts)
    limit = Prepared.limit!(opts)
    initial = %__MODULE__{source: source, host: host, policy: policy}

    with {:ok, current} <- observe(initial, value, opts),
         {:ok, obs} <- retain_preview(current, opts[:previous]) do
      cond do
        is_nil(obs.thread_id) -> {:error, :missing_thread}
        :erlang.external_size(obs) > limit -> {:error, :too_large}
        true -> {:ok, Prepared.detach(obs)}
      end
    end
  end

  defp retain_preview(%{source: :detail} = obs, _), do: {:ok, obs}
  defp retain_preview(obs, nil), do: {:ok, obs}

  defp retain_preview(
         %{thread_id: id, host: host, policy: policy} = obs,
         %__MODULE__{source: :shell, host: host, policy: policy} = old
       ) do
    previous =
      case old.message do
        {:value, fields} -> fields
        _ -> old.retained_message
      end

    cond do
      old.thread_id != id ->
        {:error, :identity_mismatch}

      obs.message == :filtered and is_map(previous) and obs.row != nil and old.row != nil ->
        row = %{
          obs.row
          | last_message_snippet: old.row.last_message_snippet,
            __meta__: Map.put(obs.row.__meta__, :message, old.row.__meta__.message)
        }

        {:ok,
         %{obs | row: row, retained_message: previous, message_sequence: old.message_sequence}}

      true ->
        {:ok, obs}
    end
  end

  defp retain_preview(_, _), do: {:error, :incompatible_input}

  defp observe(%{source: :shell} = obs, value, opts) do
    case value do
      %{"kind" => "thread.removed"} ->
        id = value["threadId"]
        location = value["location"]

        if valid_id?(id) and location in [nil, "active", "archive"] do
          {:ok,
           %{
             obs
             | thread_id: id,
               removed?: true,
               location: location,
               sequence: Cursor.sequence(value)
           }}
        else
          {:error, :invalid_input}
        end

      %{"kind" => "thread.updated"} ->
        case T3.Shell.Event.decode(value) do
          {:thread, row} -> shell(obs, row, Cursor.sequence(value), opts)
          _ -> {:error, :invalid_input}
        end

      row ->
        shell(obs, row, nil, opts)
    end
  end

  defp observe(%{source: :detail, host: host, policy: policy} = initial, values, opts) do
    with %__MODULE__{source: :detail, host: ^host, policy: ^policy} = obs <-
           Keyword.get(opts, :previous, initial),
         {:ok, items} <- Prepared.prepare(values, opts) do
      Enum.reduce_while(items, {:ok, obs}, fn item, {:ok, prior} ->
        cond do
          is_nil(item.id) -> {:cont, {:ok, prior}}
          prior.thread_id not in [nil, item.id] -> {:halt, {:error, :identity_mismatch}}
          prior.deleted? and item.kind != :snapshot -> {:cont, {:ok, prior}}
          true -> {:cont, {:ok, advance(prior, item, opts)}}
        end
      end)
    else
      {:error, _} = error -> error
      _ -> {:error, :incompatible_input}
    end
  end

  defp valid_id?(id), do: is_binary(id) and String.valid?(id) and String.trim(id) != ""

  @strings ~w(title location status latestRunId latestRunRequestedAt latestRunStartedAt
              latestRunCompletedAt activityRunStartedAt archivedAt deletedAt)

  defp shell(obs, %{"id" => id} = thread, seq, opts) when is_binary(id) do
    msg = thread["latestVisibleMessage"]

    if not valid_id?(id) or not Prepared.strings?(thread, @strings) or
         not Prepared.ordinal?(thread["latestRunOrdinal"]) or
         not (is_nil(msg) or Prepared.strings?(msg, ~w(id role text createdAt updatedAt))) do
      {:error, :invalid_input}
    else
      change = {:put, :thread, id, thread}
      row = Board.apply(%{}, [change], opts)[{obs.host, id}]

      run =
        for {from, to} <- @run_fields,
            Map.has_key?(thread, from),
            into: %{},
            do: {to, thread[from]}

      message =
        case presence(thread, "latestVisibleMessage") do
          {:value, msg} ->
            if Policy.include_message?(obs.policy, msg),
              do: {:value, Map.take(msg, ~w(id createdAt updatedAt role))},
              else: :filtered

          flag ->
            flag
        end

      archive =
        case T3.Shell.Event.archived(thread, :missing) do
          :missing -> :missing
          archived -> {:value, archived}
        end

      {:ok,
       %{
         obs
         | thread_id: id,
           row: row,
           location: thread["location"],
           deleted?: is_nil(row),
           sequence: seq,
           title: presence(thread, "title"),
           archive: archive,
           run: run,
           run_sequences: stamps(run, seq),
           message: message,
           message_sequence: seq
       }}
    end
  end

  defp shell(_, _, _, _), do: {:error, :invalid_input}

  defp advance(old, %{ops: [{:delete, id}]} = item, _) do
    %__MODULE__{
      host: old.host,
      thread_id: id,
      source: :detail,
      policy: old.policy,
      deleted?: true,
      sequence: item.sequence
    }
  end

  defp advance(old, item, opts) do
    key = {old.host, item.id}
    rows = if old.row, do: %{key => old.row}, else: %{}
    row = Board.apply(rows, item, opts)[key]
    obs = %{old | row: row, thread_id: item.id, sequence: item.sequence, deleted?: false}

    patch =
      case item.ops do
        [{:upsert, patch}] -> patch
        [] -> %{}
      end

    obs =
      if item.kind == :snapshot,
        do: %{
          obs
          | run: %{},
            run_sequences: %{},
            message: :missing,
            message_sequence: nil,
            archive: :missing
        },
        else: obs

    obs =
      case presence(patch, :title) do
        :missing -> obs
        title -> %{obs | title: title}
      end

    obs = if item.archive == :missing, do: obs, else: %{obs | archive: {:value, item.archive}}
    obs |> advance_run(item, patch) |> advance_message(item, patch)
  end

  # Only take an event's facts if the board accepted its ordering metadata.
  defp selected?(obs, patch, field) do
    meta = get_in(patch, [:__meta__, field])
    meta != nil and obs.row != nil and obs.row.__meta__[field] == meta
  end

  defp advance_run(obs, item, patch) do
    if item.run != %{} and selected?(obs, patch, :run) do
      times = stamps(item.run, item.sequence)

      if is_binary(item.run["id"]) and item.run["id"] != "" and item.run["id"] == obs.run["id"] do
        # A sparse update omits ordering evidence that the next run needs.
        # Keep the observation's private reducer cache aligned with its merged facts.
        run = Map.merge(obs.run, item.run)
        row = obs.row
        row = put_in(row.__meta__.run, Board.run_meta(run))
        row = if row.state == "archived", do: row, else: %{row | state: run["status"]}

        %{
          obs
          | run: run,
            row: row,
            run_sequences: Map.merge(obs.run_sequences, times)
        }
      else
        %{obs | run: item.run, run_sequences: times}
      end
    else
      obs
    end
  end

  defp advance_message(obs, item, patch) do
    cond do
      item.message == :filtered and obs.message == :missing ->
        %{obs | message: :filtered}

      is_map(item.message) and selected?(obs, patch, :message) ->
        %{obs | message: {:value, item.message}, message_sequence: item.sequence}

      true ->
        obs
    end
  end

  defp stamps(run, seq), do: Map.new(run, fn {key, _} -> {key, seq} end)

  defp presence(map, key) do
    case Map.fetch(map, key) do
      {:ok, nil} -> :cleared
      {:ok, value} -> {:value, value}
      :error -> :missing
    end
  end
end
