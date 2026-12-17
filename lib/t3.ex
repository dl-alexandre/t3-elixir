defmodule T3 do
  @moduledoc """
  Elixir SDK for T3 Code's MCP, HTTP JSON, WebSocket RPC and local CLI interfaces.

  Use `project/3`, `start_thread/3`, `subscribe/2` and `await/2` to launch
  and follow a run. See the [thread guide](docs/THREADS.md) for examples.

  Start MCP access with `T3.Client.new/1` and `connect/1`. See `T3.Tools` for
  every known MCP operation, `T3.HTTP` for environment APIs, `T3.RPC` for Effect
  RPC calls/subscriptions, `T3.WebSocket` for raw media frames, and `T3.CLI` for the installed executable. Credentials
  and context are interface-specific. The catalogs describe a pinned upstream
  revision; `T3.Catalog.discover/1` reports a connected MCP server's actual tools.
  Wire maps retain T3's string keys and server-side input validation.
  """
  defdelegate new(opts), to: T3.Client
  defdelegate connect(client), to: T3.Client
  defdelegate close(client), to: T3.Client
  defdelegate list_tools(client), to: T3.Client
  defdelegate call_tool(client, name, arguments \\ %{}), to: T3.Client
  defdelegate discover(client), to: T3.Catalog

  @doc """
  Bind a project ID to an MCP client. Optional `:connect` and `:on_event`
  callbacks supply defaults for `subscribe/2`. No network request is made.
  """
  @spec project(T3.Client.t(), String.t(), keyword()) :: T3.Project.t()
  defdelegate project(client, project_id, opts \\ []), to: T3.Project, as: :new

  @doc """
  Launch one run in a new project thread. Requires MCP operate access.

  Pass `:title` to override the first 80 characters of the prompt's first line.
  Use `:output_schema` for structured results and `:client_request_id` for a
  stable retry key. A lost reply can mean the run started. The SDK never
  retries launch. Reuse the same key if you retry.
  """
  @spec start_thread(T3.Project.t(), String.t(), keyword()) ::
          {:ok, T3.Thread.t()} | {:error, T3.Error.t()}
  defdelegate start_thread(project, message, opts \\ []), to: T3.Thread, as: :start

  @doc "Track a known thread and run without launching work or connecting to T3."
  @spec thread(T3.Project.t(), String.t(), String.t()) :: T3.Thread.t()
  defdelegate thread(project, thread_id, run_id), to: T3.Thread, as: :attach

  @doc """
  Wait for this run with a total `:timeout` in milliseconds (default 30,000).

  Set `:until_output` or `:until_delegated_work_settled` to wait for those
  conditions too. Shorter server timeouts are retried unless T3 supplies
  `next`, in which case the timeout error's `details` includes the instructions.
  A timeout leaves the run active. A successful wait may report a failed or
  interrupted run. Check `T3.Thread.Result.status` for the outcome.
  """
  @spec await(T3.Thread.t(), keyword()) :: {:ok, T3.Thread.Result.t()} | {:error, T3.Error.t()}
  defdelegate await(thread, opts \\ []), to: T3.Thread

  @doc """
  Request interruption of this specific run. Accepts `:reason` and
  `:client_request_id`. Use `await/2` to confirm the final status.
  """
  @spec cancel(T3.Thread.t(), keyword()) :: {:ok, T3.Thread.Result.t()} | {:error, T3.Error.t()}
  defdelegate cancel(thread, opts \\ []), to: T3.Thread

  @doc """
  Start a linked `T3.RPC.Reader` for the thread. Connection is asynchronous.

  Supply callbacks here or on the project. `:connect` returns
  `{:ok, rpc_options}` on each connection attempt, using native credentials.
  `:on_event` receives `{:status, status}` and `{:chunk, thread_id, values}`.
  Return `:ok` after consuming a chunk, or `{:error, :busy}` to defer it.
  The reader resumes from the last accepted sequence on reconnect.
  Use `T3.Thread.subscription_spec/2` for an application supervisor.
  """
  @spec subscribe(T3.Thread.t(), keyword()) :: GenServer.on_start()
  defdelegate subscribe(thread, opts \\ []), to: T3.Thread

  @doc "Stop a thread reader and its socket. Safe to repeat. The underlying run continues."
  @spec unsubscribe(pid()) :: :ok
  def unsubscribe(reader) when is_pid(reader) do
    GenServer.stop(reader, :normal)
  catch
    :exit, {:noproc, _} -> :ok
  end

  @doc "Known operation inventories. This does not probe a server or execute CLI commands."
  def interfaces do
    %{
      mcp: T3.Catalog.tools(),
      http: T3.HTTP.endpoints(),
      http_raw: T3.HTTP.raw_endpoints(),
      rpc: T3.RPC.Catalog.methods(),
      web_socket: T3.WebSocket.Routes.all(),
      cli: T3.CLI.families()
    }
  end
end
