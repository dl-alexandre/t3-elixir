# Run with mix run examples/subscribe_thread.exs using a read-only native token.
# Set T3_RPC_URL (ws://127.0.0.1:3773/ws for local T3), T3_ENVIRONMENT_TOKEN
# and T3_THREAD_ID. The thread can be idle.
thread_id = System.fetch_env!("T3_THREAD_ID")
url = System.fetch_env!("T3_RPC_URL")
token = System.fetch_env!("T3_ENVIRONMENT_TOKEN")

{:ok, reader} =
  T3.subscribe(thread_id,
    key: {:thread, thread_id},
    connect: fn -> {:ok, [url: url, token: token]} end,
    on_event: fn
      {:chunk, {:thread, ^thread_id}, values} ->
        IO.puts("Received #{length(values)} items")

        if Enum.any?(values, &match?(%{"kind" => "synchronized"}, &1)) do
          IO.puts("Thread subscription synchronized")
        end

        :ok

      {:status, status} ->
        IO.puts("Reader status #{inspect(status)}")
    end
  )

monitor = Process.monitor(reader)

try do
  receive do
    {:DOWN, ^monitor, :process, ^reader, _reason} -> :ok
  after
    30_000 -> :ok
  end
after
  Process.demonitor(monitor, [:flush])
  T3.unsubscribe(reader)
end
