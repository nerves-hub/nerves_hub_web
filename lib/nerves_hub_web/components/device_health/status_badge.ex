defmodule NervesHubWeb.Components.DeviceHealth.StatusBadge do
  @moduledoc """
  A device's health status as one pill, wherever it shows: the devices list,
  its peek, and the Details and Health tabs.

  Warning and Unhealthy name, after a dot, the detection that drives them
  ("Warning · Memory over 85%"). When more than one counts at that level the
  badge names the one that has counted longest, so it doesn't change each
  time another opens, and adds "+N". Hovering it lists them all. Healthy and
  Unknown name nothing, and neither does "No recent data", shown in place of
  the status once a device stops reporting.

  What drives the status is `device_health.causes`, written by
  `NervesHub.HealthDetections.Status`. A row a node on an earlier release
  wrote has none, so its threshold reasons stand in for them.
  """

  use NervesHubWeb, :component

  alias NervesHub.HealthDetections.Names
  alias NervesHubWeb.Components.DateTimes

  attr(:health, :any, required: true, doc: "the device's `latest_health`, or nil")
  attr(:stale?, :boolean, default: false, doc: "true when the device isn't connected")
  attr(:id, :string, default: nil, doc: "set to list every cause on hover")
  attr(:labels, :map, default: %{}, doc: "the product's custom metric labels")
  attr(:time_zone, :string, default: "Etc/UTC")

  attr(:strategy, :string,
    default: "absolute",
    values: ~w(absolute fixed),
    doc: "`fixed` where the badge sits in something that clips"
  )

  def render(assigns) do
    assigns = assign(assigns, :lead, lead(assigns.health, assigns.labels))

    ~H"""
    <%= cond do %>
      <% @stale? -> %>
        <.badge dot>No recent data</.badge>
      <% concerning?(@health) && @id -> %>
        <.tooltip id={"#{@id}-why"} placement="bottom" class="z-20 inline-flex max-w-full min-w-0" content_class="w-max max-w-75" strategy={@strategy}>
          <.pill id={@id} health={@health} lead={@lead} />
          <:content>
            <.why_list health={@health} labels={@labels} time_zone={@time_zone} />
          </:content>
        </.tooltip>
      <% concerning?(@health) -> %>
        <.pill id={@id} health={@health} lead={@lead} />
      <% @health && @health.status == :healthy -> %>
        <.badge id={@id} tone="success" dot>Healthy</.badge>
      <% true -> %>
        <.badge id={@id} dot>Unknown</.badge>
    <% end %>
    """
  end

  attr(:id, :string, default: nil)
  attr(:health, :map, required: true)
  attr(:lead, :any, required: true)

  defp pill(assigns) do
    ~H"""
    <.badge id={@id} tone={tone(@health.status)} dot class="max-w-full min-w-0">
      <span class="min-w-0 truncate">
        {status_name(@health.status)}<span class="font-normal">{if @lead, do: " · #{elem(@lead, 0)}"}</span>
      </span>
      <span :if={@lead && elem(@lead, 1) > 0} class="font-normal">+{elem(@lead, 1)}</span>
    </.badge>
    """
  end

  attr(:health, :map, required: true)
  attr(:labels, :map, default: %{})
  attr(:time_zone, :string, required: true)

  @doc """
  Every cause of a Warning or Unhealthy status, under when the status began,
  each marked in its level's colour, or an alarm in blue by its whole name.
  """
  def why_list(assigns) do
    assigns = assign(assigns, :causes, causes(assigns.health))

    ~H"""
    <div class="flex flex-col gap-1.5 py-1">
      <p class={["text-xs/4 font-semibold", text_tone(@health.status)]}>
        {status_name(@health.status)}{since(@health.status_since, @time_zone)}
      </p>
      <p :for={cause <- @causes} class="flex items-start gap-2 text-xs/4 text-content-body">
        <span class={["mt-1 size-2 shrink-0 rounded-xs", square_tone(cause)]} aria-hidden="true"></span>
        <span :if={cause["kind"] == "alarm"}><span class="font-mono">{cause["key"]}</span> alarm{since(cause["since"], @time_zone, ", ")}</span>
        <span :if={cause["kind"] != "alarm"}>{Names.cause(cause, @labels)}{since(cause["since"], @time_zone, ", ")}</span>
      </p>
      <p :if={length(@causes) > 1} class="text-2xs/3.5 text-content-muted">Named for the one that has counted longest.</p>
    </div>
    """
  end

  @doc """
  The causes of a device's status, in the order they began to count.

  Only a Warning or Unhealthy row has any. One with none, from a node on an
  earlier release, gives its threshold reasons instead, alert level first.
  Any other row gives none, whatever it keeps: a node on an earlier release
  that marks a device Healthy leaves its causes, and a threshold that's
  dismissed, or ended by a move, stays among its reasons until the next
  report.
  """
  @spec causes(map() | nil) :: [map()]
  def causes(%{status: status, causes: [_ | _] = causes}) when status in [:warning, :unhealthy], do: causes

  def causes(%{status: status, status_reasons: %{} = reasons}) when status in [:warning, :unhealthy],
    do: from_reasons(reasons)

  def causes(_health), do: []

  @doc """
  The cause a badge names, the one at the status's level that has counted
  longest, as `{name, more}`, where `more` is how many others count at that
  level. Nil for a status with no cause.
  """
  @spec lead(map() | nil, map()) :: {String.t(), non_neg_integer()} | nil
  def lead(health, labels \\ %{})

  def lead(%{status: status} = health, labels) when status in [:warning, :unhealthy] do
    case at_level(health) do
      [first | rest] -> {Names.cause(first, labels), length(rest)}
      [] -> nil
    end
  end

  def lead(_health, _labels), do: nil

  @doc "The cause `lead/2` names, as `device_health.causes` keeps it, or nil."
  @spec lead_cause(map() | nil) :: map() | nil
  def lead_cause(%{status: status} = health) when status in [:warning, :unhealthy], do: List.first(at_level(health))
  def lead_cause(_health), do: nil

  defp at_level(%{status: status} = health), do: Enum.filter(causes(health), &(&1["level"] == Atom.to_string(status)))

  @doc """
  The engaged metrics of the latest evaluation as `{level, key, reason}`,
  alert level (`"unhealthy"`) first. Reasons come back from jsonb with string
  keys. These are the thresholds, which the readings mark; the status itself
  can come from other detections too.
  """
  @spec engaged_reasons(map() | nil) :: [{String.t(), String.t(), map()}]
  def engaged_reasons(%{status_reasons: %{} = reasons}) do
    for level <- ["unhealthy", "warning"],
        {key, reason} <- Enum.sort(Map.get(reasons, level) || %{}),
        do: {level, key, reason}
  end

  def engaged_reasons(_no_health_or_reasons), do: []

  @doc """
  " since Dec 9, 3:10 AM" in the user's time zone, or "" without a time.

  `lead` replaces the leading space and `word` replaces "since", so
  `since(at, time_zone, ", ", "confirmed")` gives ", confirmed Dec 9, 3:10 AM".
  """
  @spec since(DateTime.t() | String.t() | nil, String.t(), String.t(), String.t()) :: String.t()
  def since(at, time_zone, lead \\ " ", word \\ "since")

  def since(%DateTime{} = at, time_zone, lead, word),
    do: "#{lead}#{word} #{DateTimes.to_local_string(at, time_zone, :short_datetime, false)}"

  def since(at, time_zone, lead, word) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> since(at, time_zone, lead, word)
      _not_a_time -> ""
    end
  end

  def since(_none, _time_zone, _lead, _word), do: ""

  # A threshold reason as `device_health.causes` keeps a threshold.
  defp from_reasons(reasons) do
    for {level, key, reason} <- engaged_reasons(%{status_reasons: reasons}), is_map(reason) do
      %{
        "kind" => "threshold",
        "key" => key,
        "level" => level,
        "direction" => if(reason["operator"] in ["lt", "lte"], do: "down", else: "up"),
        "threshold" => reason["threshold"]
      }
    end
  end

  @doc "Whether the status is Warning or Unhealthy: one a badge names the cause of."
  @spec concerning?(map() | nil) :: boolean()
  def concerning?(%{status: status}) when status in [:warning, :unhealthy], do: true
  def concerning?(_health), do: false

  defp status_name(:unhealthy), do: "Unhealthy"
  defp status_name(:warning), do: "Warning"
  defp status_name(:healthy), do: "Healthy"
  defp status_name(_unknown), do: "Unknown"

  defp tone(:unhealthy), do: "alert"
  defp tone(_warning), do: "warning"

  defp text_tone(:unhealthy), do: "text-alert-content"
  defp text_tone(_warning), do: "text-warning-content"

  # An alarm is marked in its own blue, as everywhere else; a level's colour
  # is in the badge above it.
  defp square_tone(%{"kind" => "alarm"}), do: "bg-alarm"
  defp square_tone(%{"level" => "unhealthy"}), do: "bg-alert"
  defp square_tone(_warning), do: "bg-warning"
end
