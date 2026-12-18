defmodule T3.Thread.History do
  @moduledoc """
  One authenticated HTTP read at a time. `open/3` returns the initial bounded
  projection. Only subsequent pages are filtered by `:view`. Keep this
  value intact when calling `next/2`. Its cursor is opaque and unrelated to
  stream resume sequences.

  `:view_exhausted` means no older page was advertised for this traversal.
  It cannot establish a complete transcript, an exact count or absence of
  pending requests. Compare sequences across pages. Results can change
  during pagination. The HTTP client's `:max_body_bytes` bounds each read.
  """
  alias T3.{Error, HTTP}
  alias T3.HTTP.{Orchestration, Response}
  alias T3.Thread.Request

  @derive {Inspect, only: [:kind, :view, :has_more, :coverage, :sequence_changed?]}
  defstruct [
    :kind,
    :thread_id,
    :view,
    :projection,
    :items,
    :subagents,
    :cursor,
    :cursor_scope,
    :has_more,
    :coverage,
    :snapshot_sequence,
    :pending,
    :origin,
    :through_entry_id,
    :remaining,
    defer_work: false,
    sequence_changed?: false,
    seen: MapSet.new()
  ]

  @type view :: :conversation | :activity | :work
  @type option ::
          {:view, :conversation | :activity}
          | {:through_entry_id, String.t()}
          | {:max_pages, pos_integer()}
          | {:defer_work, boolean()}
  @type t :: %__MODULE__{
          kind: :snapshot | :page,
          thread_id: String.t(),
          view: view(),
          projection: map() | nil,
          items: [map()] | nil,
          subagents: [map()] | nil,
          cursor: String.t() | nil,
          cursor_scope: tuple() | nil,
          has_more: boolean() | :unknown,
          coverage: :partial | :view_exhausted | :unknown,
          snapshot_sequence: non_neg_integer(),
          sequence_changed?: boolean(),
          pending: map() | nil,
          origin: String.t(),
          through_entry_id: String.t() | nil,
          defer_work: boolean(),
          remaining: non_neg_integer(),
          seen: MapSet.t()
        }

  @doc """
  Open a history window for a thread on an environment HTTP client. Select
  `:conversation` (default) or `:activity` for subsequent pages.
  Set `:defer_work` to true to allow large groups of work to be folded
  into anchors. Use `work/3` to read one of those groups.
  `:max_pages` limits additional reads to 100 by default. A confirmed
  HTTP 501 returns an error with code `:unavailable`.
  """
  @spec open(HTTP.t(), String.t(), [option()]) :: {:ok, t()} | {:error, Error.t()}
  def open(%HTTP{} = http, id, opts \\ []) do
    opts =
      Keyword.validate!(opts,
        view: :conversation,
        max_pages: 100,
        through_entry_id: nil,
        defer_work: false
      )

    view = opts[:view]
    max = opts[:max_pages]
    through = opts[:through_entry_id]

    unless valid?(id) and view in [:conversation, :activity] and is_integer(max) and
             is_boolean(opts[:defer_work]) and
             max > 0 and
             (is_nil(through) or valid?(through)),
           do: raise(ArgumentError, "invalid thread history arguments")

    state = %__MODULE__{
      origin: http.base_url,
      thread_id: id,
      view: view,
      through_entry_id: through,
      defer_work: opts[:defer_work],
      remaining: max
    }

    query = with_deferral(%{}, state)

    with {:ok, body} <- response(Orchestration.thread_bounded_snapshot(http, id, query: query)) do
      case body do
        %{"projection" => %{"thread" => %{"id" => ^id}} = projection} ->
          snapshot = %{
            state
            | kind: :snapshot,
              projection: projection,
              pending: Request.from_projection(projection)
          }

          finish(snapshot, body, "historyCursor")

        _ ->
          invalid()
      end
    end
  end

  @doc """
  Experimental. Read the first page of deferred work anchored at a row's `sourceItemId`
  in a snapshot or history page. This starts a separate traversal with
  the remaining page budget. Continue it with `next/2`. Keep the original
  page to continue reading older history. Deferred group traversal has
  fixture coverage only.
  """
  @spec work(HTTP.t(), t(), String.t()) :: {:ok, t()} | {:error, Error.t()}
  def work(%HTTP{} = http, %__MODULE__{} = page, source_item_id) do
    rows = if page.projection, do: page.projection["visibleTurnItems"], else: page.items

    with true <- page.defer_work and page.cursor_scope == scope(page, page.cursor),
         true <- valid?(source_item_id) and is_list(rows),
         [%{"item" => %{"deferredWork" => %{"cursor" => cursor}}}] <-
           Enum.filter(rows, &match?(%{"sourceItemId" => ^source_item_id}, &1)),
         true <- valid?(cursor) do
      cursor = :binary.copy(cursor)

      work = %{
        page
        | view: :work,
          defer_work: false,
          through_entry_id: :binary.copy(source_item_id),
          cursor: cursor,
          has_more: true,
          seen: MapSet.new([cursor])
      }

      next(http, %{work | cursor_scope: scope(work, cursor)})
    else
      _ -> failure(:configuration, :invalid_cursor)
    end
  end

  @doc """
  Read one older page, or return `:done` on exhaustion. A repeated cursor,
  unknown continuation or origin mismatch is an error. No implicit retries.
  """
  @spec next(HTTP.t(), t()) :: {:ok, t()} | :done | {:error, Error.t()}
  def next(%HTTP{} = http, %__MODULE__{} = page) do
    cond do
      page.origin != http.base_url ->
        failure(:configuration, :origin_mismatch)

      page.has_more == true and page.cursor_scope != scope(page, page.cursor) ->
        failure(:configuration, :invalid_cursor)

      page.has_more == false ->
        :done

      page.has_more != true or not valid?(page.cursor) ->
        failure(:protocol, :invalid_cursor)

      page.remaining == 0 ->
        failure(:configuration, :page_limit)

      true ->
        fetch(http, page)
    end
  end

  defp fetch(http, page) do
    query = with_deferral(%{"cursor" => page.cursor, "view" => Atom.to_string(page.view)}, page)

    query =
      if page.through_entry_id,
        do: Map.put(query, "throughEntryId", page.through_entry_id),
        else: query

    with {:ok, body} <-
           response(Orchestration.thread_history_page(http, page.thread_id, query: query)) do
      items = body["items"]
      agents = body["subagents"]

      if records?(items) and (is_nil(agents) or records?(agents)) do
        next = %{
          page
          | kind: :page,
            items: items,
            subagents: agents,
            projection: nil,
            pending: nil,
            remaining: page.remaining - 1
        }

        finish(next, body, "nextCursor")
      else
        invalid()
      end
    end
  end

  defp with_deferral(query, %{defer_work: true}), do: Map.put(query, "deferWork", "1")
  defp with_deferral(query, _), do: query

  defp finish(page, body, key) do
    seq = body["snapshotSequence"]
    cursor = body[key]
    more = Map.get(body, "hasMoreHistory", :unknown)

    cond do
      not is_integer(seq) or seq < 0 or
          Map.get(body, "threadId", page.thread_id) != page.thread_id ->
        invalid()

      more == :unknown and not Map.has_key?(body, key) and page.kind == :snapshot ->
        {:ok,
         %{
           page
           | snapshot_sequence: seq,
             coverage: :unknown,
             has_more: :unknown,
             cursor_scope: scope(page, nil)
         }}

      not is_boolean(more) or not Map.has_key?(body, key) ->
        invalid()

      (more and not valid?(cursor)) or (not more and not is_nil(cursor)) or
          MapSet.member?(page.seen, cursor) ->
        failure(:protocol, :invalid_cursor)

      true ->
        changed = page.sequence_changed? or page.snapshot_sequence not in [nil, seq]
        # Never keep a previous page's response buffer alive through its cursor.
        cursor = if more, do: :binary.copy(cursor)
        seen = if more, do: MapSet.put(page.seen, cursor), else: MapSet.new()

        {:ok,
         %{
           page
           | cursor: cursor,
             cursor_scope: scope(page, cursor),
             seen: seen,
             has_more: more,
             snapshot_sequence: seq,
             sequence_changed?: changed,
             coverage: if(more, do: :partial, else: :view_exhausted)
         }}
    end
  end

  defp scope(page, cursor),
    do: {page.origin, page.thread_id, page.view, page.through_entry_id, page.defer_work, cursor}

  defp response({:ok, %Response{body: body}}) when is_map(body), do: {:ok, body}
  defp response({:ok, _}), do: invalid()

  defp response({:error, %Error{kind: :http, code: 501} = error}),
    do: failure(:http, :unavailable, error)

  defp response(
         {:error,
          %Error{
            kind: :http,
            code: 400,
            details: %Response{
              body: %{"code" => "invalid_request", "reason" => "invalid_history_cursor"}
            }
          } = error}
       ),
       do: failure(:http, :invalid_cursor, error)

  defp response({:error, _} = error), do: error

  defp records?(list), do: is_list(list) and Enum.all?(list, &is_map/1)

  defp valid?(value),
    do: is_binary(value) and String.valid?(value) and value != "" and String.trim(value) == value

  defp invalid, do: failure(:protocol, :invalid_history)

  defp failure(kind, code, cause \\ nil),
    do:
      {:error,
       %Error{kind: kind, code: code, message: "Thread history unavailable", details: cause}}
end
