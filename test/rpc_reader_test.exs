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

      %{"_tag" => "Request", "tag" => "orchestration.subscribeShell", "id" => id} ->
        push(owner, %{
          "_tag" => "Chunk",
          "requestId" => id,
          "values" => [%{"kind" => "snapshot", "snapshot" => %{"snapshotSequence" => 12}}]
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

  test "thread subscription resumes after reconnect without repeating the launch", %{url: url} do
    owner = self()

    project =
      T3.project(T3.new(url: "http://localhost/mcp"), "project-1",
        connect: fn -> {:ok, [url: url, token: "secret-ticket"]} end,
        on_event: fn event ->
          send(owner, {:stream, event})
          :ok
        end
      )

    thread = T3.thread(project, "thread-1", "run-1")
    assert {:ok, reader} = T3.subscribe(thread)
    assert_receive {:reader_socket, socket}

    assert_receive {:reader_wire, ^socket,
                    %{
                      "tag" => "orchestration.subscribeThread",
                      "payload" => %{"threadId" => "thread-1", "requestCompletionMarker" => true}
                    }}

    assert_receive {:stream, {:chunk, "thread-1", [%{"kind" => "snapshot"}]}}
    assert_receive {:stream, {:chunk, "thread-1", [%{"kind" => "synchronized"}]}}
    assert_receive {:stream, {:chunk, "thread-1", [%{"sequence" => 6}]}}
    assert T3.RPC.Reader.cursors(reader) == %{"thread-1" => 6}
    send(socket, :disconnect)
    assert_receive {:stream, {:status, :disconnected}}
    assert_receive {:reader_socket, replacement}

    assert_receive {:reader_wire, ^replacement,
                    %{"payload" => %{"threadId" => "thread-1", "afterSequence" => 6}}}

    monitor = Process.monitor(replacement)
    assert :ok = T3.unsubscribe(reader)
    assert_receive {:DOWN, ^monitor, :process, ^replacement, _}
    assert :ok = T3.unsubscribe(reader)
  end

  test "subscription can be supervised without relaunching a run", %{url: url} do
    owner = self()
    project = T3.project(T3.new(url: "http://localhost/mcp"), "project-1")
    thread = T3.thread(project, "thread-1", "run-1")

    subscription =
      T3.Thread.subscription_spec(thread,
        connect: fn -> {:ok, [url: url]} end,
        on_event: fn event ->
          send(owner, {:stream, event})
          :ok
        end
      )

    reader = start_supervised!(subscription)
    assert_receive {:stream, {:chunk, "thread-1", [%{"kind" => "snapshot"}]}}
    Process.exit(reader, :kill)
    assert_receive {:stream, {:chunk, "thread-1", [%{"kind" => "snapshot"}]}}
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
