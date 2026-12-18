defmodule T3.ReaderFixture.Socket do
  @behaviour WebSock
  def init(owner) do
    send(owner, {:reader_socket, self()})
    {:ok, owner}
  end

  def handle_in({bytes, [opcode: :text]}, owner) do
    frame = JSON.decode!(bytes)
    send(owner, {:reader_wire, self(), frame})

    case frame do
      %{"_tag" => "Request", "tag" => "snapshot", "id" => id} ->
        push(owner, %{
          "_tag" => "Exit",
          "requestId" => id,
          "exit" => %{"_tag" => "Success", "value" => %{"threads" => []}}
        })

      %{
        "_tag" => "Request",
        "tag" => "orchestration.subscribeShell",
        "id" => id,
        "payload" => payload
      } ->
        snapshot = %{
          "kind" => "snapshot",
          "snapshot" => %{"snapshotSequence" => 12, "threads" => []}
        }

        marker =
          if payload["requestCompletionMarker"], do: [%{"kind" => "synchronized"}], else: []

        items =
          if payload["afterSequence"] == 12 do
            # On resume project enrichment can advertise a later high-water
            # than the replay that follows. The test drives subsequent chunks.
            [
              %{
                "kind" => "snapshot",
                "resolvedRepositoryIdentityRoots" => [],
                "snapshot" => %{"snapshotSequence" => 99, "threads" => []}
              }
            ]
          else
            [snapshot | marker]
          end

        push(owner, %{"_tag" => "Chunk", "requestId" => id, "values" => items})

      %{
        "_tag" => "Request",
        "tag" => "orchestration.subscribeThread",
        "payload" => %{"threadId" => "deleted"},
        "id" => id
      } ->
        push(owner, %{
          "_tag" => "Exit",
          "requestId" => id,
          "exit" => %{
            "_tag" => "Failure",
            "cause" => [%{"_tag" => "Fail", "error" => "private details"}]
          }
        })

      %{
        "tag" => "orchestration.subscribeThread",
        "payload" => %{"threadId" => "manual"},
        "id" => id
      } ->
        push(owner, %{
          "_tag" => "Chunk",
          "requestId" => id,
          "values" => [%{"kind" => "snapshot", "snapshotSequence" => 5}]
        })

      # Like the live server on a fresh thread subscription: the snapshot and the
      # `synchronized` completion marker (and here one event) arrive as separate
      # frames without waiting for an Ack.
      %{"_tag" => "Request", "tag" => "orchestration.subscribeThread", "id" => id} ->
        {:push,
         Enum.map(
           [
             [%{"kind" => "snapshot", "snapshotSequence" => 5}],
             [%{"kind" => "synchronized"}],
             [%{"type" => "thread.updated", "sequence" => 6}]
           ],
           &{:text, JSON.encode!(%{"_tag" => "Chunk", "requestId" => id, "values" => &1})}
         ), owner}

      %{"_tag" => "Request", "tag" => "watch", "id" => id} ->
        push(owner, %{"_tag" => "Chunk", "requestId" => id, "values" => [%{"kind" => "snapshot"}]})

      _ ->
        {:ok, owner}
    end
  end

  def handle_info(:disconnect, owner), do: {:stop, :normal, owner}

  def handle_info({:chunk, id, items}, owner),
    do: push(owner, %{"_tag" => "Chunk", "requestId" => id, "values" => items})

  def handle_info({:finish, id}, owner),
    do:
      push(owner, %{
        "_tag" => "Exit",
        "requestId" => id,
        "exit" => %{"_tag" => "Success", "value" => nil}
      })

  defp push(owner, frame), do: {:push, {:text, JSON.encode!(frame)}, owner}
end

defmodule T3.ReaderFixture.Plug do
  @behaviour Plug
  import Plug.Conn
  def init(opts), do: opts

  def call(%{request_path: "/denied"} = conn, _opts), do: send_resp(conn, 401, "private")

  def call(conn, opts) do
    conn |> upgrade_adapter(:websocket, {T3.ReaderFixture.Socket, opts[:owner], []}) |> halt()
  end
end

