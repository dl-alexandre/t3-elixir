defmodule T3.Shell do
  @moduledoc """
  Supervised reads of the active shell catalog for one T3 environment.

  Use the shell for discovery and `T3.Thread.subscription_spec/2` for details
  of individual threads. See the [board integration guide](docs/BOARD_READER.md).
  """

  alias T3.RPC.Reader

  @typedoc "Shell reader options. Cursor hooks require explicit resume."
  @type subscription_option ::
          Reader.subscription_option()
          | Reader.cursor_option()
          | {:id, term()}
          | {:resume, boolean()}

  @doc """
  Return a child spec for a `T3.RPC.Reader`. By default each connection starts
  with a fresh shell snapshot, followed by a `synchronized` marker and live updates.

      T3.Shell.subscription_spec(
        connect: &MyApp.connect/0,
        on_event: &MyApp.on_event/1,
        max_reconnects: :infinity
      )

  Both callbacks are required. `:connect` returns `{:ok, rpc_options}` with
  read-only native credentials. `:on_event` receives status changes and
  `{:chunk, :shell, values}`. Return `:ok` after consumption or
  `{:error, :busy}` before consuming a chunk to defer its ACK.

  The child ID defaults to `T3.Shell` and the chunk key to `:shell`.
  Override them with `:id` and `:key`. The reader accepts the usual name,
  backoff, read-only health check and consumer retry options. Reconnects
  default to `:infinity`. A finite limit uses a transient child so that
  retry exhaustion stops the reader normally.

  Set `resume: true` only when retaining the catalog across reconnects.
  This enables `:load_cursor` and `:save_cursor`. Restore a cursor only with
  its matching catalog. A resumed connection can deliver project enrichment,
  zero or more replayed updates and the marker without a fresh snapshot.
  `synchronized` means catch-up ended for this view. It does not guarantee
  a complete inventory or include the separate archive. Project enrichment
  does not replace the thread list. `T3.Board.apply/3` handles this distinction.
  """
  @spec subscription_spec([subscription_option()]) :: Supervisor.child_spec()
  def subscription_spec(opts) do
    {id, opts} = Keyword.pop(opts, :id, __MODULE__)
    {resume, opts} = Keyword.pop(opts, :resume, false)
    unless is_boolean(resume), do: raise(ArgumentError, "expected a boolean :resume")

    stream = %{
      key: :shell,
      method: "orchestration.subscribeShell",
      payload: %{"requestCompletionMarker" => true},
      resume: resume
    }

    case Reader.subscription_options(stream, opts) do
      {:ok, options} -> Supervisor.child_spec({Reader, options}, id: id)
      {:error, error} -> raise ArgumentError, error.message
    end
  end
end
