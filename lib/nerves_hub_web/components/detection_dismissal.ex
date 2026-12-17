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
  alias NervesHub.HealthDetections.DetectionList
  alias NervesHub.HealthDetections.Names
  alias NervesHub.Products.Product
  alias NervesHubWeb.Components.AnomalyDismissal
  alias NervesHubWeb.Components.Detections
  alias NervesHubWeb.Components.DeviceHealth.StatusBadge
  alias NervesHubWeb.Components.DevicePage.HealthTimeline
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
        <.answers id={@id} options={@options} feedback={@dismissing.feedback} note={@dismissing.note} />
      </form>
      <:note :if={@note != []}>{render_slot(@note)}</:note>
      <:actions>
        <.button style="primary" type="submit" form={"#{@id}-form"}>Dismiss</.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  attr(:id, :string, required: true)
  attr(:options, :list, required: true)
  attr(:feedback, :string, required: true)
  attr(:note, :string, required: true)
  attr(:note_hint, :string, default: "optional")

  # The two answers and the note, inside a dialog's form.
  defp answers(assigns) do
    ~H"""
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
            checked={@feedback == value}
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
        <span class="font-normal text-content-faint">{@note_hint}</span>
      </span>
      <textarea
        id={"#{@id}-note-field"}
        name="note"
        phx-debounce="300"
        maxlength={Detection.note_max_length()}
        class="h-14 w-full resize-none rounded border border-line-control border-b-line-strong bg-surface-raised px-2.5 py-2 text-ui/4.5 text-content-strong placeholder:text-content-faint focus:border-primary focus:ring-3 focus:ring-primary/20 focus:outline-none max-sm:text-base"
      >{@note}</textarea>
    </div>
    """
  end

  ## Several at once

  # Up to this many picked, the dialog names each; more, it counts them by kind.
  @named 5

  attr(:id, :string, required: true)

  attr(:dismissing, :map,
    required: true,
    doc: "`%{detections: detections, feedback: value, note: text}`, each detection with its device and health row"
  )

  attr(:product, Product, required: true)
  attr(:labels, :map, default: %{})

  @doc """
  The dialog that dismisses several detections at once, of any kinds, with
  one answer and one note: up to #{@named} named one by one with what
  dismissing each does to its device, more counted by kind and by how their
  devices' statuses change. Its events are named for its `id` as
  `dialog/1`'s are, and it sends no ids: the LiveView keeps what's picked.
  """
  def bulk_dialog(assigns) do
    %{dismissing: %{detections: detections}, labels: labels} = assigns
    by_device = Enum.group_by(detections, & &1.device_id)

    effects =
      Map.new(by_device, fn {device_id, [first | _] = mine} ->
        {device_id, effect_all(mine, first.device.latest_health, labels)}
      end)

    assigns =
      assigns
      |> assign(:count, length(detections))
      |> assign(:device_count, map_size(by_device))
      |> assign(:effects, effects)
      |> assign(:changes, status_changes(effects))
      |> assign(:named?, length(detections) <= @named)

    ~H"""
    <Dialog.confirm id={@id} title={bulk_title(@count, @device_count)} wide on_cancel={JS.push("#{@id}-cancel")}>
      <p>Each stops counting toward its device's health until it clears. If it comes back after that, that's a new detection.</p>
      <%= if @named? do %>
        <ul id={"#{@id}-list"} class="flex flex-col rounded-card border border-line-default">
          <li :for={detection <- @dismissing.detections} id={"#{@id}-detection-#{detection.id}"} class="flex items-start gap-2 border-t border-line-subtle px-2.5 py-2 first:border-t-0">
            <span class={["mt-1.25 size-2 shrink-0 rounded-xs", Detections.mark_class(detection.kind)]} aria-hidden="true"></span>
            <span class="flex min-w-0 flex-1 flex-col gap-px">
              <span class={["truncate text-ui/4.5 font-medium text-content-strong", detection.kind == :alarm && "font-mono text-xs/4.5"]}>
                {HealthTimeline.name(detection, @labels)}
              </span>
              <span class="text-2xs text-content-muted">{short_until(detection, @product, @labels)}</span>
            </span>
            <span class="flex shrink-0 flex-col items-end gap-0.75">
              <span class="font-mono text-xs/4.5 text-content-body">{detection.device.identifier}</span>
              <span :if={effect = @effects[detection.device_id]} class="flex items-center gap-1 text-2xs">
                <.status_pill status={effect.from} small />
                <span class="lucide-arrow-right size-3 text-content-faint" aria-label="to"></span>
                <.status_pill status={effect.to} small />
              </span>
            </span>
          </li>
        </ul>
      <% else %>
        <ul id={"#{@id}-kinds"} class="flex flex-col rounded-card border border-line-default">
          <li
            :for={{kind, mine} <- by_kind(@dismissing.detections)}
            id={"#{@id}-kind-#{kind}"}
            class="flex items-start gap-2 border-t border-line-subtle px-2.5 py-2 first:border-t-0"
          >
            <span class={["mt-1.25 size-2 shrink-0 rounded-xs", Detections.mark_class(kind)]} aria-hidden="true"></span>
            <span class="flex min-w-0 flex-1 flex-col gap-px">
              <span class="text-ui/4.5 font-medium text-content-strong">
                {Detections.kind_label(kind)} <span class="font-mono font-normal text-content-muted">{Fleet.delimited(length(mine))}</span>
              </span>
              <span class="text-2xs text-content-muted">
                {[names_line(kind, mine, @labels), kind_until(kind, @product)] |> Enum.reject(&is_nil/1) |> Enum.join(" · ")}
              </span>
            </span>
          </li>
        </ul>
        <div
          id={"#{@id}-effect"}
          class="flex flex-col gap-1.5 rounded-card border border-line-subtle bg-surface-muted px-3 py-2 text-xs text-content-muted"
        >
          <span :for={{{from, to}, count} <- @changes.moved} class="flex flex-wrap items-center gap-2">
            <.status_pill status={from} />
            <span class="lucide-arrow-right size-3.5 text-content-faint" aria-label="to"></span>
            <.status_pill status={to} />
            <span class="text-content-body">{Fleet.count_noun(count, "device", "devices")}</span>
          </span>
          <span :if={@changes.held > 0}>
            {Fleet.count_noun(@changes.held, "device stays", "devices stay")} as they are: something else on them still counts
          </span>
          <span :if={@changes.uncounted > 0}>
            {Fleet.count_noun(@changes.uncounted, "device", "devices")} {if @changes.uncounted == 1, do: "has", else: "have"} nothing picked that counts toward health
          </span>
        </div>
      <% end %>
      <form id={"#{@id}-form"} phx-change={"#{@id}-change"} phx-submit={@id} class="flex flex-col gap-3">
        <.answers id={@id} options={bulk_options()} feedback={@dismissing.feedback} note={@dismissing.note} note_hint="optional, kept on each one" />
      </form>
      <:actions>
        <.button style="primary" type="submit" form={"#{@id}-form"}>Dismiss <span class="font-mono">{Fleet.delimited(@count)}</span></.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  defp bulk_title(count, devices) when count > @named and devices > 1,
    do:
      "Dismiss #{Fleet.count_noun(count, "detection", "detections")} on #{Fleet.count_noun(devices, "device", "devices")}?"

  defp bulk_title(count, _devices), do: "Dismiss #{Fleet.count_noun(count, "detection", "detections")}?"

  defp bulk_options() do
    [
      {"expected", "Expected change", "They're this way on purpose for now."},
      {"not_a_problem", "Not a problem", "Nothing was wrong. Each counts as a false alarm."}
    ]
  end

  # The detections picked, by kind in the order the rail lists them.
  defp by_kind(detections) do
    grouped = Enum.group_by(detections, & &1.kind)
    for kind <- DetectionList.kinds(), mine = grouped[kind], do: {kind, mine}
  end

  # The names among a kind's picked ones, the most first, where a kind has
  # more than one: alarms by name, the others by metric.
  defp names_line(kind, _detections, _labels) when kind in [:flapping, :update_failure], do: nil

  defp names_line(kind, detections, labels) do
    counted =
      detections
      |> Enum.frequencies_by(& &1.key)
      |> Enum.sort_by(fn {key, count} -> {-count, key} end)
      |> Enum.map(fn {key, count} -> "#{if kind == :alarm, do: key, else: Names.metric(key, labels)} #{count}" end)

    case Enum.split(counted, 3) do
      {shown, []} -> Enum.join(shown, ", ")
      {shown, rest} -> "#{Enum.join(shown, ", ")} and #{length(rest)} more"
    end
  end

  # How the devices' statuses change: the devices whose status moves, by
  # from and to, the most first; those whose status holds since something
  # else on them counts; and those none of whose picked ones count.
  defp status_changes(effects) do
    {counted, uncounted} = effects |> Map.values() |> Enum.split_with(&(&1 != nil))
    {moved, held} = Enum.split_with(counted, &(&1.from != &1.to))

    moved =
      moved
      |> Enum.frequencies_by(&{&1.from, &1.to})
      |> Enum.sort_by(fn {{from, to}, count} -> {-count, status_rank(from), status_rank(to)} end)

    %{moved: moved, held: length(held), uncounted: length(uncounted)}
  end

  defp status_rank(:unhealthy), do: 0
  defp status_rank(:warning), do: 1
  defp status_rank(:healthy), do: 2
  defp status_rank(_unknown), do: 3

  # When a picked one can be raised again, in a line under its name.
  defp short_until(%Detection{kind: :threshold} = detection, _product, labels) do
    metric = Names.in_sentence(detection.key, labels)
    back = if detection.direction == :down, do: "over", else: "under"

    case detection.metadata["warning"] do
      value when is_number(value) -> "until #{metric} is back #{back} #{Names.value(detection.key, value)}"
      _none -> "until #{metric} is back within its Warning threshold"
    end
  end

  defp short_until(%Detection{kind: :flapping}, product, _labels),
    do: "until it holds one connection for #{Fleet.count_noun(product.flapping.hold_hours, "hour", "hours")}"

  defp short_until(%Detection{kind: :update_failure}, _product, _labels),
    do: "until it takes firmware or is sent different firmware"

  defp short_until(%Detection{kind: :alarm}, product, _labels),
    do: "until it has been clear for #{alarm_minutes(product)}. The alarm stays raised on the device"

  defp short_until(%Detection{kind: :outlier, key: key}, _product, labels),
    do: "until it's back with its peers on #{Names.in_sentence(key, labels)}"

  defp short_until(%Detection{kind: :anomaly, key: key}, _product, labels),
    do: "ends here, and the usual range of #{Names.in_sentence(key, labels)} is relearned"

  # When a kind's picked ones can be raised again, beside their count.
  defp kind_until(:threshold, _product), do: "until each metric is back within its Warning threshold"

  defp kind_until(:flapping, product),
    do: "until each device holds one connection for #{Fleet.count_noun(product.flapping.hold_hours, "hour", "hours")}"

  defp kind_until(:update_failure, _product), do: "until each device takes firmware or is sent different firmware"

  defp kind_until(:alarm, product),
    do: "until each has been clear for #{alarm_minutes(product)}. The alarms stay raised on the devices"

  defp kind_until(:outlier, _product), do: "until each device is back with its peers"
  defp kind_until(:anomaly, _product), do: "each ends, and its usual range is relearned"

  defp alarm_minutes(product),
    do: Fleet.count_noun(HealthDetections.alarm_settings(product).clear_minutes, "minute", "minutes")

  @doc """
  What dismissing `detection` does to its device's status, given the
  device's health row, for the dialog's `effect`: the status now, the status
  after, and what still counts. Nil when it doesn't count toward it.
  """
  @spec effect(Detection.t(), DeviceHealth.t() | nil, %{optional(String.t()) => String.t()}) :: map() | nil
  def effect(%Detection{} = detection, health, labels), do: effect_all([detection], health, labels)

  # What dismissing `detections`, all on one device, does to its status.
  defp effect_all(detections, health, labels) do
    {mine, others} =
      health |> StatusBadge.causes() |> Enum.split_with(fn cause -> Enum.any?(detections, &cause_of?(cause, &1)) end)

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
  attr(:small, :boolean, default: false)

  defp status_pill(assigns) do
    ~H"""
    <span class={["flex items-center rounded-full font-medium", if(@small, do: "h-4 px-1.5", else: "h-5 px-1.75"), pill_class(@status)]}>
      {pill_label(@status)}
    </span>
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
