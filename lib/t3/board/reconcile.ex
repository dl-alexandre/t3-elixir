defmodule T3.Board.Reconcile do
  @moduledoc false
  alias T3.Board
  alias T3.Board.{Observation, Thread}

  def reconcile(%Observation{source: :shell} = shell, %Observation{source: :detail} = detail) do
    cond do
      shell.host !== detail.host or shell.thread_id != detail.thread_id ->
        {:error, :identity_mismatch}

      shell.policy != detail.policy ->
        {:error, :policy_mismatch}

      shell.removed? or shell.deleted? or detail.deleted? ->
        evidence = %{
          removed?: shell.removed?,
          deleted?: shell.deleted? or detail.deleted?,
          location: shell.location,
          source: if(detail.deleted? and not shell.deleted?, do: :detail, else: :shell)
        }

        {:ok, %{row: nil, evidence: evidence}}

      true ->
        combine(shell, detail)
    end
  end

  def reconcile(_, _), do: {:error, :invalid_sources}

  defp combine(shell, detail) do
    {selected, reason} = run_source(shell, detail)

    run =
      if same_id?(shell.run, detail.run),
        do: merge_run(shell, detail, selected),
        else: selected.run

    {preview, message_reason} = message_source(shell, detail)
    title = if shell.title == :missing, do: detail, else: shell
    archive = if shell.archive == :missing, do: detail, else: shell
    at = Board.turn_time(run, shell.policy)
    # A combined view must never become either stream's next reducer cache.
    row = %Thread{
      host: shell.host,
      thread_id: shell.thread_id,
      title: value(title.title),
      state: state(archive.archive, run),
      last_turn_at: at,
      last_message_snippet: if(preview.row, do: preview.row.last_message_snippet)
    }

    evidence = %{
      deleted?: false,
      removed?: false,
      title: title.source,
      archive: archive.source,
      run: %{source: selected.source, reason: reason, fields: run, activity_at: at},
      message: %{source: preview.source, reason: message_reason},
      activity: %{shell: activity(shell), detail: activity(detail)}
    }

    {:ok, %{row: row, evidence: evidence}}
  end

  defp state({:value, true}, _), do: "archived"
  defp state(_, %{"status" => status}), do: status
  defp state(_, run), do: if(known?(run), do: nil, else: "idle")

  defp value({:value, x}), do: x
  defp value(_), do: nil
  defp activity(%{row: nil}), do: nil
  defp activity(obs), do: obs.row.last_turn_at

  defp same_id?(%{"id" => id}, %{"id" => id}) when is_binary(id), do: String.trim(id) != ""
  defp same_id?(_, _), do: false

  defp run_source(s, d) do
    cond do
      Observation.field(s, "id") == :cleared ->
        if is_binary(d.run["id"]) and field_order(s, d, "id") == :lt,
          do: {d, :later_sequence},
          else: {s, :cleared}

      d.run == %{} ->
        {s, :missing}

      same_id?(s.run, d.run) ->
        same_run(s, d)

      not known?(s.run) and s.run["status"] in [nil, "idle"] and known?(d.run) ->
        {d, :missing}

      true ->
        ordered_run(s, d)
    end
  end

  defp known?(run),
    do: is_binary(run["id"]) or is_integer(run["ordinal"]) or instant(run["requestedAt"]) != nil

  defp ordered_run(s, d) do
    ordinal = compare(s.run["ordinal"], d.run["ordinal"])
    time = compare_time(s.run["requestedAt"], d.run["requestedAt"])

    cond do
      ordinal == :eq and is_binary(s.run["id"]) and is_binary(d.run["id"]) -> {s, :incomparable}
      ordinal in [:gt, :lt] and time in [:gt, :lt] and ordinal != time -> {s, :incomparable}
      ordinal in [:gt, :lt] -> choose(s, d, ordinal, :higher_ordinal)
      time in [:gt, :lt] -> choose(s, d, time, :later_request)
      true -> {s, :incomparable}
    end
  end

  defp same_run(s, d) do
    a = s.run["status"]
    b = d.run["status"]
    order = field_order(s, d, "status")

    cond do
      not Map.has_key?(d.run, "status") -> {s, :same_run}
      not Map.has_key?(s.run, "status") -> {d, :same_run}
      order in [:gt, :lt] -> choose(s, d, order, :later_sequence)
      a == b -> {s, :same_run}
      terminal?(b) and not terminal?(a) and a != nil -> {d, :terminal}
      terminal?(a) and not terminal?(b) -> {s, :terminal}
      true -> {s, :incomparable}
    end
  end

  defp terminal?(status), do: status in ~w(completed interrupted failed cancelled rolled_back)

  defp field_order(s, d, k), do: compare(s.run_sequences[k], d.run_sequences[k])

  defp merge_run(s, d, winner) do
    merged =
      Map.merge(s.run, d.run, fn k, a, b ->
        cond do
          k == "status" ->
            winner.run[k]

          field_order(s, d, k) == :lt ->
            b

          field_order(s, d, k) == :gt ->
            a

          k == "completedAt" and winner.source == :detail and terminal?(d.run["status"]) and
              not terminal?(s.run["status"]) ->
            b

          true ->
            a
        end
      end)

    # An earlier completion on the same ID must not leak into a later
    # non-terminal update just because the update omitted completedAt.
    if winner.run["status"] in ~w(preparing queued starting running waiting) and
         not Map.has_key?(winner.run, "completedAt"),
       do: Map.delete(merged, "completedAt"),
       else: merged
  end

  defp message_source(%{message: :cleared} = s, d) do
    if match?({:value, _}, d.message) and compare(s.message_sequence, d.message_sequence) == :lt,
      do: {d, :later_sequence},
      else: {s, :cleared}
  end

  defp message_source(
         %{message: :filtered, retained_message: prior} = s,
         %{message: {:value, _}} = d
       )
       when is_map(prior),
       do: message_source(%{s | message: {:value, prior}}, d)

  defp message_source(%{message: {:value, a}} = s, %{message: {:value, b}} = d) do
    same = same_id?(a, b)
    key = if same, do: "updatedAt", else: "createdAt"
    {left, right} = {a["id"], b["id"]}

    case compare_time(a[key], b[key]) do
      order when order in [:gt, :lt] ->
        choose(s, d, order, if(same, do: :later_edit, else: :later_creation))

      :eq when same and s.row.last_message_snippet == d.row.last_message_snippet ->
        {s, :same_message}

      :eq when is_binary(left) and is_binary(right) and left != right ->
        if left > right, do: {s, :id_tie_break}, else: {d, :id_tie_break}

      _ ->
        if compare(s.message_sequence, d.message_sequence) == :lt and same,
          do: {d, :later_sequence},
          else: {s, :incomparable}
    end
  end

  defp message_source(s, %{message: {:value, _}} = d), do: {d, s.message}
  defp message_source(%{message: :filtered} = s, _), do: {s, :filtered}
  defp message_source(s, d), do: {s, d.message}

  defp choose(s, _, :gt, reason), do: {s, reason}
  defp choose(_, d, :lt, reason), do: {d, reason}
  defp compare(a, b) when is_integer(a) and is_integer(b) and a > b, do: :gt
  defp compare(a, b) when is_integer(a) and is_integer(b) and a < b, do: :lt
  defp compare(a, a) when is_integer(a), do: :eq
  defp compare(_, _), do: :unknown
  defp compare_time(a, b), do: compare(instant(a), instant(b))

  defp instant(time) when is_binary(time) do
    case DateTime.from_iso8601(time) do
      {:ok, date, _} -> DateTime.to_unix(date, :microsecond)
      _ -> nil
    end
  end

  defp instant(_), do: nil
end
