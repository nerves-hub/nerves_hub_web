defmodule NervesHubWeb.Components.DetectionDismissal do
  @moduledoc """
  The dialog that dismisses a detection: what dismissing it does, what it
  was (one of two answers), and a note.

  The device's Health tab and the Health signals page's Detections tab ask
  it for every kind. The answers are those
  `NervesHub.Anomalies.parse_feedback/1` takes, in the words of what's
  dismissed, and `AnomalyDismissal.change/2` keeps them as they're changed.
  Its events are named for its `id`: `<id>-change` as it changes, `<id>`
  when it's sent and `<id>-cancel`.
  """

  use NervesHubWeb, :component

  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Names
  alias NervesHub.Products.Product
  alias NervesHubWeb.Components.AnomalyDismissal
  alias NervesHubWeb.Components.DeviceHealth.StatusBadge
  alias NervesHubWeb.Components.Dialog
  alias NervesHubWeb.Components.Fleet
  alias Phoenix.LiveView.JS

  attr(:id, :string, required: true)
  attr(:title, :string, default: "What was it?")
  attr(:dismissing, :map, required: true, doc: "`%{detection: detection, feedback: value, note: text}`")
  attr(:options, :list, required: true, doc: "`{value, title, detail}` for each answer")

  attr(:effect, :map,
    default: nil,
    doc: "`%{from: status, to: status, text: text}`, what dismissing it does to the device's status"
  )

  slot(:subtitle, doc: "what's being dismissed, under the title")
  slot(:inner_block, doc: "what dismissing it does, over the answers")
  slot(:note, doc: "when it can be raised again, beside the buttons")

  def dialog(assigns) do
    ~H"""
    <Dialog.confirm id={@id} title={@title} on_cancel={JS.push("#{@id}-cancel")}>
      <:subtitle :if={@subtitle != []}>{render_slot(@subtitle)}</:subtitle>
      <p :if={@inner_block != []}>{render_slot(@inner_block)}</p>
      <div
        :if={@effect}
        id={"#{@id}-effect"}
        class="flex flex-wrap items-center gap-x-2 gap-y-1 rounded-card border border-line-subtle bg-surface-muted px-3 py-2 text-xs text-content-muted"
      >
        <.status_pill status={@effect.from} />
        <span class="lucide-arrow-right size-3.5 text-content-faint" aria-label="to"></span>
        <.status_pill status={@effect.to} />
        <span>{@effect.text}</span>
      </div>
      <form id={"#{@id}-form"} phx-change={"#{@id}-change"} phx-submit={@id} class="flex flex-col gap-3">
        <input type="hidden" name="detection_id" value={@dismissing.detection.id} />
        <div role="radiogroup" aria-label="What was it?" class="flex flex-col gap-2">
          <label
            :for={{value, title, detail} <- @options}
            class="flex cursor-pointer gap-2.5 rounded-card border border-line-default px-3 py-2.5 has-checked:border-content-strong"
          >
            <span class="flex h-4.5 shrink-0 items-center">
              <input
                type="radio"
                name="feedback"
                value={value}
                checked={@dismissing.feedback == value}
                class="size-4 border-line-strong bg-surface-raised text-content-strong checked:border-current checked:bg-current checked:bg-none checked:inset-ring-3 checked:inset-ring-surface-raised focus:ring-0 focus:ring-offset-0 focus-visible:ring-2 focus-visible:ring-focus-ring"
              />
            </span>
            <span class="flex flex-col gap-0.5">
              <span class="text-ui/4.5 font-medium text-content-strong">{title}</span>
              <span class="text-xs text-content-muted">{detail}</span>
            </span>
          </label>
        </div>
        <div class="flex flex-col gap-1.5">
          <span class="text-xs font-medium text-content-body">
            <label for={"#{@id}-note-field"}>Note</label>
            <span class="font-normal text-content-faint">optional</span>
          </span>
          <textarea
            id={"#{@id}-note-field"}
            name="note"
            phx-debounce="300"
            maxlength={Detection.note_max_length()}
            class="h-14 w-full resize-none rounded border border-line-control border-b-line-strong bg-surface-raised px-2.5 py-2 text-ui/4.5 text-content-strong placeholder:text-content-faint focus:border-primary focus:ring-3 focus:ring-primary/20 focus:outline-none max-sm:text-base"
          >{@dismissing.note}</textarea>
        </div>
      </form>
      <:note :if={@note != []}>{render_slot(@note)}</:note>
      <:actions>
        <.button style="primary" type="submit" form={"#{@id}-form"}>Dismiss</.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  @doc """
  What dismissing `detection` does to its device's status, given the
  device's health row, for the dialog's `effect`: the status now, the status
  after, and what still counts. Nil when it doesn't count toward it.
  """
  @spec effect(Detection.t(), DeviceHealth.t() | nil, %{optional(String.t()) => String.t()}) :: map() | nil
  def effect(%Detection{} = detection, health, labels) do
    {mine, others} = health |> StatusBadge.causes() |> Enum.split_with(&cause_of?(&1, detection))

    if mine != [] do
      to =
        cond do
          Enum.any?(others, &(&1["level"] == "unhealthy")) -> :unhealthy
          others != [] -> :warning
          health.metrics_judged -> :healthy
          true -> :unknown
        end

      text =
        case others do
          [] -> "Nothing else on this device counts"
          [other] -> "#{Names.cause(other, labels)} still counts"
          [other | rest] -> "#{Names.cause(other, labels)} and #{length(rest)} more still count"
        end

      %{from: health.status, to: to, text: text}
    end
  end

  defp cause_of?(%{"id" => id}, %Detection{id: detection_id}) when not is_nil(id), do: id == detection_id
  defp cause_of?(%{"kind" => "threshold", "key" => key}, %Detection{kind: :threshold, key: key}), do: true
  defp cause_of?(_cause, _detection), do: false

  @doc """
  What dismissing `detection` does, over the dialog's answers: whether it
  stops counting toward its device's health, and until when nothing new is
  raised for it.
  """
  @spec description(Detection.t(), Product.t(), DeviceHealth.t() | nil, %{optional(String.t()) => String.t()}) ::
          String.t()
  def description(%Detection{kind: :anomaly, key: key}, _product, _health, labels),
    do: "It ends here, and the usual range of #{Names.in_sentence(key, labels)} is relearned from where it is now."

  def description(%Detection{} = detection, product, health, labels) do
    lead =
      if health |> StatusBadge.causes() |> Enum.any?(&cause_of?(&1, detection)),
        do: "It stops counting toward this device's health",
        else: "Nothing new is raised for it"

    "#{lead} #{until_text(detection, product, labels)}."
  end

  defp until_text(%Detection{kind: :threshold} = detection, _product, labels) do
    metric = Names.in_sentence(detection.key, labels)
    {back, again} = if detection.direction == :down, do: {"over", "under"}, else: {"under", "over"}

    back_to =
      case detection.metadata["warning"] do
        value when is_number(value) -> "#{back} #{Names.value(detection.key, value)}"
        _none -> "within its Warning threshold"
      end

    "until #{metric} is back #{back_to}. If it goes #{again} again, that's a new detection"
  end

  defp until_text(%Detection{kind: :flapping}, product, _labels),
    do:
      "until the device holds one connection for #{Fleet.count_noun(product.flapping.hold_hours, "hour", "hours")}. If it flaps after that, that's a new detection"

  defp until_text(%Detection{kind: :update_failure}, _product, _labels),
    do:
      "until the device takes firmware or its group sends different firmware. Its deployment group still holds it in the penalty box as before"

  defp until_text(%Detection{kind: :alarm}, product, _labels) do
    minutes = HealthDetections.alarm_settings(product).clear_minutes

    "until the alarm has been clear for #{Fleet.count_noun(minutes, "minute", "minutes")}. " <>
      "Dismissing doesn't clear the alarm on the device, and raising it again after that is a new detection"
  end

  defp until_text(%Detection{kind: :outlier, key: key}, _product, labels),
    do:
      "until the device is back with its peers on #{Names.in_sentence(key, labels)}, or runs other firmware. If it stands out again, that's a new detection"

  attr(:status, :atom, required: true)

  defp status_pill(assigns) do
    ~H"""
    <span class={["flex h-5 items-center rounded-full px-1.75 font-medium", pill_class(@status)]}>{pill_label(@status)}</span>
    """
  end

  defp pill_class(:unhealthy), do: "bg-alert-soft text-alert-content"
  defp pill_class(:warning), do: "bg-warning-soft text-warning-content"
  defp pill_class(:healthy), do: "bg-success-soft text-success-content"
  defp pill_class(_unknown), do: "bg-surface-raised text-content-muted"

  defp pill_label(:unhealthy), do: "Unhealthy"
  defp pill_label(:warning), do: "Warning"
  defp pill_label(:healthy), do: "Healthy"
  defp pill_label(_unknown), do: "Unknown"

  @doc """
  The answers for a detection, or one of `kind`, in the order the dialog lists them.

  Given a threshold detection, they say which way it's off and name its
  Warning value where it has one.
  """
  @spec options(Detection.t() | :flapping | :threshold | :alarm) :: [{String.t(), String.t(), String.t()}, ...]
  def options(%Detection{kind: :threshold, direction: direction} = detection) do
    {way, other_way} = if direction == :down, do: {"low", "high"}, else: {"high", "low"}

    sign =
      case detection.metadata["warning"] do
        value when is_number(value) -> "a sign #{Names.value(detection.key, value)} may be too #{other_way}"
        _none -> "a sign its threshold may be too #{other_way}"
      end

    [
      {"expected", "Expected change", "It's #{way} on purpose for now."},
      {"not_a_problem", "Not a problem", "Nothing was wrong. It counts as a false alarm, #{sign}."}
    ]
  end

  def options(%Detection{kind: :anomaly}), do: AnomalyDismissal.options()

  def options(%Detection{kind: :outlier}) do
    [
      {"expected", "Expected change", "It's set up unlike its peers on purpose."},
      {"not_a_problem", "Not a problem", "Nothing was wrong. It counts as a false alarm."}
    ]
  end

  def options(%Detection{kind: :update_failure} = detection) do
    firmware = Names.firmware_name(Detection.update_failure(detection).target)

    too_few =
      case Detection.confirmed_at_failure(detection) do
        nil -> "a sign it may take too few failures in a row to confirm one"
        count -> "a sign #{count} in a row may be too few"
      end

    [
      {"expected", "Expected change", "We know why it can't take #{firmware}."},
      {"not_a_problem", "Not a problem", "Nothing was wrong. It counts as a false alarm, #{too_few}."}
    ]
  end

  def options(%Detection{kind: kind}), do: options(kind)

  def options(:flapping) do
    [
      {"expected", "Expected change", "It was meant to drop, as when someone worked on it or moved it."},
      {"not_a_problem", "Not a problem", "Nothing was wrong. It was a false alarm."}
    ]
  end

  def options(:threshold) do
    [
      {"expected", "Expected change", "It's meant to read this way for now, as when someone is working on it."},
      {"not_a_problem", "Not a problem", "Nothing was wrong. It was a false alarm."}
    ]
  end

  def options(:alarm) do
    [
      {"expected", "Expected change", "It's raised on purpose for now."},
      {"not_a_problem", "Not a problem", "Nothing was wrong. It was a false alarm."}
    ]
  end
end
