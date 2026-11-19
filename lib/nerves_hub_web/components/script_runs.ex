defmodule NervesHubWeb.Components.ScriptRuns do
  @moduledoc """
  What the script run pages share: a run's and a device's status as a badge,
  the bar that splits a run's devices by outcome, and the words for both.

  Every page reads the same `%{status => count}` map, from
  `NervesHub.ScriptRunners.status_counts/1` or `status_counts_by_run/1`, so the
  listing, a run's own page and a rerun's preview agree on what each colour means.
  """
  use NervesHubWeb, :component

  import Number.Delimit, only: [number_to_delimited: 2]

  alias NervesHub.ScriptRunners.ScriptRunner
  alias NervesHub.ScriptRunners.ScriptRunnerDevice

  @typedoc "How many of a run's devices are at each status."
  @type counts() :: %{ScriptRunnerDevice.status() => non_neg_integer()}

  # The bar's segments, left to right: the good outcome first, then the problems
  # from most to least worth a look. Each is its own colour so the bar reads
  # without its legend.
  @segments [
    completed: "bg-success",
    timed_out: "bg-warning",
    abandoned: "bg-alert",
    failed: "bg-alert",
    unsupported: "bg-base-500",
    offline: "bg-status-offline"
  ]

  @doc """
  A run's own status as a badge: pending, running or completed.
  """
  attr(:status, :atom, required: true)
  attr(:rest, :global)

  def run_status_badge(assigns) do
    ~H"""
    <.badge tone={run_tone(@status)} class="inline-flex items-center gap-1.5" {@rest}>
      <.status_dot class={run_dot(@status)} />
      {run_status_label(@status)}
    </.badge>
    """
  end

  defp run_tone(:completed), do: "success"
  defp run_tone(:running), do: "notice"
  defp run_tone(:pending), do: "neutral"

  defp run_dot(:completed), do: "bg-success"
  defp run_dot(:running), do: "bg-primary animate-pulse"
  defp run_dot(:pending), do: "bg-base-500"

  @doc """
  A run's status as a person reads it.
  """
  @spec run_status_label(ScriptRunner.status()) :: String.t()
  def run_status_label(:pending), do: "Pending"
  def run_status_label(:running), do: "Running"
  def run_status_label(:completed), do: "Completed"

  @doc """
  One device's status as a badge.
  """
  attr(:status, :atom, required: true)
  attr(:rest, :global)

  def device_status_badge(assigns) do
    ~H"""
    <.badge tone={device_tone(@status)} {@rest}>{ScriptRunnerDevice.status_label(@status)}</.badge>
    """
  end

  @doc """
  The badge tone for a device status, for anything else coloured to match.
  """
  @spec device_tone(ScriptRunnerDevice.status()) :: String.t()
  def device_tone(:completed), do: "success"
  def device_tone(:running), do: "notice"
  def device_tone(status) when status in [:timed_out], do: "warning"
  def device_tone(status) when status in [:abandoned, :failed], do: "alert"
  def device_tone(_pending_offline_or_unsupported), do: "neutral"

  @doc """
  The text colour for a device status's count, matching its segment of the bar.
  """
  @spec status_text(ScriptRunnerDevice.status()) :: String.t()
  def status_text(:completed), do: "text-success-content"
  def status_text(:timed_out), do: "text-warning-content"
  def status_text(status) when status in [:abandoned, :failed], do: "text-alert-content"
  def status_text(_status), do: "text-content-body"

  @doc """
  The bar that splits a run's devices by outcome.

  Devices still pending or running are the empty track at the right, so the bar
  fills as the run goes. A status with no devices draws nothing.
  """
  attr(:counts, :map, required: true)
  attr(:class, :any, default: "h-1")
  attr(:rest, :global)

  def outcome_bar(assigns) do
    assigns = assign(assigns, segments: segments(assigns.counts), unfinished: unfinished_count(assigns.counts))

    ~H"""
    <div class={["flex gap-0.5 overflow-hidden rounded-full bg-base-800", @class]} {@rest}>
      <div :for={{status, count, colour} <- @segments} data-status={status} class={colour} style={"flex: #{count}"}></div>
      <div :if={@unfinished > 0} style={"flex: #{@unfinished}"}></div>
    </div>
    """
  end

  defp segments(counts) do
    for {status, colour} <- @segments, (count = Map.get(counts, status, 0)) > 0, do: {status, count, colour}
  end

  @doc """
  The statuses a run has devices at, in the bar's order: the figures and filter
  chips offer only these, so a clean run is not a row of zeroes.
  """
  @spec present_statuses(counts()) :: [ScriptRunnerDevice.status()]
  def present_statuses(counts) do
    for {status, _colour} <- @segments, Map.get(counts, status, 0) > 0, do: status
  end

  @doc """
  Every device a run has a row for.
  """
  @spec total_count(counts()) :: non_neg_integer()
  # Summed by hand rather than with `Enum.sum/1`, whose result is any number:
  # these are counts, and an integer in gives an integer out.
  def total_count(counts), do: Enum.reduce(counts, 0, fn {_status, count}, total -> total + count end)

  @doc """
  Devices that reached an outcome, of any kind. Only `:pending` and `:running`
  are not counted, so this reaches `total_count/1` exactly when the run is done.
  """
  @spec finished_count(counts()) :: non_neg_integer()
  def finished_count(counts) do
    counts
    |> Map.take(ScriptRunnerDevice.terminal_statuses())
    |> total_count()
  end

  @doc """
  Devices that finished without an answer: every terminal status but
  `:completed`.
  """
  @spec problem_count(counts()) :: non_neg_integer()
  def problem_count(counts) do
    counts
    |> Map.take(ScriptRunnerDevice.problem_statuses())
    |> total_count()
  end

  defp unfinished_count(counts), do: Map.get(counts, :pending, 0) + Map.get(counts, :running, 0)

  @doc """
  A count with thousands separated, as every figure on these pages is shown.
  """
  @spec number(integer()) :: String.t()
  def number(count) when is_integer(count) do
    # `number_to_delimited/2` only returns nil for nil, which the guard rules out.
    case number_to_delimited(count, precision: 0) do
      delimited when is_binary(delimited) -> delimited
    end
  end

  @doc """
  `"1 device"`, `"248 devices"`.
  """
  @spec devices(integer()) :: String.t()
  def devices(1), do: "1 device"
  def devices(count), do: "#{number(count)} devices"

  @doc """
  How long a run took, or has been going: `"14 min"`, `"45 s"`, `"2 h 5 min"`.
  `nil` for a run that has not started.
  """
  @spec duration(DateTime.t() | nil, DateTime.t() | nil) :: String.t() | nil
  def duration(nil, _finished_at), do: nil
  def duration(started_at, nil), do: duration(started_at, DateTime.utc_now())

  def duration(started_at, finished_at) do
    seconds = max(DateTime.diff(finished_at, started_at), 0)

    cond do
      seconds < 60 -> "#{seconds} s"
      seconds < 3600 -> "#{div(seconds, 60)} min"
      rem(div(seconds, 60), 60) == 0 -> "#{div(seconds, 3600)} h"
      true -> "#{div(seconds, 3600)} h #{rem(div(seconds, 60), 60)} min"
    end
  end
end
