defmodule T3.HistoryTest do
  use ExUnit.Case, async: true
  alias T3.{Error, HTTP}
  alias T3.Thread.{History, Request}
  import Plug.Conn

  @initial %{
    "snapshotSequence" => 9,
    "historyCursor" => "opaque /&",
    "hasMoreHistory" => true,
    "projection" => %{"thread" => %{"id" => "t"}, "runtimeRequests" => []}
  }
  @page %{
    "snapshotSequence" => 10,
    "nextCursor" => "older",
    "hasMoreHistory" => true,
    "items" => [%{"position" => 4}],
    "subagents" => [%{"id" => "child"}]
  }
  @last %{"snapshotSequence" => 10, "nextCursor" => nil, "hasMoreHistory" => false, "items" => []}

  defp server(responses) do
    owner = self()
    q = start_supervised!({Agent, fn -> responses end})

    plug = fn conn, _ ->
      send(
        owner,
        {:request, conn.request_path, URI.decode_query(conn.query_string),
         get_req_header(conn, "x-t3-orchestration-protocol")}
      )

      {status, body} = Agent.get_and_update(q, fn [reply | tail] -> {reply, tail} end)
      conn |> put_resp_content_type("application/json") |> send_resp(status, JSON.encode!(body))
    end

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    HTTP.new(base_url: "http://127.0.0.1:#{port}", token: "fake")
  end

  test "one authenticated page per call, cursors stay scoped and changes remain visible" do
    http = server([{200, @initial}, {200, @page}, {200, @last}])
    assert {:ok, h} = History.open(http, "t", view: :activity, through_entry_id: "goal")
    assert_receive {:request, "/api/orchestration/threads/t/bounded", %{}, ["2"]}
    assert h.pending.pending == :unknown and h.coverage == :partial
    refute inspect(h) =~ "opaque"

    assert {:error, %Error{code: :origin_mismatch}} =
             History.next(%{http | base_url: "https://elsewhere.example"}, h)

    for changed <- [%{h | view: :work}, %{h | thread_id: "other"}, %{h | cursor: "other"}] do
      assert {:error, %Error{code: :invalid_cursor}} = History.next(http, changed)
    end

    assert {:ok, p} = History.next(http, h)

    assert_receive {:request, "/api/orchestration/threads/t/history",
                    %{"cursor" => "opaque /&", "view" => "activity", "throughEntryId" => "goal"},
                    ["2"]}

    assert p.sequence_changed? and p.snapshot_sequence == 10
    assert p.items == @page["items"] and p.subagents == @page["subagents"]
    assert p.projection == nil and p.pending == nil
    assert {:ok, last} = History.next(http, p)
    assert_receive {:request, _, %{"cursor" => "older", "view" => "activity"}, _}
    assert last.sequence_changed? and last.coverage == :view_exhausted
    assert :done = History.next(http, last)
    refute_received {:request, _, _, _}
  end

  test "work traversals use an anchor and its own cursor, never the history cursor" do
    anchor = %{
      "sourceItemId" => "row",
      "item" => %{"deferredWork" => %{"cursor" => "group", "itemCount" => 201}}
    }

    snapshot = put_in(@initial, ["projection", "visibleTurnItems"], [anchor])

    http =
      server([
        {200, snapshot},
        {200, @page},
        {200, @last},
        {200, %{@last | "items" => [anchor]}},
        {200, @last}
      ])

    assert_raise ArgumentError, fn -> History.open(http, "t", view: :work) end
    assert {:ok, h} = History.open(http, "t", view: :activity, defer_work: true, max_pages: 2)
    assert_receive {:request, _, %{"deferWork" => "1"}, _}
    assert {:error, %Error{code: :invalid_cursor}} = History.work(http, h, "missing")

    assert {:error, %Error{code: :invalid_cursor}} =
             History.work(http, %{h | thread_id: "other"}, "row")

    refute_received {:request, _, _, _}

    assert {:ok, work} = History.work(http, h, "row")

    assert_receive {:request, _,
                    %{"cursor" => "group", "view" => "work", "throughEntryId" => "row"} = query,
                    _}

    refute Map.has_key?(query, "deferWork")
    assert work.view == :work and work.remaining == 1
    assert {:ok, final} = History.next(http, work)

    assert_receive {:request, _,
                    %{"cursor" => "older", "view" => "work", "throughEntryId" => "row"}, _}

    assert :done = History.next(http, final)

    assert {:ok, page} = History.next(http, h)

    assert_receive {:request, _,
                    %{"view" => "activity", "cursor" => "opaque /&", "deferWork" => "1"}, _}

    assert :done = History.next(http, page)
    assert {:ok, part} = History.work(http, page, "row")
    assert part.remaining == 0
    assert_receive {:request, _, %{"cursor" => "group", "throughEntryId" => "row"}, _}
  end

  test "invalid windows, unknown coverage and cursor cycles never silently mean done" do
    http =
      server([
        {200, put_in(@initial, ["projection", "thread", "id"], "other")},
        {200, Map.drop(@initial, ["historyCursor", "hasMoreHistory"])},
        {200, %{@initial | "historyCursor" => nil}},
        {200, @initial},
        {200, @page},
        {200, %{@page | "nextCursor" => @initial["historyCursor"]}},
        {200, Map.delete(@last, "items")}
      ])

    assert {:error, %Error{code: :invalid_history}} = History.open(http, "t")
    assert {:ok, h} = History.open(http, "t")
    assert h.coverage == :unknown
    assert {:error, %Error{code: :invalid_cursor}} = History.next(http, h)
    assert {:error, %Error{code: :invalid_cursor}} = History.open(http, "t")
    {:ok, h} = History.open(http, "t", view: :activity)
    {:ok, p} = History.next(http, h)
    assert {:error, %Error{code: :invalid_cursor}} = History.next(http, p)
    assert {:error, %Error{code: :invalid_history}} = History.next(http, p)
  end

  test "read limits and structured HTTP failures do not turn into missing threads" do
    http =
      server([
        {200, @initial},
        {200, @page},
        {403, %{}},
        {404, %{}},
        {501, %{}},
        {400, %{"code" => "invalid_request", "reason" => "invalid_history_cursor"}}
      ])

    {:ok, h} = History.open(http, "t", max_pages: 1)
    {:ok, p} = History.next(http, h)
    assert {:error, %Error{code: :page_limit}} = History.next(http, p)

    for code <- [403, 404, :unavailable, :invalid_cursor] do
      assert {:error, %Error{kind: :http, code: ^code} = error} = History.open(http, "t")
      refute Error.thread_not_found?(error)
    end

    assert_raise ArgumentError, fn -> History.open(http, "t", view: :typo) end
  end

  test "pending evidence includes only observed pending entries, without answers or inferred absence" do
    request = %{
      "id" => "q",
      "status" => "pending",
      "kind" => "user_input",
      "answers" => ["private"]
    }

    rows = [%{request | "status" => "expired"}, %{request | "status" => "resolved"}, request]

    assert %{pending: true, requests: [%Request{id: "q", blocking: :unknown}]} =
             result = Request.from_projection(%{"runtimeRequests" => rows})

    refute inspect(result) =~ "private"

    assert Request.from_projection(%{"runtimeRequests" => tl(Enum.reverse(rows))}).pending ==
             :unknown

    assert Request.from_projection(%{}).coverage == :unknown
  end
end
