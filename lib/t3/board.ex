defmodule T3.Board do
  @moduledoc """
  Pure board projection for ordinary orchestration shell/thread streams.

  Fold chunk arrays and catch-up results with `apply/3`. The returned map is
  keyed by `{host, thread_id}`, so IDs from different environments cannot collide.
  A full shell snapshot replaces only that host's rows. Project-enrichment-only
  snapshots do not clear rows. Sparse thread events preserve fields they do not
  carry. Unknown event types are ignored.

      rows = T3.Board.apply(%{}, chunk_values, host: "local")
      rows = T3.Board.apply(rows, next_chunk_values, host: "local")

  `normalize/2` exposes individual upserts/removals for callers keeping their own
  cache. Its upserts can be partial (nil fields mean unavailable); use `apply/3`
  when retaining prior fields and authoritative snapshot replacement matters.

  Inputs must use ordinary, uncompressed projection bodies. Do not opt into
  `acceptCompactIds`, `acceptDedupedBodies`, `acceptCompactTurnItems`, or deferred
  work without restoring T3's projection format first. Timestamps and statuses
  are wire strings. Snippets collapse whitespace and default to 160 graphemes.
  """
  alias T3.Board.{Observation, Policy, Prepared, Thread}
  alias T3.Shell.Event
  @type key :: {term(), String.t()}
  @type rows :: %{optional(key()) => Thread.t()}
  @type input :: map() | [map()] | [T3.Shell.change()]
  @type change :: {:put, key(), Thread.t()} | {:delete, key()}
  @type option ::
          {:host, term()}
          | {:snippet_length, non_neg_integer()}
          | {:message_roles, :all | [String.t()]}
          | {:provider_turns, boolean()}
          | {:run_selection, :all | :latest}
          | {:activity_timestamp, :latest | :completed_or_requested}

  @doc """
  Reduce ordinary thread projections and events to detached, policy-specific
  operations before sending them to another process or `T3.Board.Buffer`.
  The sum of the items' external term sizes must fit `:max_bytes`
  (default 4 MiB), the same byte accounting as `T3.Board.Buffer`.
  Use the original stream for signals, cursors and history. Use a fixed
  `:host` and board options for both preparation and reduction.
  """
  @spec prepare(map() | [map()], [option() | {:max_bytes, pos_integer()}]) ::
          {:ok, [Prepared.t()]} | {:error, atom()}
  defdelegate prepare(values, opts), to: Prepared

  @doc """
  Observe a merged shell row or a single thread's detail inputs. Pass the
  last detail observation in `:previous` when applying incremental events.
  For a merged shell update, pass the prior shell observation to retain the
  last eligible preview across role-filtered updates. Omit it on resets.
  See `T3.Board.Observation` for field presence and ordering evidence.
  """
  @spec project({:shell, map()} | {:detail, map() | [map()]}, [
          option() | {:previous, Observation.t()} | {:max_bytes, pos_integer()}
        ]) ::
          {:ok, Observation.t()} | {:error, atom()}
  defdelegate project(source, opts), to: Observation

  @doc """
  Combine observations without changing either source cache. Unprovable
  ordering retains the shell fact. Both shell removal and confirmed deletion
  return a nil row. Check `evidence.removed?` and `evidence.deleted?` separately.
  The row's activity time belongs to the selected run. See `evidence.activity`
  for each source's policy-wide time.
  """
  @spec reconcile(Observation.t(), Observation.t()) ::
          {:ok, %{row: Thread.t() | nil, evidence: map()}} | {:error, atom()}
  defdelegate reconcile(shell, detail), to: T3.Board.Reconcile

  @doc """
  Compact adjacent complete message edits for final board reduction.
  Accepts one map or a list of inputs and always returns a list.
  IDs, roles and creation times must match. Equal update times favor the
  later arrival. Sparse edits and non-message items preserve order.
  Use the original stream for ACKs, cursors, signals and event history.
  """
  @spec compact(map() | list()) :: list()
  defdelegate compact(values), to: T3.Board.Buffer

  @doc """
  Fold a chunk, shell snapshot, thread projection or ordered list of
  changes from `T3.Shell.apply_with_changes/2` into a board cache.
  Apply either the raw shell items or their changes once per host.

  Keep options fixed for a cache. Rebuild from a snapshot to change them.

  * `:message_roles` defaults to `:all`. Pass a list such as `["assistant"]`
    to ignore other messages. A shell snapshot offers only its latest preview.
  * `:provider_turns` defaults to true. Set false to ignore provider activity.
  * `:run_selection` defaults to `:all` for activity. `:latest` uses only the
    selected run, excluding provider turns whose run is unspecified.
  * `:activity_timestamp` defaults to `:latest` across activity timestamps.
    `:completed_or_requested` uses completion with request time as fallback.
  """
  @spec apply(rows(), input(), [option()]) :: rows()
  def apply(rows, values, opts \\ []) when is_map(rows) do
    {rows, _} = fold(rows, values, opts, nil)
    rows
  end

  @doc """
  Fold the same inputs as `apply/3`, returning `{rows, changes}` for a mirror.

  Each changed `{host, thread_id}` appears once, in unspecified order.
  A `{:put, key, row}` carries the complete final row, including ordering
  metadata. A `{:delete, key}` also covers rows absent from a replacement
  snapshot. Keys restored to their original state are omitted.

  All input events are processed in order. The changes describe the net effect
  of this call. Use the original stream for intermediate transitions and cursors.
  """
  @spec apply_with_changes(rows(), input(), [option()]) :: {rows(), [change()]}
  def apply_with_changes(rows, values, opts) when is_map(rows) do
    {updated, touched} = fold(rows, values, opts, MapSet.new())
    {updated, changes(rows, updated, touched)}
  end

  # After a reset every row on this host is a candidate. Avoid building a
  # second index of the whole snapshot, including rows removed by the reset.
  defp changes(rows, updated, :all) do
    deletes = for {key, _} <- rows, not is_map_key(updated, key), do: {:delete, key}
    puts = for {key, row} <- updated, rows[key] !== row, do: {:put, key, row}
    deletes ++ puts
  end

  defp changes(rows, updated, touched) do
    Enum.reduce(touched, [], fn key, changes ->
      previous = Map.get(rows, key)

      case Map.get(updated, key) do
        ^previous -> changes
        nil -> [{:delete, key} | changes]
        row -> [{:put, key, row} | changes]
      end
    end)
  end

  defp fold(rows, values, opts, touched) do
    host = Keyword.fetch!(opts, :host)
    opts = Policy.new(opts)
    Enum.reduce(List.wrap(values), {rows, touched}, &apply_item(&2, &1, host, opts))
  end

  @doc "Return `{:upsert, row}` / `{:delete, thread_id}` operations for wire items."
  @spec normalize(input(), [option()]) :: [{:upsert, Thread.t()} | {:delete, String.t()}]
  def normalize(values, opts \\ []) do
    host = Keyword.fetch!(opts, :host)
    opts = Policy.new(opts)

    Enum.flat_map(List.wrap(values), fn item ->
      item
      |> decode(host, opts)
      |> operations(opts, fn _id -> %Thread{} end)
      |> Enum.map(fn
        {:upsert, patch} -> {:upsert, struct(Thread, Map.put(patch, :host, host))}
        removal -> removal
      end)
    end)
  end

  defp apply_item(acc, item, host, opts) do
    item = decode(item, host, opts)

    {rows, touched} =
      if item == :reset or match?({:snapshot, _}, item),
        do: reset(acc, host),
        else: acc

    lookup = fn id -> Map.get(rows, {host, id}, %Thread{state: "idle"}) end

    Enum.reduce(operations(item, opts, lookup), {rows, touched}, fn
      {:delete, id}, {rows, touched} ->
        key = {host, id}
        {Map.delete(rows, key), touch(touched, key)}

      {:upsert, %{thread_id: id} = patch}, {rows, touched} ->
        key = {host, id}
        existing = Map.get(rows, key, %Thread{thread_id: id, host: host})
        {Map.put(rows, key, merge_patch(existing, patch, opts)), touch(touched, key)}
    end)
  end

  defp reset({rows, touched}, host) do
    rows = Map.reject(rows, fn {{row_host, _}, _} -> row_host == host end)
    {rows, if(touched, do: :all)}
  end

  defp touch(%MapSet{} = touched, key), do: MapSet.put(touched, key)
  defp touch(mode, _key), do: mode

  defp decode(%Prepared{} = prepared, host, opts),
    do: {:prepared, Prepared.operations!(prepared, host, opts)}

  defp decode(item, _, _), do: decode(item)

  defp decode(:reset), do: :reset
  defp decode({:put, :thread, id, %{"id" => id} = row}), do: {:thread, row}
  defp decode({:delete, :thread, _} = deletion), do: deletion

  defp decode(item) do
    case Event.decode(item) do
      :other -> {:detail, item}
      shell -> shell
    end
  end

  defp operations({:snapshot, snapshot}, opts, _lookup),
    do: Enum.flat_map(Event.threads(snapshot), &shell_row(&1, opts, %Thread{state: "idle"}))

  defp operations({:thread, %{"id" => id} = thread}, opts, lookup),
    do: shell_row(thread, opts, lookup.(id))

  defp operations({:delete, :thread, id}, _, _), do: [{:delete, id}]
  defp operations({:prepared, operations}, _, _), do: operations
  defp operations({:detail, item}, opts, _), do: elem(detail(item, opts), 0)
  defp operations(_, _, _), do: []

  # Preparation uses exactly the raw projection selection and event patches.
  @doc false
  def detail(%{"kind" => "snapshot", "projection" => projection}, opts),
    do: detail(projection, opts)

  def detail(%{"thread" => thread} = projection, opts) do
    case thread_patch(thread) do
      {:delete, id} ->
        {[{:delete, id}], %{}, %{}}

      {:upsert, patch} ->
        runs = Map.get(projection, "runs", [])
        newest_run = newest_run(runs, opts)

        messages = Map.get(projection, "messages", [])

        eligible =
          if opts.roles == :all,
            do: messages,
            else: Enum.filter(messages, &Policy.include_message?(opts, &1))

        message = Enum.max_by(eligible, &message_order/1, fn -> %{} end)

        runs = if opts.latest, do: [newest_run], else: runs
        turns = if opts.turns, do: Map.get(projection, "providerTurns", []), else: []
        times = Enum.map(runs ++ turns, &turn_time(&1, opts))

        patch =
          patch
          |> Map.put(
            :state,
            if(thread["archivedAt"], do: "archived", else: newest_run["status"] || "idle")
          )
          |> Map.put(:__replace__, true)
          |> Map.put(:__meta__, %{
            run: run_meta(newest_run),
            message: message_meta(message),
            archived: not is_nil(thread["archivedAt"])
          })
          |> Map.put(:last_turn_at, latest(times))
          |> Map.put(:last_message_snippet, snippet(message["text"], opts))

        {[{:upsert, patch}], newest_run, message}
    end
  end

  def detail(%{"kind" => "event", "event" => event}, opts) when is_map(event) do
    payload = event["payload"] || %{}
    run = if event["type"] in ["run.created", "run.updated"], do: payload, else: %{}
    message = if event["type"] == "message.updated", do: payload, else: %{}
    {event(event, opts), run, message}
  end

  def detail(_, _opts), do: {[], %{}, %{}}

  @latest_run_times ~w(latestRunRequestedAt latestRunStartedAt latestRunCompletedAt)

  defp shell_times(%{completed: true}), do: ~w(latestRunRequestedAt latestRunCompletedAt)
  defp shell_times(%{latest: true}), do: @latest_run_times
  defp shell_times(_), do: ["activityRunStartedAt" | @latest_run_times]

  defp shell_row(%{"id" => _} = thread, opts, previous) do
    case thread_patch(thread) do
      {:delete, id} ->
        [{:delete, id}]

      {:upsert, patch} ->
        old = previous.__meta__
        run = shell_run(thread, previous)

        archived = Event.archived(thread, previous.state == "archived")

        # Keep each timestamp so clearing one can reveal the next latest.
        changed = Map.take(thread, shell_times(opts))
        reset = (opts.latest or opts.completed) and run.id != get_in(old, [:run, :id])
        prior = if reset, do: %{}, else: Map.get(old, :shell_times, %{})
        times = Map.merge(prior, changed)

        last_turn =
          cond do
            not reset and map_size(changed) == 0 -> previous.last_turn_at
            opts.completed -> times["latestRunCompletedAt"] || times["latestRunRequestedAt"]
            true -> latest(Map.values(times))
          end

        {message, preview} =
          case Map.fetch(thread, "latestVisibleMessage") do
            {:ok, nil} ->
              {message_meta(%{}), nil}

            {:ok, value} ->
              if Policy.include_message?(opts, value),
                do: {message_meta(value), snippet(value["text"], opts)},
                else: previous_message(previous)

            :error ->
              previous_message(previous)
          end

        patch =
          Map.merge(patch, %{
            state: if(archived, do: "archived", else: run.status),
            last_turn_at: last_turn,
            last_message_snippet: preview,
            __replace__: true,
            __meta__: %{run: run, message: message, archived: archived, shell_times: times}
          })

        [{:upsert, patch}]
    end
  end

  defp shell_row(_, _, _), do: []

  defp previous_message(previous),
    do: {Map.get(previous.__meta__, :message, message_meta(%{})), previous.last_message_snippet}

  defp shell_run(thread, previous) do
    old = Map.get(previous.__meta__, :run, %{})
    id = Map.get(thread, "latestRunId", old[:id])
    same_run? = id == old[:id]
    fallback = if previous.state == "archived", do: "idle", else: previous.state

    %{
      id: id,
      ordinal: if(same_run?, do: old[:ordinal]),
      requested_at:
        Map.get(thread, "latestRunRequestedAt", if(same_run?, do: old[:requested_at])),
      status: Map.get(thread, "status", old[:status] || fallback)
    }
  end

  defp thread_patch(%{"id" => id, "deletedAt" => deleted}) when not is_nil(deleted),
    do: {:delete, id}

  defp thread_patch(%{"id" => id} = thread) do
    patch = %{thread_id: id}

    patch =
      if Map.has_key?(thread, "title"), do: Map.put(patch, :title, thread["title"]), else: patch

    {:upsert, patch}
  end

  defp event(%{"type" => "thread.deleted", "threadId" => id}, _opts), do: [{:delete, id}]

  defp event(%{"type" => "thread." <> _, "payload" => %{"id" => _} = thread} = event, _opts) do
    case thread_patch(thread) do
      {:delete, id} ->
        [{:delete, id}]

      {:upsert, patch} ->
        patch =
          case event["type"] do
            "thread.archived" ->
              patch |> Map.put(:state, "archived") |> Map.put(:__meta__, %{archived: true})

            "thread.unarchived" ->
              patch |> Map.put(:state, "idle") |> Map.put(:__meta__, %{archived: false})

            _ ->
              patch
          end

        [{:upsert, patch}]
    end
  end

  defp event(%{"type" => type, "threadId" => id, "payload" => payload}, opts)
       when type in ["run.created", "run.updated"] do
    [
      {:upsert,
       %{
         thread_id: id,
         state: payload["status"],
         last_turn_at: turn_time(payload, opts),
         __meta__: %{run: run_meta(payload)}
       }}
    ]
  end

  defp event(
         %{"type" => "provider-turn.updated", "threadId" => id, "payload" => payload},
         %{turns: true} = opts
       ),
       do: [{:upsert, %{thread_id: id, last_turn_at: turn_time(payload, opts)}}]

  defp event(%{"type" => "message.updated", "threadId" => id, "payload" => payload}, opts) do
    if Policy.include_message?(opts, payload) do
      [
        {:upsert,
         %{
           thread_id: id,
           last_message_snippet: snippet(payload["text"], opts),
           __meta__: %{message: message_meta(payload)}
         }}
      ]
    else
      []
    end
  end

  defp event(_, _opts), do: []

  defp snippet(nil, _opts), do: nil

  defp snippet(text, opts) when is_binary(text) do
    text
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.slice(0, opts.snippet_length)
    |> :binary.copy()
  end

  defp newest_run([], _), do: %{}

  defp newest_run([head | rest], %{latest: true}) do
    Enum.reduce(rest, head, fn run, prior ->
      if latest_run?(run_meta(run), run_meta(prior)), do: run, else: prior
    end)
  end

  defp newest_run(runs, _), do: Enum.max_by(runs, &Map.get(&1, "ordinal", 0))

  @doc false
  def turn_time(value, %{completed: true}), do: value["completedAt"] || value["requestedAt"]

  def turn_time(value, _),
    do: latest(Enum.map(~w(requestedAt workStartedAt startedAt completedAt), &value[&1]))

  @doc false
  def run_meta(run),
    do: %{
      id: run["id"],
      ordinal: run["ordinal"],
      requested_at: run["requestedAt"],
      status: run["status"]
    }

  defp message_meta(message),
    do: %{id: message["id"], created_at: message["createdAt"], updated_at: message["updatedAt"]}

  defp message_order(message), do: {timestamp_key(message["createdAt"]), message["id"] || ""}

  defp merge_patch(existing, patch, opts) do
    {replace?, patch} = Map.pop(patch, :__replace__, false)

    if replace? do
      struct(existing, patch)
    else
      candidate = Map.get(patch, :__meta__, %{})
      old = existing.__meta__

      {patch, candidate} =
        if Map.has_key?(candidate, :run) and not accept_run?(candidate.run, old[:run], opts) do
          patch = if opts.latest, do: Map.delete(patch, :last_turn_at), else: patch
          {Map.delete(patch, :state), Map.delete(candidate, :run)}
        else
          {patch, candidate}
        end

      {patch, candidate} =
        if Map.has_key?(candidate, :message) and
             not newer_message?(candidate.message, Map.get(old, :message)) do
          {Map.delete(patch, :last_message_snippet), Map.delete(candidate, :message)}
        else
          {patch, candidate}
        end

      meta = Map.merge(old, candidate)

      patch =
        cond do
          Map.get(meta, :archived) == true ->
            Map.put(patch, :state, "archived")

          Map.get(candidate, :archived) == false ->
            Map.put(patch, :state, get_in(meta, [:run, :status]) || "idle")

          true ->
            patch
        end

      patch =
        cond do
          not Map.has_key?(patch, :last_turn_at) -> patch
          opts.latest and not same_run?(candidate[:run], old[:run]) -> patch
          true -> Map.update!(patch, :last_turn_at, &latest([&1, existing.last_turn_at]))
        end

      struct(existing, Map.put(patch, :__meta__, meta))
    end
  end

  defp accept_run?(new, old, %{latest: true}), do: latest_run?(new, old)
  defp accept_run?(new, old, _), do: newer_run?(new, old)
  defp latest_run?(new, old), do: same_run?(new, old) or newer_run?(new, old)

  # Missing IDs alone cannot establish that two updates describe the same run.
  defp same_run?(%{id: nil, ordinal: a}, %{id: nil, ordinal: b})
       when is_integer(a) and is_integer(b), do: a == b

  defp same_run?(%{id: nil, requested_at: a}, %{id: nil, requested_at: b})
       when is_binary(a) and is_binary(b), do: timestamp_key(a) == timestamp_key(b)

  defp same_run?(%{id: id}, %{id: id}) when not is_nil(id), do: true
  defp same_run?(_, _), do: false

  defp newer_run?(_new, nil), do: true
  defp newer_run?(%{id: id}, %{id: id}) when not is_nil(id), do: true

  defp newer_run?(%{ordinal: new}, %{ordinal: old}) when is_integer(new) and is_integer(old),
    do: new > old

  defp newer_run?(%{requested_at: new}, %{requested_at: old})
       when is_binary(new) and is_binary(old), do: timestamp_key(new) > timestamp_key(old)

  defp newer_run?(_new, %{id: nil}), do: true
  defp newer_run?(_new, _old), do: false

  defp newer_message?(_new, nil), do: true

  defp newer_message?(%{id: id} = new, %{id: id} = old) when not is_nil(id),
    do: timestamp_key(new.updated_at) >= timestamp_key(old.updated_at)

  defp newer_message?(new, old) do
    new_time = new.created_at
    old_time = old.created_at || old.updated_at

    cond do
      is_binary(new_time) and is_binary(old_time) ->
        {timestamp_key(new_time), new.id || ""} > {timestamp_key(old_time), old.id || ""}

      old.id == nil ->
        true

      true ->
        false
    end
  end

  defp latest(times),
    do: times |> Enum.reject(&is_nil/1) |> Enum.max_by(&timestamp_key/1, fn -> nil end)

  defp timestamp_key(nil), do: {0, ""}

  defp timestamp_key(time) do
    case DateTime.from_iso8601(time) do
      {:ok, date, _offset} -> {1, DateTime.to_unix(date, :microsecond)}
      {:error, _} -> {0, time}
    end
  end
end