defmodule T3.RPC.ReaderTest do
  use ExUnit.Case, async: true

  setup do
    server =
      start_supervised!(
        {Bandit,
         plug: {T3.ReaderFixture.Plug, owner: self()},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{url: "ws://127.0.0.1:#{port}/ws"}
  end

  defp opts(url, owner, callback \\ nil) do
    [
      connect: fn ->
        send(owner, :credential_requested)
        {:ok, [url: url, token: "private-reader-token"]}
      end,
      streams: [%{key: :shell, method: "watch", catch_up: {"snapshot", %{}}}],
      on_event:
        callback ||
          fn event ->
            send(owner, {:reader_event, event})
            :ok
          end,
      min_backoff: 20,
      max_backoff: 80,
      jitter: 0
    ]
  end

  defp forward_events do
    owner = self()

    fn event ->
      send(owner, {:stream, event})
      :ok
    end
  end

  defp track_timing do
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:t3, :rpc, :reader, :timing],
        &T3.TelemetryTestHandler.timing/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(ref) end)
  end

  test "times credential delay, connection, setup and the first accepted replay marker", %{
    url: url
  } do
    track_timing()
    owner = self()

    spec =
      T3.Shell.subscription_spec(
        connect: fn ->
          Process.sleep(12)
          {:ok, [url: url, token: "private"]}
        end,
        on_event: fn
          {:chunk, _, [%{"kind" => "synchronized"}]} ->
            send(owner, :marker)

            receive do
              :accept -> :ok
            end

          _ ->
            :ok
        end,
        key: "private",
        resume: true,
        load_cursor: fn _ -> 12 end
      )

    reader = start_supervised!(spec)

    assert_receive {:reader_wire, socket, %{"id" => id, "payload" => %{"afterSequence" => 12}}},
                   1000

    assert_receive {:reader_wire, ^socket, %{"_tag" => "Ack", "requestId" => ^id}}

    for {stage, stream} <- [credentials: :connection, connect: :connection, establish: :shell] do
      assert_receive {:timing, ^reader, %{duration: duration}, meta}
      assert meta == %{stage: stage, stream: stream, outcome: :ok}

      if stage == :credentials,
        do: assert(System.convert_time_unit(duration, :native, :millisecond) >= 10)
    end

    for attempt <- 1..2 do
      send(socket, {:chunk, id, [%{"kind" => "synchronized"}]})
      assert_receive :marker
      refute_received {:timing, ^reader, _, _}
      send(reader, :accept)
      assert_receive {:reader_wire, ^socket, %{"_tag" => "Ack"}}

      if attempt == 1 do
        assert_receive {:timing, ^reader, _, %{stage: :synchronize, stream: :shell, outcome: :ok}}
      end
    end

    refute_receive {:timing, ^reader, _, _}
  end

  test "thread synchronization timing restarts after a disconnect before the marker", %{url: url} do
    track_timing()

    reader =
      start_supervised!(
        T3.Thread.subscription_spec("manual",
          connect: fn -> {:ok, [url: url]} end,
          on_event: forward_events(),
          min_backoff: 5
        )
      )

    assert_receive {:reader_wire, first, %{"_tag" => "Ack"}}
    send(first, :disconnect)

    assert_receive {:timing, ^reader, %{duration: elapsed},
                    %{stage: :synchronize, stream: :thread, outcome: :error}}

    assert elapsed >= 0
    assert_receive {:reader_wire, second, %{"_tag" => "Ack", "requestId" => id}}
    assert second != first
    send(second, {:chunk, id, [%{"kind" => "synchronized"}]})
    assert_receive {:reader_wire, ^second, %{"_tag" => "Ack", "requestId" => ^id}}

    assert_receive {:timing, ^reader, %{duration: _},
                    %{stage: :synchronize, stream: :thread, outcome: :ok}}

    refute_received {:timing, ^reader, _, %{stage: :synchronize}}
  end

  test "lifecycle facts follow real reader admission, busy redelivery and exhausted retries", %{
    url: url
  } do
    alias T3.RPC.Subscription
    owner = self()

    spec =
      T3.Shell.subscription_spec(
        connect: fn -> {:ok, [url: url]} end,
        max_reconnects: 0,
        on_event: fn
          {:chunk, :shell, data} ->
            send(owner, {:offer, data})
            if Process.put(:offered, true), do: :ok, else: {:error, :busy}

          {:status, _} = event ->
            send(owner, event)
            :ok
        end
      )

    start_supervised!(spec)
    assert_receive {:status, :connected} = connected
    {state, []} = Subscription.step(Subscription.new(stream: :shell), {0, connected})
    assert_receive {:offer, data}
    assert {^state, [:drain]} = Subscription.step(state, {0, :full})
    assert_receive {:offer, ^data}
    {state, [{:apply, ticket}]} = Subscription.step(state, {0, {:admitted, data}})
    assert_receive {:reader_wire, socket, %{"_tag" => "Ack"}}
    {state, []} = Subscription.step(state, {0, {:applied, ticket}})
    assert Subscription.ready?(state)
    send(socket, :disconnect)
    assert_receive {:status, {:stopped, _}} = stop
    {state, []} = Subscription.step(state, {0, stop})
    refute Subscription.ready?(state)
    assert state.baseline?
  end

  test "a failed ACK preserves applied work through enrichment and replay", %{url: url} do
    alias T3.RPC.Subscription, as: Sub
    owner = self()
    ref = make_ref()
    event = [:t3, :rpc, :reader, :status]
    :ok = :telemetry.attach(ref, event, &T3.TelemetryTestHandler.handle/4, owner)
    on_exit(fn -> :telemetry.detach(ref) end)

    update = %{"kind" => "thread.updated", "thread" => %{"id" => "t", "status" => "running"}}

    callback = fn data ->
      send(owner, {:stream, data})

      if data == {:chunk, :shell, [update]} do
        receive do
          ^ref -> :ok
        after
          5_000 -> raise "expected the test to close the connection during admission"
        end
      end

      :ok
    end

    reader =
      start_supervised!(
        T3.Shell.subscription_spec(
          connect: fn -> {:ok, [url: url]} end,
          on_event: callback,
          resume: true,
          min_backoff: 5
        )
      )

    consume = fn state, shell ->
      assert_receive {:stream, {:chunk, :shell, values}}
      g = state.generation
      {state, [{:apply, ticket}]} = Sub.step(state, {g, {:admitted, values}})
      shell = T3.Shell.apply(shell, values)
      {state, []} = Sub.step(state, {g, {:applied, ticket}})
      {state, shell}
    end

    assert_receive {:stream, {:status, :connected} = connected}
    {state, []} = Sub.step(Sub.new(stream: :shell), {0, connected})
    {state, shell} = consume.(state, T3.Shell.new())
    assert Sub.ready?(state) and state.applied_sequence == 12
    assert_receive {:reader_wire, first, %{"_tag" => "Ack", "requestId" => id}}
    rpc = :sys.get_state(reader).rpc
    send(first, {:chunk, id, [update]})
    {state, shell} = consume.(state, shell)
    assert :ok = T3.RPC.close(rpc)
    send(reader, ref)
    assert_receive {:stream, {:status, :disconnected} = disconnected}
    assert_receive {:telemetry_event, ^event, _, %{stage: :ack, reason: :closed}}
    {state, []} = Sub.step(state, {0, disconnected})
    assert state.baseline? and not Sub.ready?(state)
    refute_received {:reader_wire, ^first, %{"_tag" => "Ack"}}

    {state, []} = Sub.step(state, {:begin, 1})
    assert_receive {:stream, ^connected}
    {state, []} = Sub.step(state, {1, connected})

    assert_receive {:reader_wire, second,
                    %{"payload" => %{"afterSequence" => 12}, "id" => resumed}}

    {state, shell} = consume.(state, T3.Shell.apply(shell, connected))
    refute Sub.ready?(state) or state.snapshot_received?

    delta = %{
      "kind" => "thread.updated",
      "sequence" => 13,
      "thread" => %{"id" => "t", "title" => "new"}
    }

    send(second, {:chunk, resumed, [delta, %{"kind" => "synchronized"}]})
    {state, shell} = consume.(state, shell)
    assert Sub.ready?(state) and not state.snapshot_received?
    assert state.applied_sequence == 13
    assert %{"title" => "new", "status" => "running"} = shell.threads["t"]
    assert T3.RPC.Reader.cursors(reader) == %{shell: 13}
  end

  test "reports failed connections without the endpoint or reason", %{url: url} do
    track_timing()

    spec =
      T3.Shell.subscription_spec(
        connect: fn -> {:ok, [url: String.replace(url, "/ws", "/denied"), token: "private"]} end,
        on_event: forward_events(),
        max_reconnects: 0
      )

    reader = start_supervised!(spec)
    assert_receive {:timing, ^reader, _, %{stage: :connect} = metadata}
    assert metadata == %{stage: :connect, stream: :connection, outcome: :error}
  end

  test "readers reject native writes on every automatic replay path", %{url: url} do
    for method <- ~w(orchestration.launchThread orchestration.dispatchCommand
                     orchestration.forceStopThread orchestration.stopWorkflow),
        path <- [
          [streams: [%{key: :bad, method: method}]],
          [streams: [%{key: :bad, method: "watch", catch_up: {method, %{}}}]],
          [health_check: {method, %{}}]
        ] do
      config = Keyword.merge(opts(url, self()), path)
      assert {:error, %T3.Error{kind: :configuration}} = GenServer.start(T3.RPC.Reader, config)
    end

    refute_received :credential_requested
  end

  test "shell readers request a fresh snapshot on every connection and ACK after delivery", %{
    url: url
  } do
    owner = self()

    spec =
      T3.Shell.subscription_spec(
        connect: fn -> {:ok, [url: url]} end,
        on_event: fn
          {:chunk, :shell, values} ->
            send(owner, {:accept, self(), values})

            receive do
              :accepted -> :ok
            end

          {:status, _} ->
            :ok
        end,
        max_reconnects: :infinity,
        min_backoff: 5
      )

    reader = start_supervised!(spec)

    for attempt <- 1..2 do
      assert_receive {:reader_socket, socket}

      assert_receive {:reader_wire, ^socket,
                      %{"tag" => "orchestration.subscribeShell", "payload" => payload}}

      assert payload == %{"requestCompletionMarker" => true}

      assert_receive {:accept, ^reader,
                      [
                        %{"kind" => "snapshot", "snapshot" => %{"threads" => []}},
                        %{"kind" => "synchronized"}
                      ]}

      refute_received {:reader_wire, ^socket, %{"_tag" => "Ack"}}
      send(reader, :accepted)
      assert_receive {:reader_wire, ^socket, %{"_tag" => "Ack"}}
      assert T3.RPC.Reader.cursors(reader) == %{}
      if attempt == 1, do: send(socket, :disconnect)
    end

    assert :ok = stop_supervised(T3.Shell)
  end

  test "a catalog fed reader callbacks is current before the ACK and retains rows across replay",
       %{url: url} do
    cache = start_supervised!({Agent, &T3.Shell.new/0})

    start_supervised!(
      T3.Shell.subscription_spec(
        connect: fn -> {:ok, [url: url]} end,
        on_event: fn event -> Agent.update(cache, &T3.Shell.apply(&1, event)) end,
        resume: true,
        min_backoff: 5
      )
    )

    assert_receive {:reader_socket, first}
    assert_receive {:reader_wire, ^first, %{"tag" => "orchestration.subscribeShell", "id" => id}}
    assert_receive {:reader_wire, ^first, %{"_tag" => "Ack"}}
    assert %{snapshot_received?: true, synchronized?: true} = Agent.get(cache, & &1)
    # A payload without a cursor stays in the view but does not advance its checkpoint.
    send(
      first,
      {:chunk, id,
       [%{"kind" => "thread.updated", "thread" => %{"id" => "t", "status" => "running"}}]}
    )

    assert_receive {:reader_wire, ^first, %{"_tag" => "Ack"}}
    send(first, :disconnect)

    assert_receive {:reader_socket, second}
    assert_receive {:reader_wire, ^second, %{"payload" => %{"afterSequence" => 12}, "id" => id}}
    assert_receive {:reader_wire, ^second, %{"_tag" => "Ack"}}

    assert %{snapshot_received?: false, synchronized?: false, sequence: 12} =
             Agent.get(cache, & &1)

    send(
      second,
      {:chunk, id,
       [
         %{
           "kind" => "thread.updated",
           "sequence" => 15,
           "thread" => %{"id" => "t", "title" => "Caught up"}
         },
         %{"kind" => "synchronized"}
       ]}
    )

    assert_receive {:reader_wire, ^second, %{"_tag" => "Ack"}}

    assert %{
             snapshot_received?: false,
             synchronized?: true,
             sequence: 15,
             threads: %{"t" => %{"status" => "running", "title" => "Caught up"}}
           } = Agent.get(cache, & &1)
  end

  test "opt-in shell resume retains the catalog through enrichment and checkpoints only replay",
       %{url: url} do
    owner = self()

    reader =
      start_supervised!(
        T3.Shell.subscription_spec(
          connect: fn -> {:ok, [url: url]} end,
          on_event: forward_events(),
          resume: true,
          load_cursor: fn :shell -> 12 end,
          save_cursor: fn :shell, seq ->
            send(owner, {:saved, seq})
            :ok
          end,
          min_backoff: 5
        )
      )

    rows = T3.Board.apply(%{}, %{"threads" => [%{"id" => "t", "status" => "running"}]}, host: :h)

    # Lose the first connection after enrichment alone, before replay.
    {first, _} = assert_enrichment(reader, rows)
    send(first, :disconnect)
    assert_receive {:stream, {:status, :disconnected}}
    {second, id} = assert_enrichment(reader, rows)

    delta = %{
      "kind" => "thread.updated",
      "sequence" => 13,
      "thread" => %{"id" => "t", "title" => "New"}
    }

    send(second, {:chunk, id, [delta]})
    send(second, {:chunk, id, [%{"kind" => "synchronized"}]})
    assert_receive {:stream, {:chunk, :shell, [^delta]}}
    assert_receive {:saved, 13}
    assert_receive {:stream, {:chunk, :shell, [%{"kind" => "synchronized"}]}}
    assert %{title: "New", state: "running"} = T3.Board.apply(rows, delta, host: :h)[{:h, "t"}]
    assert T3.RPC.Reader.cursors(reader) == %{shell: 13}
    refute_received {:saved, _}
  end

  defp assert_enrichment(reader, rows) do
    assert_receive {:reader_socket, socket}

    assert_receive {:reader_wire, ^socket,
                    %{"tag" => "orchestration.subscribeShell", "id" => id, "payload" => payload}}

    assert payload == %{"afterSequence" => 12, "requestCompletionMarker" => true}

    assert_receive {:stream,
                    {:chunk, :shell, [%{"resolvedRepositoryIdentityRoots" => _} = enrichment]}}

    assert T3.Board.apply(rows, enrichment, host: :h) == rows
    assert T3.RPC.Reader.cursors(reader) == %{shell: 12}
    refute_received {:saved, _}
    {socket, id}
  end

  test "a second shell can use a different child ID and key", %{url: url} do
    opts = [connect: fn -> {:ok, [url: url]} end, on_event: forward_events()]
    first = start_supervised!(T3.Shell.subscription_spec(opts))
    assert_receive {:stream, {:chunk, :shell, _}}

    second =
      start_supervised!(T3.Shell.subscription_spec([id: :east, key: {:shell, :east}] ++ opts))

    assert_receive {:stream, {:chunk, {:shell, :east}, _}}
    assert :ok = stop_supervised(:east)
    refute Process.alive?(second)
    assert T3.RPC.Reader.status(first) == :connected
  end

  test "an interrupted shell stops normally after exhausting its retry budget", %{url: url} do
    owner = self()

    spec =
      T3.Shell.subscription_spec(
        connect: fn ->
          send(owner, {:connecting, self()})

          receive do
            :online -> {:ok, [url: url]}
            :offline -> {:error, :closed}
          end
        end,
        on_event: forward_events(),
        min_backoff: 1,
        max_reconnects: 1
      )

    reader = start_supervised!(spec)
    ref = Process.monitor(reader)
    assert_receive {:connecting, ^reader}
    send(reader, :online)
    assert_receive {:reader_socket, socket}
    assert_receive {:reader_wire, ^socket, %{"_tag" => "Ack"}}
    send(socket, :disconnect)
    assert_receive {:stream, {:status, :disconnected}}
    assert_receive {:connecting, ^reader}
    send(reader, :offline)
    assert_receive {:stream, {:status, {:stopped, %{stage: :credentials}}}}
    assert_receive {:DOWN, ^ref, :process, ^reader, :normal}
    refute_receive {:connecting, _}, 100
  end

  test "shell specs require callbacks and keep control of the stream and cursor" do
    connect = fn -> flunk("invalid options must not connect") end
    opts = [connect: connect, on_event: forward_events()]
    assert_raise ArgumentError, fn -> T3.Shell.subscription_spec(connect: connect) end
    assert_raise ArgumentError, fn -> T3.Shell.subscription_spec(on_event: forward_events()) end

    for extra <- [
          [streams: []],
          [resume: :invalid],
          [load_cursor: fn _ -> 12 end],
          [save_cursor: fn _, _ -> :ok end],
          [health_check: {"orchestration.dispatchCommand", %{}}]
        ] do
      assert_raise ArgumentError, fn -> T3.Shell.subscription_spec(opts ++ extra) end
    end
  end

  test "the original chunk advances the cursor even when compaction drops the last sequence", %{
    url: url
  } do
    owner = self()

    reader =
      start_supervised!(
        T3.Thread.subscription_spec("t",
          connect: fn -> {:ok, [url: url]} end,
          on_event: fn
            {:chunk, "t", [%{"sequence" => 7} | _] = values} ->
              {:ok, buffer} = T3.Board.Buffer.put(T3.Board.Buffer.new(max_items: 1), values)
              send(owner, {:admit, T3.Board.Buffer.values(buffer)})

              receive do
                :consumed -> :ok
              end

            _ ->
              :ok
          end,
          save_cursor: fn "t", seq ->
            send(owner, {:saved, seq})
            :ok
          end
        )
      )

    assert_receive {:reader_wire, socket, %{"_tag" => "Request", "id" => id}}

    for _ <- 1..3,
        do: assert_receive({:reader_wire, ^socket, %{"_tag" => "Ack", "requestId" => ^id}})

    edits =
      for {seq, text, updated} <- [{7, "newer", "10:02"}, {8, "older", "10:01"}] do
        %{
          "kind" => "event",
          "sequence" => seq,
          "event" => %{
            "type" => "message.updated",
            "threadId" => "t",
            "payload" => %{
              "id" => "m",
              "role" => "assistant",
              "text" => text,
              "createdAt" => "2026-01-01T10:00:00Z",
              "updatedAt" => "2026-01-01T#{updated}:00Z"
            }
          }
        }
      end

    send(socket, {:chunk, id, edits})
    assert_receive {:admit, [%{"sequence" => 7}]}
    refute_received {:saved, 8}
    refute_received {:reader_wire, ^socket, %{"_tag" => "Ack"}}
    send(reader, :consumed)
    assert_receive {:saved, 8}
    assert_receive {:reader_wire, ^socket, %{"_tag" => "Ack", "requestId" => ^id}}
    assert T3.RPC.Reader.cursors(reader) == %{"t" => 8}
  end

  test "a supervisor can follow a thread by ID and resume after disconnect", %{url: url} do
    id = "board-thread"

    spec =
      T3.Thread.subscription_spec(id,
        connect: fn -> {:ok, [url: url]} end,
        on_event: forward_events(),
        max_reconnects: 5,
        min_backoff: 10
      )

    reader = start_supervised!(spec)
    assert_thread_resumes(reader, id)
    assert :ok = stop_supervised({T3.Thread, id})
  end

  test "a linked subscription by ID reports retry exhaustion to the application", %{url: url} do
    assert {:ok, reader} =
             T3.subscribe("deleted",
               connect: fn -> {:ok, [url: url]} end,
               on_event: forward_events(),
               max_reconnects: 0
             )

    assert_receive {:stream, {:status, {:stopped, %{stage: :stream, reason: :rpc}}}}
    refute_received {:stream, {:status, :disconnected}}
    assert :ok = T3.unsubscribe(reader)
  end

  test "linked readers keep retrying with :infinity and use the custom key for cursors", %{
    url: url
  } do
    owner = self()
    key = {:thread, "board-thread"}

    connect = fn ->
      send(owner, {:connect, self()})

      receive do
        :offline -> {:error, :unavailable}
        :online -> {:ok, [url: url]}
      end
    end

    {:ok, reader} =
      T3.subscribe("board-thread",
        key: key,
        connect: connect,
        on_event: forward_events(),
        load_cursor: fn ^key -> 4 end,
        save_cursor: fn saved_key, seq ->
          send(owner, {:saved, saved_key, seq})
          :ok
        end,
        min_backoff: 1,
        max_backoff: 1,
        max_reconnects: :infinity
      )

    for _ <- 1..6 do
      assert_receive {:connect, ^reader}
      send(reader, :offline)
      assert_receive {:stream, {:status, :disconnected}}
    end

    assert_receive {:connect, ^reader}
    send(reader, :online)

    assert_receive {:reader_wire, _,
                    %{"tag" => "orchestration.subscribeThread", "payload" => payload}}

    assert payload == %{
             "threadId" => "board-thread",
             "afterSequence" => 4,
             "requestCompletionMarker" => true
           }

    assert_receive {:stream, {:chunk, ^key, [%{"kind" => "synchronized"}]}}
    assert_receive {:stream, {:chunk, ^key, [%{"sequence" => 6}]}}
    assert_receive {:saved, ^key, 6}
    assert T3.RPC.Reader.cursors(reader) == %{key => 6}
    assert :ok = T3.unsubscribe(reader)
  end

  test "child IDs isolate readers for the same thread on different hosts", %{url: url} do
    id = "shared"
    opts = [connect: fn -> {:ok, [url: url]} end, on_event: forward_events()]
    first = start_supervised!(T3.Thread.subscription_spec(id, opts))
    assert_receive {:stream, {:chunk, ^id, [%{"sequence" => 6}]}}

    key = {:east, id}

    second =
      start_supervised!(
        T3.Thread.subscription_spec(id, [id: {:reader, :east, id}, key: key] ++ opts)
      )

    assert_receive {:stream, {:chunk, ^key, [%{"sequence" => 6}]}}
    assert :ok = stop_supervised({:reader, :east, id})
    refute Process.alive?(second)

    # An existing project-scoped child can coexist with the ID-only child.
    start_supervised!(T3.Thread.subscription_spec(thread(id), opts))
    assert_receive {:stream, {:chunk, ^id, [%{"sequence" => 6}]}}
    assert :ok = stop_supervised({T3.Thread, "project-1", id})
    assert T3.RPC.Reader.cursors(first) == %{id => 6}
    assert :ok = stop_supervised({T3.Thread, id})
  end

  test "a dynamically supervised thread reader exits normally after its final retry", %{url: url} do
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    spec =
      T3.Thread.subscription_spec("deleted",
        connect: fn -> {:ok, [url: url]} end,
        on_event: forward_events(),
        min_backoff: 20,
        max_reconnects: 1
      )

    {:ok, reader} = DynamicSupervisor.start_child(supervisor, spec)
    ref = Process.monitor(reader)
    assert_receive {:reader_socket, _}
    assert_receive {:stream, {:status, :disconnected}}
    assert_receive {:reader_socket, _}
    assert_receive {:stream, {:status, {:stopped, %{stage: :stream, reason: :rpc}}}}
    assert_receive {:DOWN, ^ref, :process, ^reader, :normal}
    refute_receive {:reader_socket, _}, 100
  end

  test "a run handle resumes its thread subscription using the project callbacks", %{url: url} do
    project =
      T3.project(T3.new(url: "http://localhost/mcp"), "project-1",
        connect: fn -> {:ok, [url: url, token: "secret-ticket"]} end,
        on_event: forward_events()
      )

    thread = T3.thread(project, "thread-1", "run-1")
    assert {:ok, reader} = T3.subscribe(thread)
    replacement = assert_thread_resumes(reader, thread.thread_id)

    monitor = Process.monitor(replacement)
    assert :ok = T3.unsubscribe(reader)
    assert_receive {:DOWN, ^monitor, :process, ^replacement, _}
    assert :ok = T3.unsubscribe(reader)
  end

  defp assert_thread_resumes(reader, id) do
    assert_receive {:reader_socket, socket}

    assert_receive {:reader_wire, ^socket,
                    %{"tag" => "orchestration.subscribeThread", "payload" => payload}}

    assert payload == %{"threadId" => id, "requestCompletionMarker" => true}
    assert_receive {:stream, {:chunk, ^id, [%{"kind" => "snapshot"}]}}
    assert_receive {:stream, {:chunk, ^id, [%{"kind" => "synchronized"}]}}
    assert_receive {:stream, {:chunk, ^id, [%{"sequence" => 6}]}}
    assert T3.RPC.Reader.cursors(reader) == %{id => 6}

    send(socket, :disconnect)
    assert_receive {:stream, {:status, :disconnected}}
    assert_receive {:reader_socket, replacement}

    assert_receive {:reader_wire, ^replacement,
                    %{"tag" => "orchestration.subscribeThread", "payload" => resumed}}

    assert resumed == Map.put(payload, "afterSequence", 6)
    refute_received {:reader_wire, _, %{"_tag" => "Request"}}
    replacement
  end

  defp thread(id \\ "thread-1") do
    project = T3.project(T3.new(url: "http://localhost/mcp"), "project-1")
    T3.thread(project, id, "run-1")
  end

  test "a supervised subscription reloads its cursor and keeps its name on restart", %{url: url} do
    owner = self()
    store = start_supervised!({Agent, fn -> %{} end})
    name = __MODULE__.TrackedThread

    key = {:thread, "thread-1"}

    subscription =
      T3.Thread.subscription_spec(thread(),
        key: key,
        name: name,
        connect: fn -> {:ok, [url: url]} end,
        on_event: fn _ -> :ok end,
        load_cursor: fn key -> Agent.get(store, &Map.get(&1, key)) end,
        save_cursor: fn key, seq ->
          Agent.update(store, &Map.put(&1, key, seq))
          send(owner, {:saved, key, seq})
          :ok
        end,
        health_check: {"probe", %{}},
        health_interval: 25,
        health_timeout: 2_000,
        consumer_retry_interval: 10
      )

    reader = start_supervised!(subscription)
    assert_receive {:saved, ^key, 6}
    assert_receive {:reader_wire, _, %{"tag" => "probe"}}
    Process.exit(reader, :kill)

    assert_receive {:reader_wire, _,
                    %{
                      "tag" => "orchestration.subscribeThread",
                      "payload" => %{"threadId" => "thread-1", "afterSequence" => 6}
                    }}

    assert T3.RPC.Reader.cursors(name) == %{key => 6}
    assert :ok = T3.unsubscribe(name)
    assert :ok = T3.unsubscribe(name)
  end

  test "the thread API owns the stream and rejects unknown reader options" do
    assert_raise ArgumentError, fn -> T3.subscribe(thread(), streams: []) end
    assert_raise ArgumentError, fn -> T3.subscribe("id", id: :only_for_specs) end

    assert_raise ArgumentError, fn ->
      T3.Thread.subscription_spec("id", catch_up: {"anything", %{}})
    end

    assert_raise ArgumentError, fn -> T3.Thread.subscription_spec(thread(), max_retry: 2) end
  end

  test "thread commands cannot be replayed as health probes" do
    for method <- ~w(orchestration.launchThread orchestration.dispatchCommand) do
      opts = [
        connect: fn -> flunk("must not connect") end,
        on_event: forward_events(),
        health_check: {method, %{}}
      ]

      assert_raise ArgumentError, ~r/read-only/, fn ->
        T3.Thread.subscription_spec("thread-1", opts)
      end

      assert_raise ArgumentError, ~r/read-only/, fn -> T3.subscribe(thread(), opts) end
    end
  end

  test "repeated stream rejection stops a supervised reader with a sanitized reason", %{url: url} do
    owner = self()

    spec =
      T3.Thread.subscription_spec(thread("deleted"),
        connect: fn -> {:ok, [url: url]} end,
        on_event: fn event ->
          send(owner, {:observed, event})
          :ok
        end,
        min_backoff: 20,
        max_backoff: 20,
        jitter: 0
      )

    reader = start_supervised!(spec)
    ref = Process.monitor(reader)

    for _ <- 1..5 do
      assert_receive {:reader_socket, _}
      assert_receive {:observed, {:status, :disconnected}}
    end

    assert_receive {:reader_socket, _}
    assert_receive {:observed, {:status, {:stopped, reason}}}
    assert reason == %{stage: :stream, reason: :rpc}
    assert_receive {:DOWN, ^ref, :process, ^reader, :normal}
    refute_receive {:reader_socket, _}, 100
  end

  test "a supervised reader with retries disabled stops on the first failure", %{url: url} do
    id = {__MODULE__, make_ref()}
    event = [:t3, :rpc, :reader, :status]
    :ok = :telemetry.attach(id, event, &T3.TelemetryTestHandler.handle/4, self())
    on_exit(fn -> :telemetry.detach(id) end)

    connect = fn -> {:error, %T3.Error{kind: :timeout, message: "secret"}} end
    options = Keyword.merge(opts(url, self()), connect: connect, max_reconnects: 0)
    start_supervised!({T3.RPC.Reader, options})

    assert_receive {:reader_event, {:status, {:stopped, failure}}}
    assert failure == %{stage: :credentials, reason: :timeout}
    assert_receive {:telemetry_event, ^event, measurements, %{status: :stopped} = metadata}
    assert metadata == Map.put(failure, :status, :stopped)
    refute Map.has_key?(measurements, :delay_ms)
    refute_receive {:reader_event, _}, 100
  end

  test "an acknowledged chunk restores the reconnect budget", %{url: url} do
    {:ok, reader} =
      T3.subscribe(thread(),
        connect: fn -> {:ok, [url: url]} end,
        on_event: fn _ -> :ok end,
        max_reconnects: 1,
        min_backoff: 10,
        max_backoff: 10
      )

    for _ <- 1..2 do
      assert_receive {:reader_socket, socket}
      assert_receive {:reader_wire, ^socket, %{"_tag" => "Ack"}}
      send(socket, :disconnect)
    end

    assert_receive {:reader_socket, last}
    assert_receive {:reader_wire, ^last, %{"_tag" => "Ack"}}
    assert :ok = T3.unsubscribe(reader)
  end

  test "unsubscribe during backoff cancels the scheduled reconnect" do
    owner = self()

    {:ok, reader} =
      T3.subscribe(thread(),
        connect: fn ->
          send(owner, :attempt)
          {:error, :unavailable}
        end,
        on_event: fn event ->
          send(owner, event)
          :ok
        end,
        min_backoff: 100,
        max_backoff: 100,
        max_reconnects: :infinity
      )

    assert_receive :attempt
    assert_receive {:status, :disconnected}
    assert :ok = T3.unsubscribe(reader)
    refute_receive :attempt, 150
  end

  test "a blocked connection provider cannot hang unsubscribe" do
    owner = self()

    {:ok, reader} =
      T3.subscribe(thread(),
        connect: fn ->
          send(owner, :connecting)

          receive do
            :release -> {:error, :unavailable}
          end
        end,
        on_event: fn _ -> :ok end
      )

    ref = Process.monitor(reader)
    assert_receive :connecting
    assert {:error, %T3.Error{kind: :timeout}} = T3.unsubscribe(reader, 25)
    send(reader, :release)
    assert_receive {:DOWN, ^ref, :process, ^reader, :normal}
  end

  test "a reader exiting during unsubscribe does not take the caller down", %{url: url} do
    owner = self()

    {:ok, reader} =
      T3.subscribe(thread(),
        connect: fn -> {:ok, [url: url]} end,
        on_event: fn
          {:chunk, _, _} ->
            send(owner, :consuming)

            receive do
              {:system, _, {:terminate, :normal}} -> exit(:shutdown)
            end

          _ ->
            :ok
        end
      )

    assert_receive :consuming
    assert {:error, %T3.Error{kind: :closed}} = T3.unsubscribe(reader)
    assert :ok = T3.unsubscribe(reader)
  end

  test "reconnect telemetry identifies the failing stage without disclosing provider data", %{
    url: url
  } do
    id = {__MODULE__, make_ref()}
    event = [:t3, :rpc, :reader, :status]
    :ok = :telemetry.attach(id, event, &T3.TelemetryTestHandler.handle/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
    connect = fn -> {:error, %T3.Error{kind: :timeout, message: "secret", details: "secret"}} end
    start_supervised!({T3.RPC.Reader, Keyword.put(opts(url, self()), :connect, connect)})
    assert_receive {:telemetry_event, ^event, %{delay_ms: 20}, %{stage: :credentials} = metadata}
    assert metadata == %{status: :reconnecting, stage: :credentials, reason: :timeout}
  end

  test "disconnect re-fetches credentials, catches up and re-subscribes", %{url: url} do
    telemetry_id = {__MODULE__, self(), make_ref()}

    :ok =
      :telemetry.attach(
        telemetry_id,
        [:t3, :rpc, :reader, :status],
        &T3.TelemetryTestHandler.handle/4,
        self()
      )

    reader = start_supervised!({T3.RPC.Reader, opts(url, self())})
    assert_receive :credential_requested
    assert_receive {:reader_socket, socket}
    assert_receive {:reader_event, {:snapshot, :shell, %{"threads" => []}}}
    assert_receive {:reader_event, {:status, :connected}}
    assert_receive {:telemetry_event, [:t3, :rpc, :reader, :status], _, %{status: :connected}}
    assert_receive {:reader_event, {:chunk, :shell, [_]}}
    assert_receive {:reader_wire, ^socket, %{"_tag" => "Ack"}}
    refute inspect(:sys.get_status(reader)) =~ "private-reader-token"
    send(socket, :disconnect)
    assert_receive {:reader_event, {:status, :disconnected}}
    assert_receive {:telemetry_event, [:t3, :rpc, :reader, :status], _, %{status: :reconnecting}}
    assert_receive :credential_requested
    assert_receive {:reader_socket, replacement}
    refute replacement == socket
    assert_receive {:reader_event, {:snapshot, :shell, %{"threads" => []}}}
    assert_receive {:reader_event, {:chunk, :shell, [_]}}
    assert_receive {:reader_wire, ^replacement, %{"_tag" => "Ack"}}
    assert T3.RPC.Reader.status(reader) == :connected
    :telemetry.detach(telemetry_id)
  end

  test "ACK waits for consumption and completion re-subscribes", %{url: url} do
    owner = self()

    callback = fn
      {:chunk, _, _} = event ->
        send(owner, {:consume, self(), event})

        receive do
          :consumed -> :ok
        end

      event ->
        send(owner, {:reader_event, event})
        :ok
    end

    start_supervised!({T3.RPC.Reader, opts(url, owner, callback)})
    assert_receive {:reader_socket, socket}
    assert_receive {:reader_wire, ^socket, %{"tag" => "watch", "id" => id}}
    assert_receive {:consume, reader, _}
    refute_receive {:reader_wire, ^socket, %{"_tag" => "Ack"}}, 30
    send(reader, :consumed)
    assert_receive {:reader_wire, ^socket, %{"_tag" => "Ack", "requestId" => ^id}}
    send(socket, {:finish, id})
    assert_receive {:reader_event, {:status, :disconnected}}
    assert_receive {:reader_socket, replacement}
    assert_receive {:consume, ^reader, _}
    send(reader, :consumed)
    assert_receive {:reader_wire, ^replacement, %{"_tag" => "Ack"}}
  end

  test "failed credential provider retries without dying", %{url: url} do
    owner = self()
    attempts = start_supervised!({Agent, fn -> 0 end})

    connect = fn ->
      count = Agent.get_and_update(attempts, &{&1, &1 + 1})
      send(owner, {:attempt, count})
      if count < 2, do: {:error, :temporarily_unavailable}, else: {:ok, [url: url]}
    end

    start_supervised!({T3.RPC.Reader, Keyword.put(opts(url, owner), :connect, connect)})
    assert_receive {:attempt, 0}
    assert_receive {:attempt, 1}
    assert_receive {:attempt, 2}
    assert_receive {:reader_event, {:chunk, :shell, [_]}}
  end

  test "a stalled health read reconnects an otherwise open socket", %{url: url} do
    options =
      opts(url, self()) ++
        [health_check: {"silent-health", %{}}, health_interval: 20, health_timeout: 20]

    start_supervised!({T3.RPC.Reader, options})
    assert_receive {:reader_socket, socket}
    assert_receive {:reader_event, {:chunk, :shell, [_]}}
    assert_receive {:reader_wire, ^socket, %{"tag" => "silent-health"}}
    assert_receive {:reader_event, {:status, :disconnected}}
    assert_receive {:reader_socket, replacement}
    refute replacement == socket
    assert_receive {:reader_event, {:chunk, :shell, [_]}}
  end

  test "commits consumed cursors and resumes without advancing on failed admission", %{url: url} do
    owner = self()

    callbacks = fn
      {:chunk, _, _} ->
        send(owner, {:consuming, self()})

        receive do
          :consumed -> :ok
        end

      _ ->
        :ok
    end

    options =
      opts(url, owner, callbacks)
      |> Keyword.put(:streams, [
        %{
          key: :shell,
          method: "orchestration.subscribeShell",
          resume: true,
          payload: %{"requestCompletionMarker" => true, "omitOlderSettled" => false}
        }
      ])
      |> Keyword.put(:load_cursor, fn :shell -> 7 end)
      |> Keyword.put(:save_cursor, fn key, sequence ->
        send(owner, {:saved, key, sequence})
        :ok
      end)

    reader = start_supervised!({T3.RPC.Reader, options})
    assert_receive {:reader_socket, socket}

    assert_receive {:reader_wire, ^socket,
                    %{"tag" => "orchestration.subscribeShell", "payload" => payload}}

    assert payload == %{
             "afterSequence" => 7,
             "requestCompletionMarker" => true,
             "omitOlderSettled" => false
           }

    assert_receive {:consuming, ^reader}
    refute_receive {:saved, _, _}, 20
    send(reader, :consumed)
    assert_receive {:saved, :shell, 12}
    assert_receive {:reader_wire, ^socket, %{"_tag" => "Ack"}}
    assert T3.RPC.Reader.cursors(reader) == %{shell: 12}
    send(socket, :disconnect)
    assert_receive {:reader_socket, replacement}

    assert_receive {:reader_wire, ^replacement,
                    %{
                      "tag" => "orchestration.subscribeShell",
                      "payload" => %{"afterSequence" => 12}
                    }}

    assert_receive {:consuming, ^reader}
    send(reader, :consumed)
  end

  test "a full work queue defers ACK while the reader stays responsive", %{url: url} do
    owner = self()

    queue =
      start_supervised!(
        {T3.RPC.WorkQueue,
         owner: self(),
         capacity: 1,
         work: fn item ->
           send(owner, {:working, self(), item})

           receive do
             :finish -> :ok
           end
         end}
      )

    :ok = T3.RPC.WorkQueue.enqueue(queue, :preexisting)
    assert_receive {:working, first, :preexisting}

    callback = fn
      {:chunk, _, _} = event ->
        send(owner, :admission_attempt)
        T3.RPC.WorkQueue.enqueue(queue, event)

      _ ->
        :ok
    end

    options = opts(url, owner, callback) |> Keyword.put(:consumer_retry_interval, 10)
    reader = start_supervised!({T3.RPC.Reader, options})
    assert_receive {:reader_socket, socket}
    assert_receive :admission_attempt
    assert T3.RPC.Reader.status(reader) == :connected
    refute_receive {:reader_wire, ^socket, %{"_tag" => "Ack"}}, 20
    send(first, :finish)
    assert_receive {:working, second, {:chunk, :shell, [_]}}
    assert_receive {:reader_wire, ^socket, %{"_tag" => "Ack"}}
    send(second, :finish)
  end

  defp thread_options(url, owner, callback) do
    opts(url, owner, callback)
    |> Keyword.put(:streams, [
      %{
        key: :thread,
        method: "orchestration.subscribeThread",
        payload: %{"threadId" => "thread-1", "requestCompletionMarker" => true},
        resume: true
      }
    ])
    |> Keyword.put(:save_cursor, fn key, sequence ->
      send(owner, {:saved, key, sequence})
      :ok
    end)
  end

  test "a fresh subscription consumes back-to-back snapshot and completion marker", %{url: url} do
    reader = start_supervised!({T3.RPC.Reader, thread_options(url, self(), nil)})
    assert_receive {:reader_socket, socket}

    assert_receive {:reader_wire, ^socket,
                    %{"tag" => "orchestration.subscribeThread", "id" => id, "payload" => payload}}

    assert payload == %{"threadId" => "thread-1", "requestCompletionMarker" => true}

    assert_receive {:reader_event,
                    {:chunk, :thread, [%{"kind" => "snapshot", "snapshotSequence" => 5}]}}

    assert_receive {:saved, :thread, 5}
    assert_receive {:reader_event, {:chunk, :thread, [%{"kind" => "synchronized"}]}}
    assert_receive {:reader_event, {:chunk, :thread, [%{"sequence" => 6}]}}
    assert_receive {:saved, :thread, 6}

    for _ <- 1..3,
        do: assert_receive({:reader_wire, ^socket, %{"_tag" => "Ack", "requestId" => ^id}})

    refute_receive {:reader_event, {:status, :disconnected}}, 50
    assert T3.RPC.Reader.status(reader) == :connected
    assert T3.RPC.Reader.cursors(reader) == %{thread: 6}
  end

  test "a deferred chunk is not overtaken by chunks that arrive meanwhile", %{url: url} do
    owner = self()
    gate = start_supervised!({Agent, fn -> :closed end})

    callback = fn
      {:chunk, _, values} = event ->
        case Agent.get(gate, & &1) do
          :closed ->
            send(owner, {:deferred, values})
            {:error, :busy}

          :open ->
            send(owner, {:reader_event, event})
            :ok
        end

      event ->
        send(owner, {:reader_event, event})
        :ok
    end

    options = thread_options(url, owner, callback) |> Keyword.put(:consumer_retry_interval, 10)
    reader = start_supervised!({T3.RPC.Reader, options})
    assert_receive {:reader_socket, socket}
    assert_receive {:reader_wire, ^socket, %{"tag" => "orchestration.subscribeThread"}}

    # The snapshot is retried while the marker and the event are already queued
    # in the RPC client. Neither may be offered nor advance the cursor yet.
    assert_receive {:deferred, [%{"kind" => "snapshot"}]}
    assert_receive {:deferred, [%{"kind" => "snapshot"}]}
    refute_receive {:deferred, [%{"kind" => "synchronized"}]}, 50
    refute_received {:reader_wire, ^socket, %{"_tag" => "Ack"}}
    refute_received {:saved, _, _}
    assert T3.RPC.Reader.cursors(reader) == %{thread: nil}
    assert T3.RPC.Reader.status(reader) == :connected

    Agent.update(gate, fn _ -> :open end)

    assert_receive {:reader_event,
                    {:chunk, :thread, [%{"kind" => "snapshot", "snapshotSequence" => 5}]}}

    assert_receive {:saved, :thread, 5}
    assert_receive {:reader_event, {:chunk, :thread, [%{"kind" => "synchronized"}]}}
    assert_receive {:reader_event, {:chunk, :thread, [%{"sequence" => 6}]}}
    assert_receive {:saved, :thread, 6}
    refute_receive {:reader_event, {:status, :disconnected}}, 50
    assert T3.RPC.Reader.cursors(reader) == %{thread: 6}
  end

  test "supervisor shutdown closes the owned socket", %{url: url} do
    start_supervised!({T3.RPC.Reader, opts(url, self())})
    assert_receive {:reader_socket, socket}
    assert_receive {:reader_event, {:chunk, :shell, [_]}}
    monitor = Process.monitor(socket)
    stop_supervised!(T3.RPC.Reader)
    assert_receive {:DOWN, ^monitor, :process, ^socket, _}
  end
end
