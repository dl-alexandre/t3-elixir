defmodule T3.Thread.Status do
  @moduledoc """
  Independent lifecycle facts from one merged T3 shell row.

  A completed run can still have work holding completion. Settlement is
  separate from run completion and from `T3.await/2`'s delegated-work wait.
  The activity run may differ from the latest run. No field decides whether a
  consumer should stop polling, display a row or interrupt a run.

  Compare flags explicitly with `true` or `false`. In Elixir `:unknown` is truthy.
  """

  alias T3.Thread.Request

  @type run_status ::
          :idle
          | :preparing
          | :queued
          | :starting
          | :running
          | :waiting
          | :completed
          | :interrupted
          | :failed
          | :cancelled
          | :rolled_back
          | :unknown
  @type t :: %__MODULE__{
          run_status: run_status(),
          activity_run_status: run_status() | nil,
          archived: Request.flag(),
          settled: Request.flag(),
          completion_held: Request.flag(),
          blocking_request: Request.flag(),
          waiting_for_user: Request.flag(),
          pending_background_tasks: non_neg_integer() | :unknown,
          request: Request.t()
        }
  defstruct run_status: :unknown,
            activity_run_status: :unknown,
            archived: :unknown,
            settled: :unknown,
            completion_held: :unknown,
            blocking_request: :unknown,
            waiting_for_user: :unknown,
            pending_background_tasks: :unknown,
            request: %Request{}

  @statuses Map.new(
              ~w(idle preparing queued starting running waiting completed interrupted failed cancelled rolled_back)a,
              &{Atom.to_string(&1), &1}
            )

  @doc """
  Normalize one shell row. A missing background roster leaves the count and
  hold unknown. A progress wake can hold completion on an ordinary monitor.
  Pull request watches only hold when explicitly awaited.
  """
  @spec from_shell(map()) :: t()
  def from_shell(row) do
    request = Request.from_shell(row)
    tasks = row["pendingBackgroundTasks"]
    activity = Map.get(row, "activityRunStatus", :unknown)

    %__MODULE__{
      run_status: Map.get(@statuses, row["status"], :unknown),
      activity_run_status:
        if(is_nil(activity), do: nil, else: Map.get(@statuses, activity, :unknown)),
      archived: T3.Shell.Event.archived(row, :unknown),
      settled: settled(row),
      completion_held: holds(tasks, row["latestRunBackgroundWake"]),
      pending_background_tasks: if(is_list(tasks), do: length(tasks), else: :unknown),
      request: request,
      blocking_request: request.blocking,
      waiting_for_user: Request.waiting_for_user(request)
    }
  end

  defp settled(%{"settledOverride" => "settled"}), do: true
  defp settled(%{"settledOverride" => "active"}), do: false
  defp settled(%{"settledOverride" => value}) when not is_nil(value), do: :unknown
  defp settled(%{"settledAt" => nil}), do: false

  defp settled(%{"settledAt" => at} = row) when is_binary(at) do
    with {:ok, settled, _} <- DateTime.from_iso8601(at) do
      case row["unsettledAt"] do
        nil ->
          true

        time when is_binary(time) ->
          case DateTime.from_iso8601(time) do
            {:ok, reopened, _} -> DateTime.compare(settled, reopened) != :lt
            _ -> :unknown
          end

        _ ->
          :unknown
      end
    else
      _ -> :unknown
    end
  end

  defp settled(_), do: :unknown

  defp holds(tasks, wake) when is_list(tasks) do
    Enum.reduce_while(tasks, false, fn task, result ->
      case holds_task(task, wake) do
        true -> {:halt, true}
        false -> {:cont, result}
        :unknown -> {:cont, :unknown}
      end
    end)
  end

  defp holds(_, _), do: :unknown

  defp holds_task(%{"awaited" => true}, _), do: true
  defp holds_task(%{"kind" => kind}, _) when kind in ["subagent", "background_task"], do: true
  defp holds_task(%{"kind" => "command"}, _), do: false
  defp holds_task(%{"kind" => "monitor", "taskId" => "pull-request-watch:" <> _}, _), do: false
  defp holds_task(%{"kind" => "monitor"}, false), do: false
  defp holds_task(%{"kind" => "monitor", "taskId" => id}, true) when is_binary(id), do: true
  defp holds_task(_, _), do: :unknown
end
