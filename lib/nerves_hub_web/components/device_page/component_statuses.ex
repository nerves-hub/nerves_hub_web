defmodule NervesHubWeb.Components.DevicePage.ComponentStatuses do
  @moduledoc """
  How a device's components are doing, as the device page's Components and
  Details tabs show it.

  A component has one status (`rows/2`). It's Missing when the device can't
  reach it or stopped listing it, whatever its update says, since the update
  can't get anywhere until it's back. Otherwise it's how its update is going,
  whether its deployment group's current release or a person sent it
  (`NervesHub.ComponentUpdates.for_device/1`), and Working when there's none,
  or when one was installed on a component that reports no version to check.
  Missing and Update failed need attention, and an update still going is
  updating, which is how both tabs count them and what the Components tab's dot
  shows.

  A component can have an update for each of its `versions` keys, so its status
  is the one that most needs saying, and its note names the key when that isn't
  the version a person reads as the component's (`firmware`, or a container's
  `image`): "keypad_config 7 → 8".

  While the device is offline or asleep (`away/2`) nothing is happening on it,
  so what it last said is drawn in grey. What failed stays red.
  """

  use NervesHubWeb, :component

  import NervesHubWeb.Components.ComponentPages,
    only: [current_version: 2, failure_text: 1, main_version?: 2, new_version: 1, reason_label: 1]

  alias NervesHub.ComponentUpdates
  alias NervesHub.ComponentUpdates.ComponentStatus
  alias NervesHub.Devices.Components
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceComponent
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Products.Product
  alias NervesHubWeb.Components.DateTimes
  alias NervesHubWeb.Components.DeviceSleep
  alias NervesHubWeb.Components.Fleet

  @type status() :: :missing | :working | ComponentStatus.status()

  @typedoc """
  A component as both tabs show it. `update` is the one its status is about,
  and `updates` is all of them, the one that most needs saying first.
  """
  @type row() :: %{
          component: DeviceComponent.t(),
          status: status(),
          update: ComponentUpdates.component_update() | nil,
          updates: [ComponentUpdates.component_update()]
        }

  @type updates() :: %{pos_integer() => [ComponentUpdates.component_update(), ...]}

  @typedoc """
  The Components tab's dot: `:attention` when a component is missing or its
  update failed, else `:updating` while any is updating, else `nil`.
  """
  @type dot() :: :attention | :updating | nil

  @typedoc "Why nothing the device last said is happening now, or `nil` while it's connected."
  @type away() :: :offline | :asleep | nil

  # Each status but Missing as its pill reads, and the pill's tone.
  @pills %{
    working: {"Working", "success"},
    queued: {"Queued", "neutral"},
    waiting: {"Waiting", "neutral"},
    downloading: {"Downloading", "notice"},
    installing: {"Installing", "notice"},
    installed: {"Installed", "notice"},
    retrying: {"Retrying", "warning"},
    failed: {"Update failed", "alert"}
  }

  ## What the page reads

  @doc """
  The device's components as both tabs show them, with when it last said
  anything about them and the Components tab's dot. Nothing while the product
  or the device has components off.
  """
  @spec load(Product.t(), Device.t()) :: %{rows: [row()], reported_at: DateTime.t() | nil, dot: dot()}
  def load(product, device) do
    if enabled?(product, device) do
      %{components: components, updates: updates, reported_at: reported_at} = ComponentUpdates.device_components(device)
      rows = rows(components, updates)

      %{rows: rows, reported_at: reported_at, dot: dot(Enum.any?(rows, &(&1.status == :missing)), updates)}
    else
      %{rows: [], reported_at: nil, dot: nil}
    end
  end

  @doc "Only the Components tab's dot, for a page open on a tab that shows no components."
  @spec load_dot(Product.t(), Device.t()) :: dot()
  def load_dot(product, device) do
    if enabled?(product, device), do: dot(Components.missing_count(device) > 0, ComponentUpdates.for_device(device))
  end

  defp enabled?(product, device), do: product.extensions.components and device.extensions.components

  defp dot(missing?, updates) do
    # The first of a component's updates is the one its status is about.
    shown = Enum.map(updates, fn {_component_id, [update | _]} -> update end)

    cond do
      missing? or Enum.any?(shown, &(&1.state == :failed)) -> :attention
      Enum.any?(shown, &ComponentUpdates.going?/1) -> :updating
      true -> nil
    end
  end

  ## What a component's status is

  @doc "Each of `components` with its status and the updates on it, in the order given."
  @spec rows([DeviceComponent.t()], updates()) :: [row()]
  def rows(components, updates) do
    Enum.map(components, fn component ->
      updates = Map.get(updates, component.id, [])
      {status, update} = status(DeviceComponent.status(component), List.first(updates))

      %{component: component, status: status, update: update, updates: updates}
    end)
  end

  defp status(:missing, _update), do: {:missing, nil}
  defp status(:working, nil), do: {:working, nil}
  defp status(:working, %{state: :unconfirmed} = update), do: {:working, update}
  defp status(:working, %{state: state} = update), do: {state, update}

  @doc "Whether the component needs a person to look at it."
  @spec attention?(row()) :: boolean()
  def attention?(%{status: status}), do: status in [:missing, :failed]

  @doc "Whether the component has an update still going."
  @spec updating?(row()) :: boolean()
  def updating?(%{status: status}), do: status not in [:missing, :failed, :working]

  @doc """
  Whether the device is offline or asleep, from its latest connection. `now` is
  the page's clock, which ticks while a device sleeps: one that's late to wake
  counts as offline.
  """
  @spec away(DeviceConnection.t() | nil, DateTime.t()) :: away()
  def away(connection, now) do
    case DeviceSleep.list_status(connection, now) do
      "online" -> nil
      "asleep" -> :asleep
      _offline_or_overdue -> :offline
    end
  end

  @doc "What to say of a device that's away, over what it last reported."
  @spec away_note(away()) :: String.t() | nil
  def away_note(nil), do: nil
  def away_note(away), do: "The device is #{away}. This is what it last reported."

  @doc "How far a download or an install has got, or `nil` for anything else or when the device didn't say."
  @spec progress(ComponentUpdates.component_update() | nil) :: 0..100 | nil
  def progress(%{state: state, status: %{progress: progress}}) when state in [:downloading, :installing], do: progress
  def progress(_update), do: nil

  ## Versions

  @doc """
  The version a person reads as the component's, and the one an update under
  way will bring it, as `{from, to}`. `nil` when no update to it is going.
  """
  @spec change(row()) :: {String.t() | nil, String.t()} | nil
  def change(%{status: :missing}), do: nil

  def change(%{component: component} = row) do
    case main_update(row) do
      nil ->
        nil

      update ->
        if ComponentUpdates.going?(update),
          do: {current_version(component, update.artifact), new_version(update.artifact)}
    end
  end

  @doc ~S|"3.20 not installed", for a component left on its version by an update that failed.|
  @spec not_installed(row()) :: String.t() | nil
  def not_installed(%{status: :missing}), do: nil

  def not_installed(row) do
    case main_update(row) do
      %{state: :failed, artifact: artifact} -> "#{new_version(artifact)} not installed"
      _none_or_not_failed -> nil
    end
  end

  # A release carries at most one artifact for it.
  defp main_update(%{component: component, updates: updates}),
    do: Enum.find(updates, &main_version?(component, &1.artifact))

  # "2.6.1", or "keypad_config 8" for a key that needs naming.
  defp brings(component, %{artifact: artifact}) do
    if main_version?(component, artifact), do: new_version(artifact), else: "#{artifact.key} #{new_version(artifact)}"
  end

  @doc """
  What was sent for a key of the component's `versions`, for the panel to say
  beside the version it reports, as `{release, version}`. The release is `nil`
  for a version sent by hand.
  """
  @spec sends(row(), String.t()) :: {String.t() | nil, String.t()} | nil
  def sends(%{component: component, updates: updates}, key) do
    main_key = DeviceComponent.version_key(component.namespace)

    case Enum.find(updates, &(if(main_version?(component, &1.artifact), do: main_key, else: &1.artifact.key) == key)) do
      nil -> nil
      update -> {update.release, new_version(update.artifact)}
    end
  end

  ## Times

  @doc ~S|A time as "7:12 AM" today and "Nov 21, 7:12 AM" before.|
  @spec time(DateTime.t() | nil, String.t()) :: String.t()
  def time(at, time_zone) do
    format = if at && DateTimes.day_label(at, time_zone) == "Today", do: :time, else: :short_datetime

    case DateTimes.to_local_string(at, time_zone, format, false) do
      nil -> "an unknown time"
      time -> time
    end
  end

  # As the browser's `UpdatingTimeAgo` writes it, which takes over from it.
  defp ago(at) do
    case DateTime.diff(DateTime.utc_now(), at) do
      seconds when seconds < 60 -> "just now"
      seconds -> "#{Fleet.duration(seconds)} ago"
    end
  end

  ## In a row or on a card

  attr(:status, :atom, required: true)
  attr(:away, :atom, default: nil)
  attr(:class, :any, default: nil)

  @doc "The component's status."
  def pill(%{status: :missing} = assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center gap-1.25 rounded-full bg-surface-muted py-0.5 pr-2 pl-1.5 text-xs font-medium whitespace-nowrap text-content-muted ring-1 ring-line-default ring-inset",
      @class
    ]}>
      <span class="size-1.5 rounded-full border border-content-faint" aria-hidden="true"></span>Missing
    </span>
    """
  end

  def pill(assigns) do
    {label, tone} = Map.fetch!(@pills, assigns.status)
    tone = if assigns.away && assigns.status != :failed, do: "neutral", else: tone
    assigns = assign(assigns, label: label, tone: tone)

    ~H"""
    <.badge tone={@tone} dot class={@class}>{@label}</.badge>
    """
  end

  attr(:percent, :integer, required: true)
  attr(:away, :atom, default: nil)
  attr(:class, :any, required: true, doc: "its size and the track's colour")

  @doc "How far a download or an install has got."
  def bar(assigns) do
    ~H"""
    <div
      class={["flex overflow-clip rounded-full", @class]}
      role="progressbar"
      aria-label="Update progress"
      aria-valuemin="0"
      aria-valuemax="100"
      aria-valuenow={@percent}
    >
      <div class={["rounded-full transition-[width]", if(@away, do: "bg-line-strong", else: "bg-primary light:bg-indigo-600")]} style={"width: #{@percent}%"}></div>
    </div>
    """
  end

  attr(:row, :map, required: true)
  attr(:away, :atom, default: nil)
  attr(:time_zone, :string, required: true)
  attr(:quiet, :boolean, default: false, doc: "mute what isn't a problem, on the Details tab's card")
  attr(:class, :any, default: nil)

  @doc """
  What the pill can't say, on a line of its own: since when the device can't
  reach the component, what its update is waiting for, why a try failed or why
  the device gave up. Nothing for a status that says it all.
  """
  def note(assigns) do
    {tone, text} = note_text(assigns.row, assigns.away, assigns.time_zone) || {nil, nil}
    assigns = assign(assigns, tone: tone, text: text)

    ~H"""
    <div :if={@text} class={["truncate text-xs", note_color(@tone, @quiet), @class]} title={@text}>{@text}</div>
    """
  end

  defp note_color(:failed, _quiet), do: "text-alert-content"
  defp note_color(:retrying, _quiet), do: "text-warning-content"
  defp note_color(:quiet, _quiet), do: "text-content-muted"
  defp note_color(:missing, _quiet), do: "text-content-body"
  defp note_color(:waiting, true), do: "text-content-muted"
  defp note_color(:waiting, false), do: "text-content-body"

  # Whether there's anything to say, whoever it's said to.
  defp note?(row), do: note_text(row, nil, "Etc/UTC") != nil

  defp note_text(%{status: :missing, component: component}, _away, time_zone) do
    at = time(component.missing_since, time_zone)

    case DeviceComponent.missing_reason(component) do
      :unreachable -> {:missing, "Can't reach it since #{at}"}
      :unlisted -> {:missing, "Stopped listing it at #{at}"}
    end
  end

  defp note_text(%{update: nil}, _away, _time_zone), do: nil

  defp note_text(%{component: component, update: update}, away, _time_zone) do
    case {update.state, main_version?(component, update.artifact)} do
      {:installed, _main?} when away == nil -> {:waiting, checking_text(component, update)}
      {:installed, _main?} -> {:waiting, done_text(component, update)}
      {:unconfirmed, _main?} -> {:quiet, "Sent #{brings(component, update)}, can't confirm it"}
      {state, true} -> state_text(state, update, away)
      {state, false} -> state |> state_text(update, away) |> named(component, update)
    end
  end

  defp state_text(:waiting, update, _away), do: {:waiting, waiting_text(update)}
  defp state_text(:failed, update, _away), do: {:failed, failure_text(update.status)}
  defp state_text(:retrying, update, nil), do: {:retrying, "#{try_text(update.status)}, trying again"}
  defp state_text(:retrying, update, _away), do: {:quiet, try_text(update.status)}
  defp state_text(_queued_downloading_or_installing, _update, _away), do: nil

  # An update to a key the component doesn't go by has to say which.
  defp named(nil, component, update) do
    from = current_version(component, update.artifact)
    {:quiet, "#{update.artifact.key} #{if from, do: "#{from} → "}#{new_version(update.artifact)}"}
  end

  defp named({tone, text}, component, update), do: {tone, "#{brings(component, update)} · #{text}"}

  defp waiting_text(%{status: %{detail: detail}}), do: detail || "Starts once the device can reach it"

  # The device has done its part, and the component's next word on its version
  # settles it.
  defp checking_text(component, update),
    do:
      "Checking that it #{if main_version?(component, update.artifact), do: "runs", else: "has"} #{brings(component, update)}"

  defp done_text(component, update), do: "Done once the component reports #{brings(component, update)}"

  # "Couldn't download it on attempt 2"
  defp try_text(%ComponentStatus{reason: reason, attempt: nil}), do: reason_label(reason)
  defp try_text(%ComponentStatus{reason: reason, attempt: attempt}), do: "#{reason_label(reason)} on attempt #{attempt}"

  attr(:row, :map, required: true)

  @doc ~S|The component's version, or "2.6.0 → 2.6.1" while an update to it is going.|
  def versions(assigns) do
    assigns = assign(assigns, :change, change(assigns.row))

    ~H"""
    <%= case @change do %>
      <% nil -> %>
        <span class="block truncate">{DeviceComponent.version(@row.component) || "—"}</span>
      <% {from, to} -> %>
        <%!-- Short of room, the old version gives way before the new one. --%>
        <span class="flex min-w-0 items-center gap-1.5" title={"#{from || "—"} → #{to}"}>
          <span class="min-w-3 shrink-99 truncate text-content-faint">{from || "—"}</span>
          <span class="lucide-arrow-right--bold size-3 text-line-strong" aria-hidden="true"></span>
          <span class="sr-only">to</span>
          <span class="min-w-0 truncate">{to}</span>
        </span>
    <% end %>
    """
  end

  attr(:update, :any, required: true)
  attr(:away, :atom, default: nil)
  attr(:class, :any, required: true, doc: "the bar's width and its track's colour")

  @doc "A thin bar with how far a download or an install has got beside it, where the device said."
  def progress_line(assigns) do
    assigns = assign(assigns, :percent, progress(assigns.update))

    ~H"""
    <span :if={@percent} class="flex min-w-0 items-center gap-2">
      <.bar percent={@percent} away={@away} class={["h-0.75", @class]} />
      <span class="shrink-0 font-mono text-2xs/3 text-content-muted">{@percent}%</span>
    </span>
    """
  end

  attr(:row, :map, required: true)
  attr(:away, :atom, default: nil)
  attr(:time_zone, :string, required: true)

  @doc "How a card's component's update is going: a bar and when it began, or its note and what that means."
  def card_update(assigns) do
    %{update: update, status: status} = row = assigns.row

    under =
      case status do
        :failed -> not_installed(row)
        :retrying -> started(update.status)
        _other -> nil
      end

    assigns =
      assign(assigns,
        note?: note?(row),
        percent: progress(update),
        started: if(status in [:downloading, :installing], do: started(update.status)),
        under: under
      )

    ~H"""
    <div :if={@note? || @percent || @started} class="flex min-w-0 flex-col gap-2">
      <div :if={@note?} class="flex min-w-0 flex-col gap-0.5">
        <.note row={@row} away={@away} time_zone={@time_zone} />
        <span :if={@under} class="truncate text-xs text-content-faint">{@under}</span>
      </div>
      <.bar :if={@percent} percent={@percent} away={@away} class={["h-1", if(@away, do: "bg-line-subtle", else: "bg-notice-soft")]} />
      <div :if={@percent || @started} class="flex justify-between gap-3 text-xs">
        <span class="truncate text-content-faint">{@started}</span>
        <span :if={@percent} class="font-mono text-content-muted">{@percent}%</span>
      </div>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:at, :any, required: true)
  attr(:class, :any, default: nil)
  slot(:inner_block, required: true, doc: "what comes before the time")

  @doc "When the device last said anything about its components, kept current by the browser."
  def reported(assigns) do
    ~H"""
    <span :if={@at} id={@id} class={["text-xs text-content-faint", @class]}>
      {render_slot(@inner_block)}
      <time id={"#{@id}-at"} phx-hook="UpdatingTimeAgo" datetime={@at |> DateTime.truncate(:second) |> DateTime.to_iso8601()}>{ago(@at)}</time>
    </span>
    """
  end

  ## In the side panel

  attr(:row, :map, required: true)
  attr(:away, :atom, default: nil)

  @doc "The component's status beside its name in the panel: a dot in the status's colour."
  def headline_dot(assigns) do
    ~H"""
    <span class={["size-2 shrink-0 rounded-full", headline_dot_color(@row.status, @away)]} aria-hidden="true"></span>
    """
  end

  defp headline_dot_color(:missing, _away), do: "border border-content-faint"
  defp headline_dot_color(:failed, _away), do: "bg-alert"
  defp headline_dot_color(_status, away) when away != nil, do: "bg-content-faint"
  defp headline_dot_color(:working, _away), do: "bg-status-online"
  defp headline_dot_color(:retrying, _away), do: "bg-warning"
  defp headline_dot_color(status, _away) when status in [:queued, :waiting], do: "bg-content-faint"
  defp headline_dot_color(_status, _away), do: "bg-notice"

  attr(:row, :map, required: true)
  attr(:away, :atom, default: nil)

  @doc ~S|The component's status in words, under its name in the panel: "Downloading 2.6.1".|
  def headline(%{row: %{status: :missing}} = assigns) do
    ~H"""
    <span><span class="font-medium text-content-body">Missing</span> for {for_how_long(@row.component.missing_since)}</span>
    """
  end

  def headline(assigns) do
    ~H"""
    <span class={["font-medium", headline_color(@row.status, @away)]}>{headline_text(@row)}</span>
    """
  end

  defp headline_color(:failed, _away), do: "text-alert-content"
  defp headline_color(status, away) when away != nil or status in [:queued, :waiting], do: "text-content-body"
  defp headline_color(:working, _away), do: "text-success-content"
  defp headline_color(:retrying, _away), do: "text-warning-content"
  defp headline_color(_status, _away), do: "text-notice-content"

  defp headline_text(%{status: :queued}), do: "Queued to update"
  defp headline_text(%{status: :waiting}), do: "Waiting to update"

  defp headline_text(%{status: status} = row) when status in [:working, :failed], do: label(row)
  defp headline_text(%{component: component, update: update} = row), do: "#{label(row)} #{brings(component, update)}"

  defp label(%{status: status}), do: @pills |> Map.fetch!(status) |> elem(0)

  defp for_how_long(nil), do: "a while"
  defp for_how_long(at), do: Fleet.duration(max(DateTime.diff(DateTime.utc_now(), at), 60))

  attr(:row, :map, required: true)
  attr(:away, :atom, default: nil)
  attr(:time_zone, :string, required: true)
  attr(:retry_path, :string, default: nil, doc: "the model's page, for a member who can retry from it")

  @doc """
  The panel's account of the component's updates: those that failed, and why,
  then those still going, or that can't be confirmed.
  """
  def update_sections(assigns) do
    {failed, others} = Enum.split_with(assigns.row.updates, &(&1.state == :failed))
    assigns = assign(assigns, failed: failed, others: others)

    ~H"""
    <section :if={@failed != []} id="component-update-failed" class="flex flex-col gap-2.5 border-b border-line-default px-6 py-5 max-sm:px-4">
      <%!-- A missing component already says why it needs attention, over this. --%>
      <.update_heading
        title={if @row.status == :missing, do: "Update failed", else: "Why it needs attention"}
        class="text-alert-content"
        update={hd(@failed)}
      />
      <.failed_update :for={update <- @failed} component={@row.component} update={update} time_zone={@time_zone} retry_path={@retry_path} />
    </section>

    <section :if={@others != []} id="component-update" class="flex flex-col gap-2.5 border-b border-line-default px-6 py-5 max-sm:px-4">
      <.update_heading title="Update" class="text-content-muted" update={hd(@others)} />
      <p :if={@away} class="text-xs text-content-body">{away_note(@away)}</p>
      <.update_box :for={update <- @others} component={@row.component} update={update} away={@away} />
    </section>
    """
  end

  attr(:title, :string, required: true)
  attr(:class, :string, required: true)
  attr(:update, :map, required: true)

  defp update_heading(assigns) do
    ~H"""
    <div class="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
      <p class={["text-label font-medium uppercase", @class]}>{@title}</p>
      <p class="min-w-0 truncate text-xs text-content-faint">
        {if @update.release, do: "Sent by release #{@update.release} of #{@update.deployment_group}", else: "Sent by hand"}
      </p>
    </div>
    """
  end

  attr(:component, DeviceComponent, required: true)
  attr(:update, :map, required: true)
  attr(:time_zone, :string, required: true)
  attr(:retry_path, :string, required: true)

  defp failed_update(assigns) do
    ~H"""
    <div class="flex flex-col gap-2.5">
      <p class="text-sm/5 font-medium text-content-strong">{failure_sentence(@component, @update)}</p>
      <dl class="flex flex-col rounded border border-alert/30 bg-alert/3 text-ui/4 [&>div]:flex [&>div]:gap-3 [&>div]:px-3 [&>div]:py-2.5 [&>div:not(:last-child)]:border-b [&>div:not(:last-child)]:border-alert-soft">
        <div>
          <dt class="w-21 shrink-0 text-content-faint">Reason</dt>
          <dd class="min-w-0 font-medium text-alert-content">{failure_reason(@update.status)}</dd>
        </div>
        <div :if={is_nil(@update.status.reported_version) and @update.status.detail}>
          <dt class="w-21 shrink-0 text-content-faint">Detail</dt>
          <dd class="min-w-0 wrap-break-word text-content-strong">{@update.status.detail}</dd>
        </div>
        <div>
          <dt class="w-21 shrink-0 text-content-faint">Failed</dt>
          <dd class="min-w-0 text-content-strong">
            {time(ComponentStatus.since(@update.status), @time_zone)}{if @update.status.attempt, do: ", on attempt #{@update.status.attempt}"}
          </dd>
        </div>
      </dl>
      <div class="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1 text-xs">
        <span class="text-content-faint">The device won't try {brings(@component, @update)} again by itself.</span>
        <.link
          :if={@retry_path && @update.release}
          navigate={@retry_path}
          class="font-medium text-content-strong underline decoration-line-control underline-offset-3 hover:decoration-content-muted"
        >
          Retry from the {@component.model_name || @component.model} page
        </.link>
      </div>
    </div>
    """
  end

  defp failure_sentence(component, %{artifact: artifact}) do
    to = new_version(artifact)

    case {main_version?(component, artifact), current_version(component, artifact)} do
      {true, nil} -> "The update to #{to} failed."
      {true, from} -> "The update to #{to} failed, so it's still running #{from}."
      {false, nil} -> "The update of #{artifact.key} to #{to} failed."
      {false, from} -> "The update of #{artifact.key} to #{to} failed, so it still has #{from}."
    end
  end

  # The detail has a row of its own here, so the reason goes without it.
  defp failure_reason(%ComponentStatus{reported_version: reported} = status) when is_binary(reported),
    do: failure_text(status)

  defp failure_reason(%ComponentStatus{reason: reason}), do: reason_label(reason)

  attr(:component, DeviceComponent, required: true)
  attr(:update, :map, required: true)
  attr(:away, :atom, required: true)

  # As the Details tab shows a firmware update under way: what it's going to,
  # where it's got, and what comes next.
  defp update_box(assigns) do
    {started, next} = around(assigns.update)
    assigns = assign(assigns, percent: progress(assigns.update), started: started, next: next)

    ~H"""
    <div class={["flex flex-col gap-2 rounded px-3.5 py-3 text-xs", box_color(@update.state, @away)]}>
      <div class="flex items-center justify-between gap-3">
        <div class="flex min-w-0 items-center gap-2">
          <span class={[box_icon(@update.state), "size-3.75 shrink-0", box_text_color(@update.state, @away)]} aria-hidden="true"></span>
          <span class="truncate font-mono text-ui/4 font-semibold text-content-strong">{box_title(@component, @update)}</span>
        </div>
        <span class={["shrink-0 font-medium", box_text_color(@update.state, @away)]}>{phase(@update.state, @percent)}</span>
      </div>
      <.bar :if={@percent} percent={@percent} away={@away} class="h-1 bg-white/10 light:bg-white/70" />
      <p :if={box_text(@component, @update)} class="text-ui/4.5 wrap-break-word text-content-strong">{box_text(@component, @update)}</p>
      <div :if={@started || @next} class="flex flex-wrap justify-between gap-x-3 gap-y-0.5 text-content-muted">
        <span :if={@started}>{@started}</span>
        <span :if={@next} class="ml-auto">{@next}</span>
      </div>
    </div>
    """
  end

  defp box_color(state, _away) when state in [:queued, :waiting, :unconfirmed],
    do: "border border-line-default bg-surface"

  defp box_color(_state, away) when away != nil, do: "border border-line-default bg-surface-muted"
  defp box_color(:retrying, _away), do: "border border-warning/40 bg-warning/5"
  defp box_color(_state, _away), do: "bg-notice-soft"

  defp box_text_color(state, away) when away != nil or state in [:queued, :waiting, :unconfirmed],
    do: "text-content-body"

  defp box_text_color(:retrying, _away), do: "text-warning-content"
  defp box_text_color(_state, _away), do: "text-notice-content"

  defp box_icon(state) when state in [:queued, :waiting], do: "lucide-clock--bold"
  defp box_icon(:retrying), do: "lucide-rotate-cw--bold"
  defp box_icon(_state), do: "lucide-download--bold"

  defp box_title(component, update) do
    verb = if update.state == :unconfirmed, do: "Updated", else: "Updating"
    key = if main_version?(component, update.artifact), do: "", else: " #{update.artifact.key}"

    "#{verb}#{key} to #{new_version(update.artifact)}"
  end

  defp phase(:unconfirmed, _percent), do: "Can't confirm"
  defp phase(state, nil), do: label(%{status: state})
  defp phase(state, percent), do: "#{label(%{status: state})} · #{percent}%"

  defp box_text(component, update) do
    case update.state do
      :queued ->
        "Starts when the updates ahead of it finish"

      :waiting ->
        waiting_text(update)

      :installed ->
        done_text(component, update)

      :retrying ->
        retrying_text(update.status)

      :unconfirmed ->
        "The device installed #{new_version(update.artifact)}, but the component doesn't report a version to check"

      _downloading_or_installing ->
        nil
    end
  end

  defp retrying_text(%ComponentStatus{detail: nil} = status), do: try_text(status)
  defp retrying_text(%ComponentStatus{detail: detail} = status), do: "#{try_text(status)}: #{detail}"

  # When it began, and what comes next. A row a node on an earlier release
  # wrote doesn't say when.
  defp around(%{state: state, status: status}) do
    case state do
      :downloading -> {started(status), "Then installs"}
      :installing -> {started(status), "Then reports its version"}
      :waiting -> {waited(status), "Then downloads and installs"}
      :retrying -> {started(status), "The device decides when to try again"}
      :installed -> {started(status), nil}
      _queued_or_unconfirmed -> {nil, nil}
    end
  end

  defp started(%ComponentStatus{started_at: nil}), do: nil
  defp started(%ComponentStatus{started_at: at}), do: "Started #{ago(at)}"

  defp waited(%ComponentStatus{status_since: nil}), do: nil
  defp waited(%ComponentStatus{status_since: at}), do: "Waiting for #{for_how_long(at)}"
end
