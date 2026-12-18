defmodule T3.Shell do
  @moduledoc """
  Supervised reads and a pure shell catalog for one T3 environment.

  Keep one `new/0` value per environment. Pass shell events to `apply/2`
  or use `apply_with_changes/2` for incremental caches. Interpret merged
  rows with `T3.Thread.Status`, `T3.Thread.Request`, `T3.Thread.Lineage`
  and `T3.Thread.Model`. See the [catalog example](docs/BOARD_READER.md#reduce-a-shell-catalog).

  Use the shell for discovery and `T3.Thread.subscription_spec/2` for details
  of individual threads. See the [board integration guide](docs/BOARD_READER.md).
  """

  alias T3.RPC.Reader

  @derive {Inspect, except: [:threads, :projects]}
  defstruct threads: %{},
            projects: %{},
            sequence: nil,
            snapshot_received?: false,
            synchronized?: false,
            snapshot_required?: false

  @type rows :: %{optional(String.t()) => map()}
  @type t :: %__MODULE__{
          threads: rows(),
          projects: rows(),
          sequence: T3.RPC.Cursor.t(),
          snapshot_received?: boolean(),
          synchronized?: boolean(),
          snapshot_required?: boolean()
        }
  @type input :: map() | [map()] | Reader.subscription_event()
  @type change ::
          :reset
          | {:put, :thread | :project, String.t(), map()}
          | {:delete, :thread | :project, String.t()}

  @doc "An empty catalog. Keep a separate value for each environment and subscription filter."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @board_fields ~w(id title projectId location archivedAt deletedAt status
                   latestRunId latestRunRequestedAt latestRunStartedAt latestRunCompletedAt
                   activeRunId activityRunStatus activityRunStartedAt latestRunBackgroundWake
                   latestVisibleMessage latestUserAuthoredMessageAt pendingRuntimeRequest
                   pendingRequestCount pendingBackgroundTasks settledOverride settledAt unsettledAt
                   lineage parentThreadId rootThreadId relationshipToParent sideChat workflowStep
                   modelSelection providerInstanceId)

  @doc """
  Return a smaller catalog for `T3.Board` and the shell status, request, model
  and lineage helpers. Keeps complete projects, nested values, sequence and
  readiness flags. Unknown thread fields are dropped. This is not redaction.

  This view supports further sparse merges for those consumers. Compact again
  after merging to prune new fields. Repeating a row with dropped fields can
  emit an extra put even when the board is unchanged. Keep the original catalog if you need
  full change records, other fields or a durable copy for future SDK versions.
  """
  @spec compact(t(), :board) :: t()
  def compact(%__MODULE__{} = shell, :board) do
    threads = Map.new(shell.threads, fn {key, row} -> {key, Map.take(row, @board_fields)} end)
    %{shell | threads: threads}
  end

  @type view :: :board | :metadata
  @type view_option :: {:retain, [String.t()]}

  @doc """
  Convert an existing catalog once for `apply_with_changes/3`. Both views
  trim nested data. Only `:board` retains the visible message preview.
  Projects remain complete. Use a fresh snapshot to expand a view.
  """
  @spec compact(t(), view(), [view_option()]) :: t()
  def compact(%__MODULE__{} = shell, view, opts) do
    fields = T3.Shell.View.fields(view, opts, @board_fields)

    threads =
      Map.new(shell.threads, fn {key, row} ->
        {T3.Board.Prepared.detach(key), T3.Shell.View.trim(row, fields)}
      end)

    %{shell | threads: threads}
  end

  @doc """
  Fold an ordered shell item, chunk list or reader callback event into the catalog.

  Pass connection status events too. They reset the current connection's
  snapshot and synchronization flags while retaining the cached view. A marker
  can arrive without a snapshot on resume. An authoritative snapshot starts
  a new view. Project enrichment only updates repository identities.

  Rows retain string keys and include the thread's `"location"` when known.
  Sequenced deltas at or below `sequence` are ignored. Use the reader's
  cursor hooks for persistence and save the corresponding catalog with them.
  A `snapshot-required` response preserves rows but requires a fresh snapshot
  before replay can continue. This pure function never performs I/O.
  """
  @spec apply(t(), input()) :: t()
  def apply(%__MODULE__{} = shell, input) do
    {shell, _} = T3.Shell.Reducer.fold(shell, input, nil)
    shell
  end

  @doc """
  Like `apply/2`, returning `{shell, changes}` for an incremental mirror.

  Apply changes in order. A `:reset` clears both collections for this view,
  followed by puts for the replacement rows. Puts carry the full merged row.
  Flags and sequences can change even when no rows changed.
  """
  @spec apply_with_changes(t(), input()) :: {t(), [change()]}
  def apply_with_changes(%__MODULE__{} = shell, input) do
    {shell, changes} = T3.Shell.Reducer.fold(shell, input, [])
    {shell, Enum.reverse(changes)}
  end

  @doc """
  Compact each changed thread after merging and before comparing or emitting
  rows. Start with `new/0` or convert a full snapshot with `compact/3`.
  Use the same options throughout the cache lifetime.

  Set `compact: :board` or `compact: :metadata` (omits message previews).
  Optionally retain any of `itemCount`, `creationSource`, `runtimeMode`,
  `createdBy`, `updatedAt` and `worktreePath` with `:retain`. This is a
  size optimization. Titles, projects and other fields can be sensitive.
  """
  @spec apply_with_changes(t(), input(), [{:compact, view()} | view_option()]) ::
          {t(), [change()]}
  def apply_with_changes(%__MODULE__{} = shell, input, opts) do
    {view, opts} = Keyword.pop!(opts, :compact)
    fields = T3.Shell.View.fields(view, opts, @board_fields)
    {shell, {changes, _}} = T3.Shell.Reducer.fold(shell, input, {[], fields})
    {shell, Enum.reverse(changes)}
  end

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
