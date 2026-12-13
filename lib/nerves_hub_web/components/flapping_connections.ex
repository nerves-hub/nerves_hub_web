defmodule NervesHubWeb.Components.FlappingConnections do
  @moduledoc """
  The Health signals page's Flapping connections tab: devices that keep
  dropping their connection and coming back (`NervesHub.HealthDetections`).

  The open ones, confirmed then suspected, each with its drops over the last
  day on a strip, and the ones that ended in the last day under them; or, in
  the Ended view, every one that ended in the last 30 days, a page at a time.
  `NervesHubWeb.Live.Product.HealthSignals` reads them and handles the
  events; these only draw.
  """

  use NervesHubWeb, :component

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]
  import NervesHubWeb.Helpers.Authorization, only: [authorized?: 2]

  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.FlappingSettings
  alias NervesHubWeb.Components.Dialog
  alias Phoenix.LiveView.JS

  # The confirmed ones listed before "Show N more".
  @confirmed_shown 10

  @day 86_400

  @doc "How many confirmed ones the open list shows before it's opened up."
  @spec confirmed_shown() :: 10
  def confirmed_shown(), do: @confirmed_shown

  ## The header

  attr(:counts, :map, required: true)
  attr(:interfaces, :list, required: true, doc: "`{interface, count}` of the open ones, most first")
  attr(:interface, :string, default: nil)
  attr(:view, :atom, required: true, values: [:open, :ended])
  attr(:open_path, :string, required: true)
  attr(:ended_path, :string, required: true)
  attr(:settings_path, :string, required: true)

  @doc "The tab's title, what's open, Open or Ended, the network filter and a link to its settings."
  def header(assigns) do
    ~H"""
    <div id="flapping-header" class="flex flex-wrap items-center justify-between gap-x-6 gap-y-3 px-6 pt-5 pb-4 max-sm:px-4 max-sm:pt-3">
      <div class="flex min-w-0 flex-col gap-1">
        <h2 class="flex items-center gap-2 text-section-title text-content-strong">
          <span class="size-2.5 shrink-0 rounded-xs bg-flapping" aria-hidden="true"></span> Flapping connections
        </h2>
        <p id="flapping-summary" class="text-xs/4.5 text-content-body">
          <span class="font-semibold text-content-strong">{delimited(@counts.confirmed)}</span>
          confirmed · <span class="font-semibold text-content-strong">{delimited(@counts.suspected)}</span>
          suspected<span :if={on_most(@interfaces, @interface)}> · {on_most(@interfaces, @interface)}</span>
        </p>
      </div>

      <form id="flapping-filters" phx-change="flapping-filter" class="flex flex-wrap items-center gap-2 max-sm:basis-full">
        <nav aria-label="Open or ended" class="flex shrink-0 rounded border border-line-control bg-surface-raised max-sm:flex-1">
          <.link
            id="flapping-view-open"
            patch={@open_path}
            aria-current={if @view == :open, do: "true"}
            class="flex h-7 items-center gap-1.5 border-r border-line-control px-2.5 text-xs whitespace-nowrap text-content-body hover:text-content-strong aria-current:bg-surface-muted aria-current:font-medium aria-current:text-content-strong max-sm:flex-1 max-sm:justify-center"
          >
            Open <span class="font-normal text-content-muted">{delimited(@counts.confirmed + @counts.suspected)}</span>
          </.link>
          <.link
            id="flapping-view-ended"
            patch={@ended_path}
            aria-current={if @view == :ended, do: "true"}
            class="flex h-7 items-center gap-1.5 px-2.5 text-xs whitespace-nowrap text-content-body hover:text-content-strong aria-current:bg-surface-muted aria-current:font-medium aria-current:text-content-strong max-sm:flex-1 max-sm:justify-center"
          >
            Ended <span class="font-normal text-content-muted">{delimited(@counts.ended_month)}</span>
          </.link>
        </nav>

        <label class="grid h-7.5 grid-cols-1 rounded border border-line-control bg-surface-raised max-sm:flex-1">
          <span class="sr-only">Connection type</span>
          <select
            name="interface"
            class="col-start-1 row-start-1 h-full cursor-pointer appearance-none border-0 bg-transparent bg-none py-0 pr-7 pl-2.5 text-xs text-content-body focus:ring-0"
          >
            {Phoenix.HTML.Form.options_for_select(interface_options(@interfaces, @interface), @interface || "")}
          </select>
          <span class="pointer-events-none col-start-1 row-start-1 mr-2.5 lucide-chevron-down size-3 self-center justify-self-end text-content-muted" aria-hidden="true"></span>
        </label>

        <.link
          id="flapping-settings-link"
          patch={@settings_path}
          class="flex h-7.5 items-center gap-1.5 rounded border border-line-control bg-surface-raised px-2.5 text-xs font-medium text-content-body hover:text-content-strong"
        >
          <span class="lucide-settings-2 size-3.5 text-content-muted" aria-hidden="true"></span> Settings
        </.link>
      </form>
    </div>
    """
  end

  # "8 of the 11 on Wi-Fi", for the network most of the open ones dropped
  # on, unless the list is narrowed to one.
  defp on_most([{interface, count} | _rest] = interfaces, nil) when is_binary(interface) do
    total = interfaces |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    if total > 1 and count * 2 > total,
      do: "#{delimited(count)} of the #{delimited(total)} on #{interface_label(interface)}"
  end

  defp on_most(_interfaces, _interface), do: nil

  defp interface_options(interfaces, selected) do
    known =
      for {interface, count} <- interfaces,
          is_binary(interface),
          do: {"#{interface_label(interface)} (#{count})", interface}

    # One picked that none of the open ones is on now, as from an old link.
    picked = if selected && !List.keymember?(known, selected, 1), do: [{interface_label(selected), selected}], else: []

    [{"Every connection type", ""} | known ++ picked]
  end

  @doc "A network's name as a person reads it: Wi-Fi, Ethernet, Cellular."
  @spec interface_label(String.t() | nil) :: String.t() | nil
  def interface_label("wifi"), do: "Wi-Fi"
  def interface_label("ethernet"), do: "Ethernet"
  def interface_label("cellular"), do: "Cellular"
  def interface_label(_unknown), do: nil

  ## The open list

  attr(:confirmed, :list, required: true)
  attr(:suspected, :list, required: true)
  attr(:show_all?, :boolean, default: false)
  attr(:settings, FlappingSettings, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  @doc "The open ones in a card: the confirmed, then the suspected under their own heading."
  def open_card(assigns) do
    assigns =
      assign(assigns,
        shown: if(assigns.show_all?, do: assigns.confirmed, else: Enum.take(assigns.confirmed, @confirmed_shown)),
        more: max(length(assigns.confirmed) - @confirmed_shown, 0)
      )

    ~H"""
    <section id="flapping-open" aria-label="Open" class="mx-6 overflow-hidden rounded-card border border-line-default bg-surface-raised max-sm:mx-4">
      <div role="table" aria-label="Open flapping connections" class="flex flex-col">
        <.column_headers />

        <.row :for={detection <- @shown} detection={detection} settings={@settings} now={@now} time_zone={@time_zone} current_scope={@current_scope} />

        <button
          :if={@more > 0 && !@show_all?}
          id="flapping-show-more"
          type="button"
          phx-click="flapping-show-all"
          class="flex h-10 items-center border-b border-line-subtle px-5 text-xs font-medium text-primary hover:cursor-pointer hover:underline light:text-indigo-600"
        >
          Show {delimited(@more)} more confirmed
        </button>

        <div
          :if={@suspected != []}
          id="flapping-not-confirmed"
          class="flex h-8 items-center gap-2 border-b border-line-subtle bg-surface-muted px-5 text-xs text-content-muted"
        >
          <span class="font-medium text-content-body">Not confirmed yet</span>
          <span>{delimited(length(@suspected))} · confirmed if still dropping {@settings.confirm_minutes} minutes after the {ordinal(@settings.drops)} drop</span>
        </div>

        <.row :for={detection <- @suspected} detection={detection} settings={@settings} now={@now} time_zone={@time_zone} current_scope={@current_scope} />

        <div :if={@confirmed == [] && @suspected == []} id="flapping-none-open" class="flex flex-col items-center gap-2 px-4 py-10 text-center">
          <span class="lucide-circle-check size-7 text-success" aria-hidden="true"></span>
          <span class="text-sm font-medium text-content-strong">No device is flapping</span>
          <span class="max-w-lg text-ui text-content-muted">
            None of these devices has dropped its connection {@settings.drops} times within {window_label(@settings.window_minutes)}.
          </span>
        </div>
      </div>
    </section>
    """
  end

  defp column_headers(assigns) do
    ~H"""
    <div
      role="row"
      class="flex h-8 shrink-0 items-center gap-4 border-b border-line-default bg-surface-muted px-5 text-label text-content-muted uppercase @max-4xl:hidden"
    >
      <span role="columnheader" class="w-47.5 shrink-0">Device</span>
      <span role="columnheader" class="w-37.5 shrink-0">Stage</span>
      <span role="columnheader" class="min-w-37.5 flex-1">Drops</span>
      <span role="columnheader" class="flex w-50 shrink-0 justify-between @max-5xl:hidden">
        <span>24 h ago</span><span>Now</span>
      </span>
      <span role="columnheader" class="w-16 shrink-0">On</span>
      <span class="w-16 shrink-0"><span class="sr-only">Actions</span></span>
    </div>
    """
  end

  ## The ended

  attr(:ended, :list, required: true)
  attr(:counts, :map, required: true)
  attr(:all_path, :string, required: true)
  attr(:settings, FlappingSettings, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  @doc "The ones that ended in the last day, in a card under the open ones."
  def recent_card(assigns) do
    ~H"""
    <section id="flapping-recent" aria-label="Ended in the last 24 hours" class="mx-6 mt-4 overflow-hidden rounded-card border border-line-default bg-surface-raised max-sm:mx-4">
      <div class="flex h-11 items-center justify-between gap-4 border-b border-line-default px-5">
        <div class="flex min-w-0 items-baseline gap-2">
          <h3 class="text-sm font-semibold text-content-strong">Ended in the last 24 hours</h3>
          <span class="truncate text-xs text-content-muted">
            {delimited(@counts.ended_day)} of {delimited(@counts.ended_month)} in 30 days
          </span>
        </div>
        <.link id="flapping-all-ended" patch={@all_path} class="shrink-0 text-xs font-medium text-primary hover:underline light:text-indigo-600">
          All ended →
        </.link>
      </div>
      <div role="table" aria-label="Ended in the last 24 hours" class="flex flex-col">
        <.row :for={detection <- @ended} detection={detection} settings={@settings} now={@now} time_zone={@time_zone} current_scope={@current_scope} />
        <p :if={@ended == []} id="flapping-none-recent" class="px-5 py-4 text-xs text-content-muted">None ended in the last 24 hours.</p>
      </div>
    </section>
    """
  end

  attr(:ended, :list, required: true)
  attr(:settings, FlappingSettings, required: true)
  attr(:filtered?, :boolean, default: false)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  @doc "The Ended view's page of the ones that ended in the last 30 days."
  def ended_card(assigns) do
    ~H"""
    <section id="flapping-ended" aria-label="Ended" class="mx-6 overflow-hidden rounded-card border border-line-default bg-surface-raised max-sm:mx-4">
      <div role="table" aria-label="Ended flapping connections" class="flex flex-col">
        <.column_headers :if={@ended != []} />
        <.row :for={detection <- @ended} detection={detection} settings={@settings} now={@now} time_zone={@time_zone} current_scope={@current_scope} />
        <div :if={@ended == []} id="flapping-none-ended" class="flex flex-col items-center gap-2 px-4 py-10 text-center">
          <span class="text-sm font-medium text-content-strong">
            {if @filtered?, do: "None on this connection type ended in the last 30 days", else: "None ended in the last 30 days"}
          </span>
          <span class="max-w-lg text-ui text-content-muted">
            One ends once its device holds a connection for {count_noun(@settings.hold_hours, "hour", "hours")}, or when someone dismisses it.
          </span>
        </div>
      </div>
    </section>
    """
  end

  ## A row

  attr(:detection, Detection, required: true)
  attr(:settings, FlappingSettings, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  defp row(assigns) do
    {label, swatch, detail} = stage(assigns.detection, assigns.settings, assigns.time_zone)
    assigns = assign(assigns, label: label, swatch: swatch, detail: detail, device: assigns.detection.device)

    ~H"""
    <div
      id={"flapping-#{@detection.id}"}
      role="row"
      class={[
        "flex h-13 items-center gap-4 border-b border-line-subtle px-5 last:border-b-0",
        "@max-4xl:h-auto @max-4xl:flex-wrap @max-4xl:gap-x-3 @max-4xl:gap-y-2 @max-4xl:py-3"
      ]}
    >
      <div role="cell" class="flex w-47.5 shrink-0 flex-col gap-0.5 @max-4xl:w-auto @max-4xl:min-w-0 @max-4xl:flex-1">
        <.link navigate={health_path(@current_scope, @device)} class="min-w-0 truncate font-mono text-ui/4 text-content-strong hover:underline">
          {@device.identifier}
        </.link>
        <span :if={firmware_line(@device)} class="truncate text-2xs text-content-muted">{firmware_line(@device)}</span>
      </div>

      <div role="cell" class="flex w-37.5 shrink-0 flex-col gap-0.5 @max-4xl:order-1 @max-4xl:w-auto">
        <span class="flex items-center gap-1.5">
          <span class={["h-2 w-3.5 shrink-0 rounded-xs", @swatch]} aria-hidden="true"></span>
          <span class="text-xs font-medium text-content-strong">{@label}</span>
        </span>
        <span :if={@detail} class="truncate pl-5 text-2xs text-content-muted">{@detail}</span>
      </div>

      <div role="cell" class="flex min-w-37.5 flex-1 flex-col gap-0.5 @max-4xl:order-1 @max-4xl:min-w-0">
        <span class="text-xs font-medium text-content-strong">{drops_text(@detection)}</span>
        <span class="truncate text-2xs text-content-muted" title={drops_detail(@detection)}>{drops_detail(@detection)}</span>
      </div>

      <div role="cell" class="w-50 shrink-0 @max-5xl:hidden">
        <.strip detection={@detection} now={@now} />
      </div>

      <div role="cell" class="w-16 shrink-0 truncate text-xs text-content-body @max-4xl:order-1 @max-4xl:w-auto">
        {interface_label(Detection.interface(@detection)) || "—"}
      </div>

      <div role="cell" class="flex w-16 shrink-0 justify-end @max-4xl:w-auto">
        <button
          :if={is_nil(@detection.ended_at) && authorized?(:"health_detection:dismiss", @current_scope)}
          id={"flapping-#{@detection.id}-dismiss"}
          type="button"
          phx-click={JS.push("flapping-dismiss-open", value: %{id: @detection.id})}
          aria-label={"Dismiss the flapping connection on #{@device.identifier}"}
          class="text-xs font-medium text-primary hover:cursor-pointer hover:underline light:text-indigo-600"
        >
          Dismiss
        </button>
      </div>
    </div>
    """
  end

  # What stage it's at or how it ended, as a label, a swatch's classes and a
  # line under it.
  defp stage(%Detection{ended_at: nil, stage: :confirmed} = detection, _settings, time_zone) do
    {"Confirmed", "bg-flapping", time(detection.confirmed_at, time_zone)}
  end

  defp stage(%Detection{ended_at: nil} = detection, settings, time_zone) do
    confirms_at = DateTime.add(detection.detected_at, settings.confirm_minutes, :minute)
    {"Suspected", "flapping-hatch inset-ring inset-ring-flapping", "confirms at #{time(confirms_at, time_zone)}"}
  end

  defp stage(%Detection{end_reason: :recovered, stage: :suspected}, _settings, _time_zone) do
    {"Ended, suspected", "flapping-ended-hatch inset-ring inset-ring-flapping-line", "never confirmed"}
  end

  defp stage(%Detection{end_reason: :recovered} = detection, settings, time_zone) do
    {"Recovered", "bg-flapping-soft inset-ring inset-ring-flapping-ended-edge",
     "held on #{settings.hold_hours} h, #{time(detection.ended_at, time_zone)}"}
  end

  defp stage(%Detection{end_reason: :dismissed} = detection, _settings, _time_zone) do
    {"Dismissed", "bg-surface-muted inset-ring inset-ring-line-strong",
     if(detection.feedback == :expected, do: "Expected change", else: "Not a problem")}
  end

  defp stage(%Detection{end_reason: :switched_off}, _settings, _time_zone) do
    {"Switched off", "bg-surface-muted inset-ring inset-ring-line-strong", "for this product"}
  end

  defp stage(%Detection{end_reason: :moved}, _settings, _time_zone) do
    {"Moved", "bg-surface-muted inset-ring inset-ring-line-strong", "to another product"}
  end

  defp stage(%Detection{}, _settings, _time_zone) do
    {"Ended", "bg-surface-muted inset-ring inset-ring-line-strong", nil}
  end

  # "14 drops in 7 h": every drop since it began, over the time from the
  # first to the last.
  defp drops_text(%Detection{latest: latest, started_at: started_at, last_outside_at: last}) do
    "#{count_noun(round(latest), "drop", "drops")} in #{span(DateTime.diff(last, started_at))}"
  end

  # "40 m" under an hour, "7 h" from one on.
  defp span(seconds) when seconds < 3_600, do: "#{max(round(seconds / 60), 1)} m"
  defp span(seconds), do: "#{round(seconds / 3_600)} h"

  defp drops_detail(%Detection{end_reason: :dismissed, note: note}) when is_binary(note), do: "“#{note}”"
  defp drops_detail(%Detection{typical: typical}) when typical == 0, do: "usually none"
  defp drops_detail(%Detection{typical: typical}) when typical < 1, do: "usually under 1 a day"
  defp drops_detail(%Detection{typical: typical}), do: "usually #{round(typical)} a day"

  # "rpi4 · 2.4.0", the device's platform and firmware version.
  defp firmware_line(%{firmware_metadata: %{platform: platform, version: version}}) do
    [platform, version] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ") |> then(&if(&1 != "", do: &1))
  end

  defp firmware_line(_device), do: nil

  # Today's time is a time; any other day's, its date and time.
  defp time(at, time_zone) do
    if day_label(at, time_zone) == "Today",
      do: to_local_string(at, time_zone, :time, false),
      else: to_local_string(at, time_zone, :short_datetime, false)
  end

  defp health_path(scope, device), do: ~p"/org/#{scope.org}/#{scope.product}/devices/#{device}/health"

  ## The strip

  attr(:detection, Detection, required: true)
  attr(:now, DateTime, required: true)

  # The last day, a tick at each drop it holds and its span shaded behind
  # them. An ended one is paler.
  defp strip(assigns) do
    %{detection: detection, now: now} = assigns
    from = DateTime.add(now, -@day)
    span_from = Enum.max([detection.started_at, from], DateTime)
    span_until = detection.ended_at || now

    assigns =
      assign(assigns,
        ended?: not is_nil(detection.ended_at),
        span:
          if(DateTime.after?(span_until, from),
            do: {share(span_from, from), max(share(span_until, from) - share(span_from, from), 0.5)}
          ),
        ticks: for(drop <- Detection.drops(detection), DateTime.compare(drop, from) != :lt, do: share(drop, from))
      )

    ~H"""
    <div class="relative h-3.5 w-50 overflow-hidden rounded-xs bg-surface-muted" aria-hidden="true">
      <span
        :if={@span}
        class={["absolute inset-y-0 inset-ring", if(@ended?, do: "bg-flapping-wash inset-ring-flapping-soft", else: "bg-flapping-wash inset-ring-flapping-line")]}
        style={"left: #{elem(@span, 0)}%; width: #{elem(@span, 1)}%"}
      ></span>
      <span
        :for={x <- @ticks}
        class={["absolute top-px h-3 -translate-x-1/2 rounded-full", if(@ended?, do: "bg-flapping-ended", else: "bg-flapping")]}
        style={"left: #{x}%; width: 1.5px"}
      ></span>
    </div>
    """
  end

  # How far through the day `at` is, as a percentage with one decimal.
  defp share(at, from), do: Float.round(min(max(DateTime.diff(at, from) / @day, 0.0), 1.0) * 100, 1)

  ## When it's off

  attr(:settings_path, :string, required: true)

  @doc "The tab where the product's members turned flapping off."
  def off(assigns) do
    ~H"""
    <div id="flapping-off" class="flex flex-col items-center gap-2 px-4 py-12 text-center">
      <span class="lucide-power-off size-7 text-content-muted" aria-hidden="true"></span>
      <span class="text-sm font-medium text-content-strong">Flapping connections are off for this product</span>
      <span class="max-w-lg text-ui text-content-muted">No device here is looked at for dropping its connection and coming back.</span>
      <.link patch={@settings_path} class="text-ui font-medium text-primary hover:underline light:text-indigo-600">Go to Settings</.link>
    </div>
    """
  end

  ## Dismissing one

  attr(:dismissing, :map, required: true, doc: "`%{detection: detection, feedback: value, note: text}`")
  attr(:settings, FlappingSettings, required: true)

  @doc "Asks what it was before dismissing one."
  def dialog(assigns) do
    ~H"""
    <Dialog.confirm id="flapping-dismiss" title="What was it?" on_cancel={JS.push("flapping-dismiss-cancel")}>
      <:subtitle>
        Flapping connection on <span class="font-mono">{@dismissing.detection.device.identifier}</span>
      </:subtitle>
      <form id="flapping-dismiss-form" phx-change="flapping-dismiss-change" phx-submit="flapping-dismiss" class="flex flex-col gap-3">
        <input type="hidden" name="detection_id" value={@dismissing.detection.id} />
        <div role="radiogroup" aria-label="What was it?" class="flex flex-col gap-1">
          <label :for={{value, title, detail} <- options()} class="flex cursor-pointer items-start gap-2.5 py-1.5">
            <span class="flex h-4.5 shrink-0 items-center">
              <input
                type="radio"
                name="feedback"
                value={value}
                checked={@dismissing.feedback == value}
                class="size-4 border-line-strong bg-surface-raised text-primary checked:border-current checked:bg-current checked:bg-none checked:inset-ring-3 checked:inset-ring-surface-raised focus:ring-0 focus:ring-offset-0 focus-visible:ring-2 focus-visible:ring-focus-ring light:text-indigo-600"
              />
            </span>
            <span class="flex flex-col gap-0.5">
              <span class="text-ui/4.5 font-medium text-content-strong">{title}</span>
              <span class="text-xs text-content-muted">{detail}</span>
            </span>
          </label>
        </div>
        <textarea
          name="note"
          phx-debounce="300"
          maxlength={Detection.note_max_length()}
          aria-label="Note"
          placeholder="Add a note (optional)"
          class="h-16 w-full resize-none rounded border border-line-control border-b-line-strong bg-surface-raised px-2.5 py-2 text-ui/4.5 text-content-strong placeholder:text-content-faint focus:border-primary focus:ring-3 focus:ring-primary/20 focus:outline-none max-sm:text-base"
        >{@dismissing.note}</textarea>
      </form>
      <:note>Not looked at again until it holds a connection for {count_noun(@settings.hold_hours, "hour", "hours")}.</:note>
      <:actions>
        <.button style="primary" type="submit" form="flapping-dismiss-form">Dismiss</.button>
      </:actions>
    </Dialog.confirm>
    """
  end

  # The answers `Anomalies.parse_feedback/1` takes, as `AnomalyDismissal`
  # gives them for anomalies, in the words of a connection rather than a
  # metric.
  defp options() do
    [
      {"expected", "Expected change", "It was meant to drop, as while someone worked on it or moved it."},
      {"not_a_problem", "Not a problem", "Nothing was wrong. It counts as a false alarm."}
    ]
  end

  ## Words

  @doc ~S|"third" for 3: the drop that raises one.|
  @spec ordinal(pos_integer()) :: String.t()
  def ordinal(2), do: "second"
  def ordinal(3), do: "third"
  def ordinal(4), do: "fourth"
  def ordinal(5), do: "fifth"
  def ordinal(6), do: "sixth"
  def ordinal(7), do: "seventh"
  def ordinal(8), do: "eighth"
  def ordinal(9), do: "ninth"
  def ordinal(10), do: "tenth"
  def ordinal(count) when rem(count, 100) in 11..13, do: "#{count}th"
  def ordinal(count) when rem(count, 10) == 1, do: "#{count}st"
  def ordinal(count) when rem(count, 10) == 2, do: "#{count}nd"
  def ordinal(count) when rem(count, 10) == 3, do: "#{count}rd"
  def ordinal(count), do: "#{count}th"

  @doc ~S|"1 hour", "30 minutes": a window as the settings name it.|
  @spec window_label(pos_integer()) :: String.t()
  def window_label(minutes) when rem(minutes, 60) == 0, do: count_noun(div(minutes, 60), "hour", "hours")
  def window_label(minutes), do: "#{minutes} minutes"
end
