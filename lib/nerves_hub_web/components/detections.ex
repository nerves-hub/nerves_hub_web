defmodule NervesHubWeb.Components.Detections do
  @moduledoc """
  The Health signals page's Detections tab: every kind of detection a
  member may see, in one list (`NervesHub.HealthDetections.DetectionList`).

  A rail of kinds sits beside the list, each with how many are open and a
  bar split by what they do to health; picking one narrows the list to it
  and brings that kind's own tools, which the page passes in as slots. On a
  phone the rail is a row of kinds that scrolls sideways, and the filters
  are a sheet.

  Open, the list is split by what each detection does to its device's
  health (Making devices Unhealthy, Making devices Warning, Don't count
  toward health, Not confirmed yet), or by device under each device's
  status. Ended, it's the last 30 days by the day each ended, newest first,
  each saying how it ended and what it did to health while it was open.

  `NervesHubWeb.Live.Product.HealthSignals` reads it all and handles the
  events; these only draw.
  """

  use NervesHubWeb, :component

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]
  import NervesHubWeb.Helpers.Authorization, only: [authorized?: 2]

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Devices.Device
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.DetectionList
  alias NervesHub.HealthDetections.Names
  alias NervesHub.HealthDetections.Status
  alias NervesHub.HealthDetections.Timeline
  alias NervesHub.Products.Product
  alias NervesHubWeb.Components.DateTimes
  alias NervesHubWeb.Components.DevicePage.HealthTimeline
  alias NervesHubWeb.Components.FlappingConnections
  alias NervesHubWeb.Components.Outliers, as: OutliersView
  alias Phoenix.LiveView.JS

  # Failing updates are drawn over two weeks, as their own list draws them,
  # since a device can go days between updates. Every other kind is drawn
  # over a day.
  @strip_hours 24
  @failing_strip_days 14

  ## Names

  @doc "A kind's name, as the rail and a picked kind's header say it."
  @spec kind_label(DetectionList.kind()) :: String.t()
  def kind_label(:threshold), do: "Thresholds"
  def kind_label(:alarm), do: "Alarms"
  def kind_label(:update_failure), do: "Failing updates"
  def kind_label(:flapping), do: "Flapping connections"
  def kind_label(:anomaly), do: "Anomalies"
  def kind_label(:outlier), do: "Outliers"

  # "3 failing updates", "1 anomaly".
  defp kind_count(:threshold, count), do: count_noun(count, "threshold", "thresholds")
  defp kind_count(:alarm, count), do: count_noun(count, "alarm", "alarms")
  defp kind_count(:update_failure, count), do: count_noun(count, "failing update", "failing updates")
  defp kind_count(:flapping, count), do: count_noun(count, "flapping connection", "flapping connections")
  defp kind_count(:anomaly, count), do: count_noun(count, "anomaly", "anomalies")
  defp kind_count(:outlier, count), do: count_noun(count, "outlier", "outliers")

  # What a row says it is, before its detail.
  defp row_kind(:threshold), do: "Threshold"
  defp row_kind(:alarm), do: "Alarm"
  defp row_kind(:update_failure), do: "Failing update"
  defp row_kind(:flapping), do: "Flapping connection"
  defp row_kind(:anomaly), do: "Anomaly"
  defp row_kind(:outlier), do: "Outlier"

  @doc "The square a kind is marked with: the status colours for thresholds, else the kind's own."
  @spec mark_class(DetectionList.kind()) :: String.t()
  def mark_class(:threshold), do: "bg-[linear-gradient(90deg,var(--color-warning)_50%,var(--color-alert)_50%)]"
  def mark_class(:alarm), do: "bg-alarm"
  def mark_class(:update_failure), do: "bg-update-failure"
  def mark_class(:flapping), do: "bg-flapping"
  def mark_class(:anomaly), do: "bg-anomaly"
  def mark_class(:outlier), do: "bg-outlier"

  defp hatch_class(:alarm), do: "alarm-hatch inset-ring inset-ring-alarm"
  defp hatch_class(:update_failure), do: "update-failure-hatch inset-ring inset-ring-update-failure"
  defp hatch_class(:flapping), do: "flapping-hatch inset-ring inset-ring-flapping"
  defp hatch_class(:anomaly), do: "anomaly-hatch inset-ring inset-ring-anomaly"
  defp hatch_class(:outlier), do: "outlier-hatch inset-ring inset-ring-outlier"
  defp hatch_class(_kind), do: "bg-surface-muted inset-ring inset-ring-line-strong"

  @doc """
  Whether a kind counts toward health in the product, by `counting`
  (`Status.counting/1`): thresholds always, alarms once a rule (or the
  default) counts them, any other by its setting.
  """
  @spec counts_toward_health?(DetectionList.kind(), Status.counting()) :: boolean()
  def counts_toward_health?(:threshold, _counting), do: true

  def counts_toward_health?(:alarm, %{alarms: %AlarmSettings{} = settings}) do
    settings.default != :none or
      Enum.any?(settings.rules, &(not &1.ignore and &1.counts_as != :none))
  end

  def counts_toward_health?(kind, counting), do: Map.get(counting, kind, :none) != :none

  ## The page

  attr(:id, :string, required: true)
  attr(:view, :atom, required: true, values: [:open, :ended])
  attr(:group, :atom, required: true, values: [:detection, :device, :firmware, :alarm, :live])
  attr(:filters, :map, required: true, doc: "as `DetectionList` takes them")
  attr(:data, :map, required: true, doc: "what the page read: `rail`, `summary`, `totals`, `facets` and `list`")
  attr(:expanded, :list, default: [], doc: "the sections, statuses or days shown in full")
  attr(:counting, :map, required: true, doc: "`Status.counting/1` of the product")
  attr(:labels, :map, default: %{}, doc: "the product's labels for its metrics")
  attr(:last_day, :any, default: %{}, doc: "each anomaly's last day, by device and metric, while anomalies are picked")
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)
  attr(:path, :any, required: true, doc: "the tab's URL with some of its params changed, given them")
  attr(:settings_path, :any, required: true, doc: "a section of the Settings tab, given its name")

  attr(:live_summary, :string,
    default: nil,
    doc: "for a kind listed as it's found rather than kept as detections, what the header says in place of its counts"
  )

  attr(:apart, :list, default: [], doc: "the kinds the rail counts that aren't detections, which are picked alone")

  attr(:selection, :map,
    default: nil,
    doc:
      "while the open list is By detection, `%{selected: MapSet, selectable: %{ids: [{id, section}], more?: boolean} | nil, selecting?: boolean}`"
  )

  slot(:above, doc: "the own tools of the one kind picked alone, over the list")
  slot(:grouped, doc: "the own grouping of the one kind picked alone, in place of the list")
  slot(:footnote, doc: "what the one kind picked alone counts, under the list")

  def page(assigns) do
    assigns = assign(assigns, :selection, selection(assigns.selection, assigns.filters, assigns.current_scope))

    ~H"""
    <div id={@id} class="flex flex-col gap-4 px-6 pt-5 pb-8 max-sm:gap-3 max-sm:px-4 max-sm:pt-4">
      <.header
        view={@view}
        group={@group}
        kind={@filters.kind}
        summary={@data.summary}
        totals={@data.totals}
        live_summary={@live_summary}
        path={@path}
        settings_path={@settings_path}
      />

      <.filter_bar
        :if={is_nil(@live_summary)}
        view={@view}
        filters={@filters}
        facets={@data.facets}
        summary={@data.summary}
        grouped?={@group in [:firmware, :alarm]}
        labels={@labels}
        selection={@selection}
        path={@path}
        settings_path={@settings_path}
      />

      <div class="flex items-start gap-5 @max-5xl:flex-col @max-5xl:items-stretch @max-5xl:gap-3">
        <.rail
          view={@view}
          group={@group}
          kinds={@filters.kinds}
          picked={@filters.picked}
          rail={@data.rail}
          apart={@apart}
          counting={@counting}
          path={@path}
          settings_path={@settings_path}
        />

        <div class="flex min-w-0 flex-1 flex-col gap-4 @max-5xl:w-full">
          {render_slot(@above)}

          <%= if @grouped != [] do %>
            <%!-- The cards size their columns by the room they get. --%>
            <div class="@container">{render_slot(@grouped)}</div>
          <% else %>
            <%= case @data.list do %>
              <% {:sections, sections} -> %>
                <.sections
                  sections={sections}
                  selection={@selection}
                  expanded={@expanded}
                  kind={@filters.kind}
                  picked={@filters.picked}
                  filtered?={filtered?(@filters)}
                  rail={@data.rail}
                  counting={@counting}
                  labels={@labels}
                  last_day={@last_day}
                  now={@now}
                  time_zone={@time_zone}
                  current_scope={@current_scope}
                  path={@path}
                  settings_path={@settings_path}
                />
              <% {:devices, statuses} -> %>
                <.devices
                  statuses={statuses}
                  expanded={@expanded}
                  kind={@filters.kind}
                  picked={@filters.picked}
                  filtered?={filtered?(@filters)}
                  counting={@counting}
                  labels={@labels}
                  now={@now}
                  time_zone={@time_zone}
                  current_scope={@current_scope}
                  path={@path}
                />
              <% {:days, days} -> %>
                <.days
                  days={days}
                  expanded={@expanded}
                  total={@data.summary.total}
                  filtered?={filtered?(@filters)}
                  counting={@counting}
                  labels={@labels}
                  now={@now}
                  time_zone={@time_zone}
                  current_scope={@current_scope}
                  path={@path}
                />
              <% {:ended_devices, ended} -> %>
                <.ended_devices
                  ended={ended}
                  expanded={@expanded}
                  filtered?={filtered?(@filters)}
                  counting={@counting}
                  labels={@labels}
                  now={@now}
                  time_zone={@time_zone}
                  current_scope={@current_scope}
                  path={@path}
                />
            <% end %>
          <% end %>

          {render_slot(@footnote)}
        </div>
      </div>
    </div>
    """
  end

  @doc false
  # Whether anything narrows the list but the kinds: what an empty list
  # says depends on it.
  def filtered?(filters), do: Enum.any?([:health, :detail, :firmware, :search], &(filters[&1] not in [nil, ""]))

  # The selection, with what it takes to draw it, while the member may
  # dismiss any kind listed: `check?` is whether a phone shows the
  # checkboxes, which it does only while selecting.
  defp selection(nil, _filters, _scope), do: nil

  defp selection(selection, filters, scope) do
    may? = Enum.any?(filters.kinds, &may_dismiss?(&1, scope))
    selected = MapSet.size(selection.selected)

    if may? do
      selection
      |> Map.put(:count, selected)
      |> Map.put(:check?, selection.selecting? or selected > 0)
      |> Map.put(:takes, takes(selection.selectable))
    end
  end

  # Where more are listed than a selection takes, the IDs of those it does,
  # so the rest show no checkbox; nil where it takes every one.
  defp takes(%{more?: true, ids: ids}), do: MapSet.new(ids, &elem(&1, 0))
  defp takes(_selectable), do: nil

  defp may_dismiss?(kind, scope), do: authorized?(HealthDetections.dismiss_permission(%Detection{kind: kind}), scope)

  ## Header

  attr(:view, :atom, required: true)
  attr(:group, :atom, required: true)
  attr(:kind, :atom, default: nil)
  attr(:summary, :map, required: true)
  attr(:totals, :map, required: true)
  attr(:live_summary, :string, default: nil)
  attr(:path, :any, required: true)
  attr(:settings_path, :any, required: true)

  defp header(assigns) do
    ~H"""
    <div class="flex items-end justify-between gap-4 @max-4xl:flex-col @max-4xl:items-stretch @max-4xl:gap-3">
      <div class="flex min-w-0 flex-col gap-1">
        <h2 class="text-section-title text-content-strong">{if @kind, do: kind_label(@kind), else: "Detections"}</h2>
        <p id="detections-summary" class="text-ui text-content-body">
          <%= if @live_summary do %>
            {@live_summary}
          <% else %>
            <.summary view={@view} kind={@kind} summary={@summary} />
          <% end %>
          <%= if @kind do %>
            ·
            <.link patch={@settings_path.(settings_section(@kind))} class="font-medium text-primary hover:underline light:text-indigo-600">
              {kind_label(@kind)} settings
            </.link>
          <% end %>
        </p>
      </div>

      <div :if={is_nil(@live_summary)} class="flex shrink-0 items-center gap-2 max-sm:w-full">
        <nav aria-label="Group" class="flex rounded border border-line-control bg-surface-raised max-sm:flex-1">
          <.link
            :for={{group, label, icon} <- groups(@kind)}
            id={"detections-group-#{group}"}
            patch={@path.(%{"group" => group_param(group)})}
            aria-current={if @group == group, do: "true"}
            class="flex h-7.5 items-center gap-1.5 border-r border-line-control px-2.5 text-xs whitespace-nowrap text-content-body last:border-r-0 hover:text-content-strong aria-current:bg-surface-muted aria-current:font-medium aria-current:text-content-strong max-sm:flex-1 max-sm:justify-center"
          >
            <span class={[icon, "size-3.5 text-content-muted max-sm:hidden"]} aria-hidden="true"></span>
            {label}
          </.link>
        </nav>
        <nav aria-label="Open or ended" class="flex rounded border border-line-control bg-surface-raised">
          <.link
            id="detections-open"
            patch={@path.(%{"view" => nil, "group" => if(@group in [:detection, :device], do: group_param(@group))})}
            aria-current={if @view == :open, do: "true"}
            class="flex h-7.5 items-center gap-1.5 border-r border-line-control px-2.5 text-xs whitespace-nowrap text-content-body hover:text-content-strong aria-current:bg-surface-muted aria-current:font-medium aria-current:text-content-strong"
          >
            Open <span class="font-mono font-normal text-content-muted max-sm:hidden">{delimited(@totals.open)}</span>
          </.link>
          <.link
            id="detections-ended"
            patch={@path.(%{"view" => "ended", "group" => if(@group == :device, do: "device"), "health" => nil})}
            aria-current={if @view == :ended, do: "true"}
            class="flex h-7.5 items-center gap-1.5 px-2.5 text-xs whitespace-nowrap text-content-body hover:text-content-strong aria-current:bg-surface-muted aria-current:font-medium aria-current:text-content-strong"
          >
            Ended <span class="font-mono font-normal text-content-muted max-sm:hidden">{delimited(@totals.ended)}</span>
          </.link>
        </nav>
      </div>
    </div>
    """
  end

  # By detection and By device, and the kind picked's own grouping while
  # the list is open.
  defp groups(kind) do
    [{:detection, "By detection", "lucide-list"}, {:device, "By device", "lucide-cpu"}] ++
      case kind do
        :update_failure -> [{:firmware, "By firmware", "lucide-package"}]
        :alarm -> [{:alarm, "By name", "lucide-bell"}]
        _other -> []
      end
  end

  defp group_param(:detection), do: nil
  defp group_param(group), do: Atom.to_string(group)

  @doc false
  # The Settings tab's section for each kind.
  def settings_section(:threshold), do: :thresholds
  def settings_section(:alarm), do: :alarms
  def settings_section(:update_failure), do: :update_failures
  def settings_section(:flapping), do: :flapping
  def settings_section(:anomaly), do: :anomalies
  def settings_section(:outlier), do: :outliers

  attr(:view, :atom, required: true)
  attr(:kind, :atom, default: nil)
  attr(:summary, :map, required: true)

  # "109 open on 71 devices, making 15 Unhealthy and 46 Warning · 20 not
  # confirmed yet", or for one kind "8 failing updates open on 8 devices: 6
  # count as Warning, 2 not confirmed yet".
  defp summary(%{view: :ended} = assigns) do
    assigns =
      assign(assigns, :parts, [
        {assigns.summary.recovered, "recovered"},
        {assigns.summary.dismissed, "dismissed"},
        {assigns.summary.other, "ended another way"}
      ])

    ~H"""
    <span class="font-semibold text-content-strong">{delimited(@summary.total)}</span> ended in the last {DetectionList.ended_days()} days on {count_noun(@summary.devices, "device", "devices")}
    <.parts :if={@summary.total > 0} parts={@parts} separator="·" joiner=", " />
    """
  end

  defp summary(%{kind: nil} = assigns) do
    assigns =
      assign(assigns, :parts, [
        {assigns.summary.unhealthy_devices, "Unhealthy"},
        {assigns.summary.warning_devices, "Warning"}
      ])

    ~H"""
    <span class="font-semibold text-content-strong">{delimited(@summary.total)}</span>
    open on {count_noun(@summary.devices, "device", "devices")}<.parts
      parts={@parts}
      separator=", making"
      joiner=" and "
    />
    <%= if @summary.suspected > 0 do %>
      · <span class="font-semibold text-content-strong">{delimited(@summary.suspected)}</span> not confirmed yet
    <% end %>
    """
  end

  defp summary(assigns) do
    assigns = assign(assigns, :parts, kind_parts(assigns.summary))

    ~H"""
    {kind_count(@kind, @summary.total)} open on {count_noun(@summary.devices, "device", "devices")}{if @parts != [],
      do: ": " <> Enum.join(@parts, ", ")}
    """
  end

  attr(:parts, :list, required: true, doc: "`{count, words}` pairs; those counting 0 are left out")
  attr(:separator, :string, required: true)
  attr(:joiner, :string, required: true)

  # "· 3 recovered, 1 dismissed", leaving out the parts that count nothing,
  # and the separator too when every part does. Nothing comes before the
  # separator, so ", making" sits against the word before it.
  defp parts(assigns) do
    shown =
      assigns.parts
      |> Enum.reject(fn {count, _words} -> count == 0 end)
      |> Enum.with_index(fn {count, words}, index -> {if(index > 0, do: assigns.joiner, else: ""), count, words} end)

    assigns = assign(assigns, :shown, shown)

    ~H"""
    <span :if={@shown != []}>{@separator <> " "}<span :for={{before, count, words} <- @shown}>{before}<b class="font-semibold text-content-strong">{delimited(count)}</b> {words}</span></span>
    """
  end

  defp kind_parts(summary) do
    Enum.reject(
      [
        summary.unhealthy > 0 && "#{delimited(summary.unhealthy)} count as Unhealthy",
        summary.warning > 0 && "#{delimited(summary.warning)} count as Warning",
        summary.none > 0 && "#{delimited(summary.none)} don’t count",
        summary.suspected > 0 && "#{delimited(summary.suspected)} not confirmed yet"
      ],
      &(&1 == false)
    )
  end

  ## Filters

  attr(:view, :atom, required: true)
  attr(:filters, :map, required: true)
  attr(:facets, :map, required: true)
  attr(:summary, :map, required: true)
  attr(:grouped?, :boolean, default: false)
  attr(:labels, :map, default: %{})
  attr(:selection, :map, default: nil)
  attr(:path, :any, required: true)
  attr(:settings_path, :any, required: true)

  defp filter_bar(assigns) do
    assigns = assign(assigns, :narrowing, narrowing_count(assigns))

    ~H"""
    <div class="flex flex-col gap-2">
      <form id="detection-filters" phx-change="detections-filter" phx-submit="detections-filter" class="flex flex-wrap items-center gap-2">
        <.filter_select
          :if={@view == :open && !@grouped?}
          name="health"
          label="Health"
          options={health_options(@summary)}
          selected={to_param(@filters.health)}
          class="max-sm:hidden"
        />
        <.filter_select
          name="detail"
          label={detail_title(@filters.kind)}
          options={detail_options(@facets.details, @filters, @labels)}
          selected={@filters.detail}
          class="max-sm:hidden"
        />
        <.filter_select
          :if={!@grouped?}
          name="firmware"
          label="Firmware"
          options={firmware_options(@facets.firmware, @filters.firmware)}
          selected={@filters.firmware}
          class="max-sm:hidden"
        />

        <button
          type="button"
          id="detection-filters-open"
          phx-click={JS.show(to: "#detection-filters-sheet", display: "flex")}
          class="flex h-7.5 items-center gap-1.5 rounded border border-line-control bg-surface-raised px-2.5 text-xs font-medium text-content-body hover:cursor-pointer sm:hidden"
        >
          <span class="lucide-sliders-horizontal size-3.5 text-content-muted" aria-hidden="true"></span> Filters <span :if={@narrowing > 0} class="font-mono text-content-muted">{@narrowing}</span>
        </button>
        <%!-- On a phone there are no checkboxes to aim at until Select, after
              which tapping a card selects it until Done. --%>
        <button
          :if={@selection}
          type="button"
          id="detections-select"
          phx-click={if @selection.check?, do: "detection-deselect-all", else: "detection-start-selecting"}
          class="flex h-7.5 items-center rounded border border-line-control bg-surface-raised px-2.5 text-xs font-medium text-content-body hover:cursor-pointer sm:hidden"
        >
          {if @selection.check?, do: "Done", else: "Select"}
        </button>

        <label
          :if={!@grouped?}
          class="flex h-7.5 min-w-40 flex-1 items-center gap-2 rounded border border-line-control bg-surface-raised px-2.5 focus-within:border-primary"
        >
          <span class="lucide-search size-3.5 text-content-muted" aria-hidden="true"></span>
          <span class="sr-only">Search devices</span>
          <input
            type="search"
            name="search"
            value={@filters.search}
            placeholder="Search devices"
            autocomplete="off"
            phx-debounce="300"
            class="h-full min-w-0 flex-1 border-0 bg-transparent p-0 text-ui text-content-strong placeholder:text-content-muted focus:ring-0 max-sm:text-base"
          />
        </label>
      </form>

      <.sheet
        view={@view}
        filters={@filters}
        facets={@facets}
        summary={@summary}
        grouped?={@grouped?}
        labels={@labels}
        path={@path}
        settings_path={@settings_path}
      />
    </div>
    """
  end

  defp narrowing_count(assigns) do
    Enum.count([:health, :detail, :firmware], &(assigns.filters[&1] not in [nil, ""]))
  end

  attr(:name, :string, required: true)
  attr(:label, :string, required: true)
  attr(:options, :list, required: true)
  attr(:selected, :any, default: nil)
  attr(:class, :any, default: nil)
  attr(:id_prefix, :string, default: "detection-filter")

  defp filter_select(assigns) do
    ~H"""
    <label class={["grid h-7.5 grid-cols-1 rounded border border-line-control bg-surface-raised", @class]}>
      <span class="sr-only">{@label}</span>
      <select
        id={"#{@id_prefix}-#{@name}"}
        name={@name}
        class="col-start-1 row-start-1 h-full min-w-0 cursor-pointer appearance-none truncate border-0 bg-transparent bg-none py-0 pr-7 pl-2.5 text-xs font-medium text-content-body focus:ring-0"
      >
        {Phoenix.HTML.Form.options_for_select(@options, @selected || "")}
      </select>
      <span class="pointer-events-none col-start-1 row-start-1 mr-2.5 lucide-chevron-down size-3 self-center justify-self-end text-content-muted" aria-hidden="true"></span>
    </label>
    """
  end

  attr(:view, :atom, required: true)
  attr(:filters, :map, required: true)
  attr(:facets, :map, required: true)
  attr(:summary, :map, required: true)
  attr(:grouped?, :boolean, default: false)
  attr(:labels, :map, default: %{})
  attr(:path, :any, required: true)
  attr(:settings_path, :any, required: true)

  # The filters on a phone: a sheet from the bottom, health as chips with
  # their counts, and the rest as selects.
  defp sheet(assigns) do
    ~H"""
    <div id="detection-filters-sheet" style="display: none" class="fixed inset-0 z-50 flex-col justify-end sm:hidden">
      <div class="absolute inset-0 bg-black/40" phx-click={JS.hide(to: "#detection-filters-sheet")} aria-hidden="true"></div>
      <div role="dialog" aria-label="Filters" class="relative flex flex-col rounded-t-card border-t border-line-default bg-surface-raised pb-6">
        <div class="flex items-center justify-between border-b border-line-subtle px-4 py-3">
          <span class="text-card-title text-content-strong">Filters</span>
          <.link
            patch={@path.(%{"health" => nil, "detail" => nil, "firmware" => nil})}
            phx-click={JS.hide(to: "#detection-filters-sheet")}
            class="text-ui font-medium text-primary light:text-indigo-600"
          >
            Clear
          </.link>
        </div>

        <div :if={@view == :open && !@grouped?} class="flex flex-col gap-2 border-b border-line-subtle px-4 py-3">
          <span class="text-label text-content-muted uppercase">Health</span>
          <div class="flex flex-wrap gap-2">
            <.link
              :for={{section, label, dot} <- health_chips()}
              patch={@path.(%{"health" => if(@filters.health != section, do: Atom.to_string(section))})}
              aria-current={if @filters.health == section, do: "true"}
              class="flex h-7.5 items-center gap-1.5 rounded border border-line-control px-2.5 text-xs text-content-body aria-current:border-content-strong aria-current:bg-surface-muted aria-current:font-medium aria-current:text-content-strong"
            >
              <span class={["size-1.5 rounded-full", dot]} aria-hidden="true"></span>
              {label} <span class="font-mono text-content-muted">{delimited(Map.get(@summary, section, 0))}</span>
            </.link>
          </div>
        </div>

        <form id="detection-filters-narrow" phx-change="detections-filter" class="flex flex-col gap-3 px-4 py-3">
          <div class="flex flex-col gap-1.5">
            <span class="text-label text-content-muted uppercase">{detail_title(@filters.kind)}</span>
            <.filter_select
              name="detail"
              label={detail_label(@filters.kind)}
              options={detail_options(@facets.details, @filters, @labels)}
              selected={@filters.detail}
              id_prefix="detection-filter-narrow"
              class="h-10"
            />
          </div>
          <div :if={!@grouped?} class="flex flex-col gap-1.5">
            <span class="text-label text-content-muted uppercase">Firmware</span>
            <.filter_select
              name="firmware"
              label="Firmware"
              options={firmware_options(@facets.firmware, @filters.firmware)}
              selected={@filters.firmware}
              id_prefix="detection-filter-narrow"
              class="h-10"
            />
          </div>
        </form>

        <p class="px-4 pb-3 text-xs text-content-muted">
          Kinds switched off in <.link patch={@settings_path.(:health_status)} class="font-medium text-primary light:text-indigo-600">Settings</.link> aren’t in the row of kinds.
        </p>

        <div class="px-4">
          <.button style="primary" type="button" class="w-full justify-center" phx-click={JS.hide(to: "#detection-filters-sheet")}>
            {if @view == :open, do: "Show #{count_noun(@summary.total, "detection", "detections")}", else: "Done"}
          </.button>
        </div>
      </div>
    </div>
    """
  end

  defp health_chips() do
    [
      {:unhealthy, "Unhealthy", "bg-alert"},
      {:warning, "Warning", "bg-warning"},
      {:none, "Doesn’t count", "bg-content-faint"},
      {:suspected, "Not yet", "border border-content-faint"}
    ]
  end

  defp health_options(summary) do
    [
      {"Any health", ""},
      {"Making devices Unhealthy (#{delimited(summary.unhealthy)})", "unhealthy"},
      {"Making devices Warning (#{delimited(summary.warning)})", "warning"},
      {"Doesn’t count (#{delimited(summary.none)})", "none"},
      {"Not confirmed yet (#{delimited(summary.suspected)})", "suspected"}
    ]
  end

  defp detail_label(nil), do: "Any metric or alarm"
  defp detail_label(:alarm), do: "Any alarm"
  defp detail_label(:flapping), do: "Any network"
  defp detail_label(:update_failure), do: "Any firmware sent"
  defp detail_label(_metric), do: "Any metric"

  defp detail_title(nil), do: "Metric or alarm"
  defp detail_title(:alarm), do: "Alarm"
  defp detail_title(:flapping), do: "Network"
  defp detail_title(:update_failure), do: "Firmware sent"
  defp detail_title(_metric), do: "Metric"

  defp detail_options(details, filters, labels) do
    options = for detail <- details, do: {"#{detail_name(detail, labels)} (#{delimited(detail.count)})", detail.value}

    # A choice from a link that matches nothing still shows as picked.
    options =
      if filters.detail not in [nil, ""] and not Enum.any?(details, &(&1.value == filters.detail)),
        do: options ++ [{filters.detail, filters.detail}],
        else: options

    [{detail_label(filters.kind), ""} | options]
  end

  defp detail_name(%{kind: :alarm, value: value}, _labels), do: value
  defp detail_name(%{kind: :flapping, value: value}, _labels), do: FlappingConnections.interface_label(value) || value

  defp detail_name(%{kind: :update_failure} = detail, _labels),
    do: "Update to #{Names.firmware_name(%{uuid: detail.value, version: detail.version})}"

  defp detail_name(%{value: value}, labels), do: Names.metric(value, labels)

  defp firmware_options(firmware, selected) do
    options = for {version, count} <- firmware, do: {"#{version} (#{delimited(count)})", version}

    options =
      if selected not in [nil, ""] and not Enum.any?(firmware, &(elem(&1, 0) == selected)),
        do: options ++ [{selected, selected}],
        else: options

    [{"Any firmware", ""} | options]
  end

  defp to_param(nil), do: nil
  defp to_param(atom), do: Atom.to_string(atom)

  ## The rail

  attr(:view, :atom, required: true)
  attr(:group, :atom, required: true)
  attr(:kinds, :list, required: true)
  attr(:picked, :list, default: [])
  attr(:rail, :map, required: true)
  attr(:apart, :list, default: [])
  attr(:counting, :map, required: true)
  attr(:path, :any, required: true)
  attr(:settings_path, :any, required: true)

  # Each kind is picked or unpicked with a click, and every kind is listed
  # while none is.
  defp rail(assigns) do
    {counting, quiet} = Enum.split_with(assigns.kinds, &counts_toward_health?(&1, assigns.counting))
    totals = Map.new(assigns.kinds, &{&1, rail_total(assigns.rail[&1])})

    assigns =
      assigns
      |> assign(:groups, Enum.reject([{"Count toward health", counting}, {"Don’t count", quiet}], &(elem(&1, 1) == [])))
      |> assign(:totals, totals)
      |> assign(:widest, totals |> Map.values() |> Enum.max(fn -> 0 end) |> max(1))

    ~H"""
    <nav id="detection-kinds" aria-label="Kinds" class="w-53 shrink-0 @max-5xl:w-full">
      <%!-- A column beside the list, or a row of kinds that scrolls sideways where there's no room for it. --%>
      <div class="flex flex-col gap-0.5 @max-5xl:scrollbar-none @max-5xl:flex-row @max-5xl:gap-2 @max-5xl:overflow-x-auto @max-5xl:pb-1">
        <%= for {title, kinds} <- @groups do %>
          <span class="px-2.5 pt-3 pb-1 text-label text-content-muted uppercase first:pt-0 @max-5xl:hidden">{title}</span>
          <.link
            :for={kind <- kinds}
            id={"detection-kind-#{kind}"}
            patch={
              @path.(%{
                "kind" => toggle_kind(@picked, kind, @apart, @kinds),
                "detail" => nil,
                "group" => if(@group == :device, do: "device")
              })
            }
            role="button"
            aria-pressed={to_string(kind in @picked)}
            class="flex shrink-0 flex-col gap-1 rounded border-l-2 border-transparent px-2.5 py-1.5 text-ui text-content-body hover:bg-surface-muted aria-pressed:border-l-content-strong aria-pressed:bg-surface-muted aria-pressed:font-medium aria-pressed:text-content-strong @max-5xl:border @max-5xl:border-line-default @max-5xl:aria-pressed:border-content-strong"
          >
            <span class="flex items-center justify-between gap-2">
              <span class="flex items-center gap-2 whitespace-nowrap">
                <span class={["size-2 shrink-0 rounded-xs", mark_class(kind)]} aria-hidden="true"></span>
                {kind_label(kind)}
              </span>
              <span class="font-mono text-xs font-normal text-content-muted">{delimited(@totals[kind])}</span>
            </span>
            <.bar :if={@view == :open} counts={@rail[kind]} width={@totals[kind] * 100 / @widest} />
          </.link>
        <% end %>
      </div>

      <div class="mt-3 flex flex-col gap-2 border-t border-line-subtle px-2.5 pt-3 text-2xs text-content-muted @max-5xl:hidden">
        <div :if={@view == :open} class="grid grid-cols-2 gap-x-3 gap-y-1">
          <span :for={{label, class} <- legend()} class="flex items-center gap-1.5">
            <span class={["h-0.75 w-2.5 rounded-full", class]} aria-hidden="true"></span>{label}
          </span>
        </div>
        <p>
          Kinds switched off aren’t listed. <.link patch={@settings_path.(:health_status)} class="font-medium text-primary hover:underline light:text-indigo-600">Settings</.link>
        </p>
      </div>
    </nav>
    """
  end

  # The kinds picked once `kind` is picked or unpicked, as the URL has them.
  # A kind listed apart isn't detections, so it's picked alone: picking it,
  # or another kind while it's picked, leaves only the one.
  defp toggle_kind(picked, kind, apart, kinds) do
    picked =
      cond do
        kind in picked -> picked -- [kind]
        kind in apart -> [kind]
        true -> [kind | picked -- apart]
      end

    case Enum.filter(kinds, &(&1 in picked)) do
      [] -> nil
      picked -> Enum.map_join(picked, ",", &Atom.to_string/1)
    end
  end

  defp rail_total(%{total: total}), do: total
  defp rail_total(count) when is_integer(count), do: count
  defp rail_total(_none), do: 0

  defp legend() do
    [
      {"Unhealthy", "bg-alert"},
      {"Warning", "bg-warning"},
      {"Doesn’t count", "bg-content-faint"},
      {"Not yet", "bg-line-strong"}
    ]
  end

  attr(:counts, :map, required: true)
  attr(:width, :any, required: true, doc: "its length, as a share of the longest")

  # A kind's open ones split by section, as long as its share of the most.
  defp bar(assigns) do
    %{counts: counts} = assigns
    total = max(counts.total, 1)

    assigns =
      assign(assigns, :parts, [
        {counts.unhealthy * 100 / total, "bg-alert"},
        {counts.warning * 100 / total, "bg-warning"},
        {counts.none * 100 / total, "bg-content-faint"},
        {counts.suspected * 100 / total, "bg-line-strong"}
      ])

    ~H"""
    <span class="flex h-0.75 gap-px overflow-hidden rounded-full" style={"width: #{Float.round(max(@width, 4.0) / 1, 1)}%"} aria-hidden="true">
      <span :for={{share, class} <- @parts} :if={share > 0} class={["h-full rounded-full", class]} style={"width: #{Float.round(share / 1, 1)}%"}></span>
    </span>
    """
  end

  ## Open, by detection

  attr(:sections, :map, required: true)
  attr(:selection, :map, default: nil)
  attr(:expanded, :list, default: [])
  attr(:kind, :atom, default: nil)
  attr(:picked, :list, default: [])
  attr(:filtered?, :boolean, default: false)
  attr(:rail, :map, required: true)
  attr(:counting, :map, required: true)
  attr(:labels, :map, default: %{})
  attr(:last_day, :any, default: %{})
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)
  attr(:path, :any, required: true)
  attr(:settings_path, :any, required: true)

  defp sections(assigns) do
    %{sections: sections, selection: selection} = assigns

    assigns =
      assigns
      |> assign(:empty?, Enum.all?(DetectionList.sections(), &(sections[&1].count == 0)))
      |> assign(:listed, DetectionList.sections() |> Enum.map(&sections[&1].count) |> Enum.sum())
      |> assign(:by_section, selectable_by_section(selection))

    ~H"""
    <.selection_line :if={@selection && @selection.check?} selection={@selection} listed={@listed} />
    <div
      id="detection-list"
      role="table"
      aria-label="Open detections"
      class="flex flex-col overflow-clip rounded-card border border-line-default bg-surface-raised max-sm:border-0 max-sm:bg-transparent"
    >
      <%= if @empty? do %>
        <.empty filtered?={@filtered?} view={:open} picked={@picked} path={@path} />
      <% else %>
        <.column_headers anomalies?={@kind == :anomaly} selection={@selection} />
        <%= for section <- DetectionList.sections(), %{count: count, rows: rows} = @sections[section], count > 0 do %>
          <div id={"detection-section-#{section}"} role="rowgroup" class="flex flex-col">
            <div class="flex min-h-8 items-center gap-2 border-t border-line-subtle bg-surface-muted px-5 text-xs first:border-t-0 max-sm:mt-2 max-sm:rounded-card max-sm:border max-sm:border-line-default max-sm:bg-surface-raised max-sm:px-3">
              <span :if={@selection} class={["mr-2 flex w-3.5 shrink-0", !@selection.check? && "max-sm:hidden"]}>
                <.checkbox
                  :if={Enum.any?(rows, &may_dismiss?(&1.detection.kind, @current_scope))}
                  id={"detection-section-#{section}-select"}
                  checked={checked(@by_section[section], @selection.selected)}
                  label={"Select all in “#{section_title(section)}”"}
                  phx-click="detection-select-section"
                  phx-value-section={section}
                />
              </span>
              <button
                type="button"
                phx-click={toggle_section(section)}
                disabled={section in [:unhealthy, :warning]}
                class="flex min-h-8 min-w-0 flex-1 items-center gap-2 py-1.5 text-left enabled:max-sm:cursor-pointer"
              >
                <span class={["size-1.5 shrink-0 rounded-full", section_dot(section)]} aria-hidden="true"></span>
                <span class="font-semibold text-content-strong">{section_title(section)}</span>
                <span class="font-mono text-content-muted">{delimited(count)}</span>
                <span class="truncate text-content-muted max-sm:hidden">{section_note(section, @kind, @rail, @counting)}</span>
                <span :if={section in [:none, :suspected]} class="ml-auto lucide-chevron-down size-3.5 text-content-muted sm:hidden" aria-hidden="true"></span>
              </button>
            </div>
            <div id={"detection-section-#{section}-rows"} class={["flex flex-col", section in [:none, :suspected] && "max-sm:hidden"]}>
              <.row
                :for={row <- rows}
                detection={row.detection}
                others={row.others}
                kind={@kind}
                selection={@selection}
                counting={@counting}
                labels={@labels}
                last_day={@last_day}
                now={@now}
                time_zone={@time_zone}
                current_scope={@current_scope}
              />
              <.show_more count={count} shown={length(rows)} expanded?={section in @expanded} value={section} label="" />
            </div>
          </div>
        <% end %>
      <% end %>
    </div>
    <.bulk_bar :if={@selection && @selection.count > 0} selection={@selection} listed={@listed} />
    """
  end

  # The selectable ones' IDs by section, while they're read.
  defp selectable_by_section(%{selectable: %{ids: ids}}), do: Enum.group_by(ids, &elem(&1, 1), &elem(&1, 0))
  defp selectable_by_section(_selection), do: %{}

  # Whether a checkbox over `ids` is ticked: all of them, some, or none.
  defp checked(nil, _selected), do: false
  defp checked([], _selected), do: false

  defp checked(ids, selected) do
    case Enum.count(ids, &MapSet.member?(selected, &1)) do
      0 -> false
      count when count == length(ids) -> true
      _some -> :some
    end
  end

  attr(:id, :string, required: true)
  attr(:checked, :any, required: true, doc: "`true`, `false` or `:some`")
  attr(:label, :string, required: true)

  attr(:passive?, :boolean,
    default: false,
    doc: "whether a click passes through to what's under it, which ticks it instead"
  )

  attr(:rest, :global)

  # A checkbox: the input is visually hidden, and the box beside it stands
  # in for it, focus ring included. Some ticked shows a dash.
  defp checkbox(assigns) do
    ~H"""
    <label class={["flex items-center", if(@passive?, do: "pointer-events-none", else: "cursor-pointer")]}>
      <input id={@id} type="checkbox" class="peer sr-only" checked={@checked != false} aria-label={@label} {@rest} />
      <span class={[
        "flex size-3.5 items-center justify-center rounded-xs border border-line-control bg-surface-raised",
        "peer-checked:border-primary peer-checked:bg-primary",
        "peer-focus-visible:outline-2 peer-focus-visible:outline-offset-2 peer-focus-visible:outline-focus-ring"
      ]}>
        <span :if={@checked == true} class="lucide-check--bold size-2.5 text-primary-content" aria-hidden="true"></span>
        <span :if={@checked == :some} class="lucide-minus--bold size-2.5 text-primary-content" aria-hidden="true"></span>
      </span>
    </label>
    """
  end

  attr(:selection, :map, required: true)
  attr(:listed, :integer, required: true)

  # Select all, as many as may be: every one listed, those of them the
  # member may dismiss, or the first #{DetectionList.most(:open)}.
  defp select_all(assigns) do
    assigns = assign(assigns, :selectable, select_all_count(assigns.selection))

    ~H"""
    <button
      :if={@selectable > @selection.count}
      type="button"
      phx-click="detection-select-all"
      class="cursor-pointer truncate text-ui/4 font-medium text-primary hover:underline light:text-indigo-600"
    >
      <%= cond do %>
        <% @selection.selectable.more? -> %>
          Select the first <span class="font-mono">{delimited(@selectable)}</span>
        <% @selectable < @listed -> %>
          Select all <span class="font-mono">{delimited(@selectable)}</span> you may dismiss
        <% true -> %>
          Select all <span class="font-mono">{delimited(@selectable)}</span>
      <% end %>
    </button>
    """
  end

  defp select_all_count(%{selectable: %{ids: ids}}), do: length(ids)
  defp select_all_count(_selection), do: 0

  attr(:selection, :map, required: true)
  attr(:listed, :integer, required: true)

  # On a phone, how many are selected and Select all, over the cards.
  defp selection_line(assigns) do
    ~H"""
    <div id="detections-selection" class="flex items-center gap-3 px-1 sm:hidden">
      <span class="text-ui/4 font-semibold whitespace-nowrap text-content-strong">
        <span class="font-mono">{delimited(@selection.count)}</span> selected
      </span>
      <.select_all selection={@selection} listed={@listed} />
    </div>
    """
  end

  attr(:selection, :map, required: true)
  attr(:listed, :integer, required: true)

  # The bar that floats at the foot of the page while any are selected:
  # how many, Select all, Dismiss and clear. On a phone it's Dismiss alone,
  # since the line over the cards says how many and Done clears them.
  defp bulk_bar(assigns) do
    ~H"""
    <div
      id="detections-bulk-bar"
      class="@container pointer-events-none fixed right-0 bottom-6 left-(--sidebar-width) z-40 flex justify-center px-4 max-sm:bottom-3 max-sm:left-0 max-sm:px-3 collapsed:left-16"
    >
      <div
        role="toolbar"
        aria-label="Selected detections"
        class="pointer-events-auto flex max-w-full items-center gap-1.5 rounded-md border border-line-control bg-surface-raised py-2 pr-2 pl-4 shadow-overlay max-sm:w-full max-sm:rounded-xl max-sm:border-zinc-800 max-sm:bg-zinc-900 max-sm:p-1.5"
      >
        <div class="mr-1.5 flex items-center gap-3 border-r border-line-default pr-3 max-sm:hidden">
          <span id="detections-selected" class="text-ui/4 font-semibold whitespace-nowrap text-content-strong">
            <span class="font-mono">{delimited(@selection.count)}</span> selected
          </span>
          <.select_all selection={@selection} listed={@listed} />
        </div>
        <.button id="detections-bulk-dismiss-open" style="primary" size="sm" phx-click="detections-bulk-open" class="max-sm:h-10 max-sm:flex-1 max-sm:justify-center">
          Dismiss <span class="font-mono sm:hidden">{delimited(@selection.count)}</span>
        </.button>
        <.button
          square
          size="sm"
          id="detections-deselect"
          class="ml-1 border-transparent shadow-none max-sm:hidden"
          aria-label="Clear selection"
          phx-click="detection-deselect-all"
        >
          <span class="lucide-x size-3.5" aria-hidden="true"></span>
        </.button>
      </div>
    </div>
    """
  end

  defp toggle_section(section) when section in [:none, :suspected],
    do: JS.toggle_class("max-sm:hidden", to: "#detection-section-#{section}-rows")

  defp toggle_section(_section), do: %JS{}

  defp section_title(:unhealthy), do: "Making devices Unhealthy"
  defp section_title(:warning), do: "Making devices Warning"
  defp section_title(:none), do: "Don’t count toward health"
  defp section_title(:suspected), do: "Not confirmed yet"

  defp section_dot(:unhealthy), do: "bg-alert"
  defp section_dot(:warning), do: "bg-warning"
  defp section_dot(:none), do: "bg-content-faint"
  defp section_dot(:suspected), do: "border border-content-faint"

  # What's in Don't count, by kind, and what Not confirmed yet waits for.
  defp section_note(:none, nil, rail, _counting) do
    kinds = for {kind, %{none: none}} <- rail, none > 0, do: kind

    case kinds do
      [] -> nil
      kinds -> "· #{kinds |> Enum.map(&String.downcase(kind_label(&1))) |> join_and()}, as set in Settings"
    end
  end

  defp section_note(:none, _kind, _rail, _counting), do: "· as set in Settings"
  defp section_note(:suspected, _kind, _rail, _counting), do: "· each counts once it’s confirmed, where its kind counts"
  defp section_note(_section, _kind, _rail, _counting), do: nil

  defp join_and([one]), do: one
  defp join_and(list), do: Enum.join(Enum.drop(list, -1), ", ") <> " and " <> List.last(list)

  attr(:anomalies?, :boolean, default: false)
  attr(:selection, :map, default: nil)

  defp column_headers(assigns) do
    ~H"""
    <div role="row" class="flex h-9 shrink-0 items-center gap-4 border-b border-line-default px-5 text-label text-content-muted uppercase @max-3xl:hidden">
      <span :if={@selection} role="columnheader" class="flex w-3.5 shrink-0">
        <.checkbox
          id="detections-select-all"
          checked={if @selection.count == 0, do: false, else: checked(Enum.map((@selection.selectable || %{ids: []}).ids, &elem(&1, 0)), @selection.selected)}
          label="Select every one listed"
          phx-click="detection-select-all"
          phx-value-toggle="true"
        />
      </span>
      <span role="columnheader" class="w-43 shrink-0">Device</span>
      <span role="columnheader" class="min-w-0 flex-1">Detection</span>
      <span role="columnheader" class="w-35 shrink-0">Stage</span>
      <span role="columnheader" class="flex w-37.5 shrink-0 justify-between @max-5xl:hidden">
        <%= if @anomalies? do %>
          Last 24 h
        <% else %>
          <span>24 h ago</span><span>Now</span>
        <% end %>
      </span>
      <span class="w-7 shrink-0"><span class="sr-only">Dismiss</span></span>
    </div>
    """
  end

  attr(:count, :integer, required: true)
  attr(:shown, :integer, required: true)
  attr(:expanded?, :boolean, required: true)
  attr(:value, :any, required: true)
  attr(:label, :string, default: "")
  attr(:view, :atom, default: :open)

  defp show_more(assigns) do
    ~H"""
    <%= cond do %>
      <% @count > @shown && !@expanded? -> %>
        <div class="border-t border-line-subtle px-5 py-2.5 max-sm:border-0 max-sm:px-1">
          <button
            type="button"
            id={"detections-show-more-#{@value}"}
            phx-click="detections-expand"
            phx-value-part={to_string(@value)}
            class="text-ui font-medium text-primary hover:cursor-pointer hover:underline light:text-indigo-600"
          >
            Show {delimited(@count - @shown)} more{@label}
          </button>
        </div>
      <% @count > @shown -> %>
        <p class="border-t border-line-subtle px-5 py-2.5 text-xs text-content-muted max-sm:border-0 max-sm:px-1">
          Showing the first {delimited(@shown)}. Narrow the list with the filters to see the rest.
        </p>
      <% true -> %>
    <% end %>
    """
  end

  attr(:detection, Detection, required: true)
  attr(:others, :integer, default: 0)
  attr(:kind, :atom, default: nil)
  attr(:selection, :map, default: nil)
  attr(:counting, :map, required: true)
  attr(:labels, :map, default: %{})
  attr(:last_day, :any, default: %{})
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  # An open detection: its device, what it is, its stage, the last day (two
  # weeks for failing updates) and Dismiss, with a checkbox while it can be
  # selected. Below `@3xl` it's a card, which on a phone selects itself
  # when tapped while selecting. Its checkbox then only shows whether it's
  # selected, so a tap on the box selects it once rather than twice.
  defp row(assigns) do
    %{detection: detection, selection: selection, current_scope: scope} = assigns

    selectable? =
      selection != nil and may_dismiss?(detection.kind, scope) and
        (selection.takes == nil or MapSet.member?(selection.takes, detection.id))

    assigns =
      assigns
      |> assign(:stage, stage(detection, assigns.time_zone))
      |> assign(:selectable?, selectable?)
      |> assign(:selected?, selectable? and MapSet.member?(selection.selected, detection.id))
      |> assign(:tap?, selectable? and selection.selecting?)
      |> assign(:check?, selection != nil and selection.check?)

    ~H"""
    <div
      id={"detection-#{@detection.id}"}
      role="row"
      phx-click={@tap? && JS.push("detection-select", value: %{id: @detection.id})}
      aria-selected={@selectable? && to_string(@selected?)}
      class={[
        "flex items-center gap-4 border-t border-line-subtle px-5 py-2.5",
        "@max-3xl:flex-wrap @max-3xl:gap-x-3 @max-3xl:gap-y-1.5",
        "max-sm:mt-2 max-sm:rounded-card max-sm:border max-sm:px-3",
        if(@selected?,
          do: "bg-primary/6 max-sm:border-primary/40",
          else: "max-sm:border-line-default max-sm:bg-surface-raised"
        ),
        @tap? && "max-sm:cursor-pointer"
      ]}
    >
      <div :if={@selection} role="cell" class={["flex w-3.5 shrink-0", !@check? && "max-sm:hidden"]}>
        <.checkbox
          :if={@selectable?}
          id={"detection-#{@detection.id}-select"}
          checked={@selected?}
          label={"Select #{HealthTimeline.name(@detection, %{})} on #{@detection.device.identifier}"}
          passive?={@tap?}
          phx-click="detection-select"
          phx-value-id={@detection.id}
        />
      </div>
      <.device_cell device={@detection.device} others={@others} fill_line?={!@selection} current_scope={@current_scope} />
      <.detection_cell detection={@detection} counting={@counting} labels={@labels} time_zone={@time_zone} now={@now} current_scope={@current_scope} />
      <div role="cell" class="flex w-35 shrink-0 flex-col gap-0.5 @max-3xl:min-w-0 @max-3xl:flex-1">
        <span class="flex items-center gap-1.5">
          <span class={["h-2 w-3.5 shrink-0 rounded-xs", @stage.mark]} aria-hidden="true"></span>
          <span class="text-xs font-medium text-content-strong">{@stage.label}</span>
          <span :if={@stage.sub} class="truncate text-2xs text-content-muted @3xl:hidden">· {@stage.sub}</span>
        </span>
        <span :if={@stage.sub} class="truncate pl-5 text-2xs text-content-muted @max-3xl:hidden">{@stage.sub}</span>
      </div>
      <div role="cell" class="w-37.5 shrink-0 @max-5xl:hidden">
        <%= if @kind == :anomaly && @detection.kind == :anomaly do %>
          <.last_day detection={@detection} last_day={@last_day} now={@now} />
        <% else %>
          <HealthTimeline.strip
            detection={@detection}
            counting={@counting}
            from={strip_from(@detection, @now)}
            until={@now}
            now={@now}
          />
        <% end %>
      </div>
      <div role="cell" class={["flex w-7 shrink-0 justify-end @max-3xl:w-auto", @check? && "max-sm:hidden"]}>
        <.dismiss detection={@detection} current_scope={@current_scope} />
      </div>
    </div>
    """
  end

  defp strip_from(%Detection{kind: :update_failure}, now), do: DateTime.add(now, -@failing_strip_days, :day)
  defp strip_from(_detection, now), do: DateTime.add(now, -@strip_hours, :hour)

  attr(:device, :any, required: true)
  attr(:others, :integer, default: 0)
  attr(:status_line, :any, default: nil, doc: "`{text, class}` under the firmware, By device")

  attr(:fill_line?, :boolean,
    default: true,
    doc: "whether a card's top line is all its own, rather than beside a checkbox"
  )

  attr(:current_scope, :any, required: true)

  defp device_cell(assigns) do
    ~H"""
    <div
      role="cell"
      class={[
        "flex w-43 shrink-0 flex-col gap-0.5 @max-3xl:flex-row @max-3xl:items-baseline @max-3xl:justify-between",
        if(@fill_line?, do: "@max-3xl:w-full", else: "@max-3xl:w-auto @max-3xl:min-w-0 @max-3xl:flex-1")
      ]}
    >
      <span class="flex min-w-0 items-center gap-1.5">
        <.link navigate={health_path(@current_scope, @device)} class="min-w-0 truncate font-mono text-ui/4 text-content-strong hover:underline">
          {@device.identifier}
        </.link>
        <span
          :if={@others > 0}
          class="shrink-0 rounded-sm bg-surface-muted px-1 font-mono text-2xs text-content-muted"
          title={"#{count_noun(@others, "other detection", "other detections")} on this device"}
        >
          +{@others}
        </span>
      </span>
      <span :if={line = firmware_line(@device)} class="truncate text-2xs text-content-muted">{line}</span>
      <span :if={@status_line} class={["truncate text-2xs", elem(@status_line, 1)]}>{elem(@status_line, 0)}</span>
    </div>
    """
  end

  attr(:detection, Detection, required: true)
  attr(:counting, :map, required: true)
  attr(:labels, :map, default: %{})
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:toward, :string, default: nil, doc: "what it counts as, By device")
  attr(:current_scope, :any, default: nil, doc: "for an outlier's link to the setting it was flagged by")

  defp detection_cell(assigns) do
    %{detection: detection, labels: labels} = assigns
    detail = detail_line(detection, labels)
    flags_at = flags_at(detection)

    assigns =
      assigns
      |> assign(:title, title(detection, labels))
      |> assign(:detail, detail)
      |> assign(:flags_at, flags_at)
      |> assign(:detail_title, Enum.join(Enum.reject([detail, flags_at && "flags at #{flags_at}"], &is_nil/1), " · "))
      |> assign(:effect, if(detection.ended_at, do: effect(detection, assigns.counting)))

    ~H"""
    <div role="cell" class="flex min-w-0 flex-1 items-start gap-2 @max-3xl:basis-full">
      <span class={["mt-1.25 size-2 shrink-0 rounded-xs", mark_class(@detection.kind)]} aria-hidden="true"></span>
      <div class="flex min-w-0 flex-col gap-0.5">
        <span class="flex min-w-0 items-baseline gap-1">
          <span class={["truncate text-ui/4.5 font-medium text-content-strong", @detection.kind == :alarm && "font-mono"]} title={@title}>{@title}</span>
          <span :if={@toward} class="shrink-0 text-2xs text-content-muted">· {@toward}</span>
        </span>
        <span class="truncate text-2xs text-content-muted" title={@detail_title}>
          {row_kind(@detection.kind)}{if @detail, do: " · #{@detail}"}
          <%= if @flags_at do %>
            ·
            <.link
              :if={@current_scope}
              patch={outlier_setting_path(@current_scope, @detection.key)}
              class="underline decoration-line-strong underline-offset-2 hover:text-content-strong"
            >flags at {@flags_at}</.link><span :if={!@current_scope}>flags at {@flags_at}</span>
          <% end %>
          <%= if @effect do %>
            · <span class={effect_class(@effect)}>{effect_text(@effect)}</span>
          <% end %>
          {if note = note(@detection), do: " · “#{note}”"}
        </span>
      </div>
    </div>
    """
  end

  attr(:detection, Detection, required: true)
  attr(:current_scope, :any, required: true)

  defp dismiss(assigns) do
    ~H"""
    <.dismiss_button
      :if={is_nil(@detection.ended_at) && authorized?(HealthDetections.dismiss_permission(@detection), @current_scope)}
      id={"detection-#{@detection.id}-dismiss"}
      detection={@detection}
      label={"Dismiss #{HealthTimeline.name(@detection, %{})} on #{@detection.device.identifier}"}
    />
    """
  end

  attr(:id, :string, required: true)
  attr(:detection, Detection, required: true)
  attr(:label, :string, required: true, doc: "what it dismisses, for a screen reader")

  @doc """
  The X on an open detection's row that opens the dialog dismissing it, as
  a notification's card has, named in a tooltip.
  """
  def dismiss_button(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      phx-click={JS.push("detection-dismiss-open", value: %{id: @detection.id})}
      aria-label={@label}
      title="Dismiss"
      class="flex size-7 shrink-0 cursor-pointer items-center justify-center rounded text-content-muted hover:bg-surface-muted hover:text-content-strong"
    >
      <span class="lucide-x size-3.5" aria-hidden="true"></span>
    </button>
    """
  end

  attr(:detection, Detection, required: true)
  attr(:last_day, :any, required: true)
  attr(:now, DateTime, required: true)

  # An anomaly's metric over the last day, over its usual range.
  defp last_day(%{last_day: :loading} = assigns) do
    ~H"""
    <span class="block h-7 w-full animate-pulse rounded-xs bg-surface-muted motion-reduce:animate-none" aria-label="Loading"></span>
    """
  end

  defp last_day(%{last_day: :failed} = assigns) do
    ~H"""
    <span class="text-xs text-content-faint" title="The last day couldn’t be read just now">—</span>
    """
  end

  defp last_day(assigns) do
    points = Map.get(assigns.last_day, {assigns.detection.device_id, assigns.detection.key}, [])
    assigns = assign(assigns, :points, points)

    ~H"""
    <.sparkline detection={@detection} points={@points} now={@now} />
    """
  end

  attr(:detection, Detection, required: true)
  attr(:points, :list, required: true, doc: "`{at, mean}`, oldest first")
  attr(:now, DateTime, required: true)

  # The last day of the metric, in the chart's blue, over its usual range,
  # with the time since it started shaded.
  defp sparkline(%{points: []} = assigns) do
    ~H"""
    <span class="text-xs text-content-faint" title="No readings in the last day">—</span>
    """
  end

  defp sparkline(assigns) do
    %{detection: detection, points: points, now: now} = assigns
    from = DateTime.add(now, -1, :day)
    values = Enum.map(points, &elem(&1, 1))
    usual_low = detection.usual_low || Enum.min(values)
    usual_high = detection.usual_high || Enum.max(values)
    low = Enum.min([usual_low | values])
    high = Enum.max([usual_high | values])
    span = max(high - low, 1.0e-9)

    x = fn at -> Float.round(min(max(DateTime.diff(at, from) / 86_400, 0.0), 1.0) * 148, 1) end
    y = fn value -> Float.round(24 - (value - low) / span * 20, 1) end

    path =
      points
      |> Enum.with_index()
      |> Enum.map_join(" ", fn {{at, value}, index} -> "#{if index == 0, do: "M", else: "L"}#{x.(at)} #{y.(value)}" end)

    {last_at, last_value} = List.last(points)
    band_top = y.(usual_high)

    assigns =
      assign(assigns,
        path: path,
        window: x.(detection.started_at),
        band_top: band_top,
        band_height: max(Float.round(y.(usual_low) - band_top, 1), 1.0),
        end_x: x.(last_at),
        end_y: y.(last_value)
      )

    ~H"""
    <svg viewBox="0 0 152 28" width="150" height="28" aria-hidden="true" class="block">
      <rect x={@window} y="0" width={148 - @window} height="28" class="fill-anomaly/8" />
      <rect x="0" y={@band_top} width="148" height={@band_height} class="fill-anomaly/18" />
      <path d={@path} fill="none" stroke-width="1.5" stroke-linejoin="round" class="stroke-(--color-chart-1)" />
      <circle cx={@end_x} cy={@end_y} r="2" class="fill-(--color-chart-1)" />
    </svg>
    """
  end

  ## Open, by device

  attr(:statuses, :map, required: true)
  attr(:expanded, :list, default: [])
  attr(:kind, :atom, default: nil)
  attr(:picked, :list, default: [])
  attr(:filtered?, :boolean, default: false)
  attr(:counting, :map, required: true)
  attr(:labels, :map, default: %{})
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)
  attr(:path, :any, required: true)

  defp devices(assigns) do
    assigns = assign(assigns, :empty?, Enum.all?(DetectionList.statuses(), &(assigns.statuses[&1].count == 0)))

    ~H"""
    <div
      id="detection-devices"
      role="table"
      aria-label="Devices with open detections"
      class="flex flex-col overflow-clip rounded-card border border-line-default bg-surface-raised max-sm:border-0 max-sm:bg-transparent"
    >
      <%= if @empty? do %>
        <.empty filtered?={@filtered?} view={:open} picked={@picked} path={@path} />
      <% else %>
        <div role="row" class="flex h-9 shrink-0 items-center gap-4 border-b border-line-default px-5 text-label text-content-muted uppercase @max-3xl:hidden">
          <span role="columnheader" class="w-43 shrink-0">Device</span>
          <span role="columnheader" class="min-w-0 flex-1">{if @kind, do: kind_label(@kind), else: "Detections"}</span>
          <span role="columnheader" class="flex w-37.5 shrink-0 justify-between @max-5xl:hidden"><span>24 h ago</span><span>Now</span></span>
          <span class="w-7 shrink-0"><span class="sr-only">Dismiss</span></span>
        </div>
        <%= for status <- DetectionList.statuses(), %{count: count, devices: devices} = @statuses[status], count > 0 do %>
          <div id={"detection-status-#{status}"} role="rowgroup" class="flex flex-col">
            <div class="flex min-h-8 items-center gap-2 border-t border-line-subtle bg-surface-muted px-5 py-1.5 text-xs first:border-t-0 max-sm:mt-2 max-sm:border-0 max-sm:bg-transparent max-sm:px-1">
              <span class={["size-1.5 shrink-0 rounded-full", status_mark(status)]} aria-hidden="true"></span>
              <span class="font-semibold text-content-strong">{status_title(status)}</span>
              <span class="text-content-muted">{count_noun(count, "device", "devices")}</span>
            </div>
            <.device_row
              :for={entry <- devices}
              entry={entry}
              counting={@counting}
              labels={@labels}
              now={@now}
              time_zone={@time_zone}
              current_scope={@current_scope}
            />
            <.show_more
              count={count}
              shown={length(devices)}
              expanded?={status in @expanded}
              value={status}
              label={" #{status_title(status)} devices"}
            />
          </div>
        <% end %>
      <% end %>
    </div>
    """
  end

  defp status_title(:unhealthy), do: "Unhealthy"
  defp status_title(:warning), do: "Warning"
  defp status_title(:healthy), do: "Still healthy"
  defp status_title(:unknown), do: "Status unknown"

  defp status_mark(:unhealthy), do: "bg-alert"
  defp status_mark(:warning), do: "bg-warning"
  defp status_mark(:healthy), do: "bg-success"
  defp status_mark(:unknown), do: "bg-content-faint"

  attr(:entry, :map, required: true)
  attr(:counting, :map, required: true)
  attr(:labels, :map, default: %{})
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  # A device under its status, each detection that matched a line of its
  # own, and what else is open on it.
  defp device_row(assigns) do
    ~H"""
    <div
      id={"detection-device-#{@entry.device.id}"}
      role="row"
      class="flex items-start gap-4 border-t border-line-subtle px-5 py-3 max-sm:mt-2 max-sm:rounded-card max-sm:border max-sm:border-line-default max-sm:bg-surface-raised max-sm:px-3 @max-3xl:flex-col @max-3xl:gap-2"
    >
      <.device_cell device={@entry.device} status_line={status_line(@entry, @time_zone)} current_scope={@current_scope} />
      <div class="flex min-w-0 flex-1 flex-col gap-2.5 @max-3xl:w-full">
        <div :for={%{detection: detection, section: section} <- @entry.detections} class="flex items-start gap-4 @max-3xl:flex-wrap @max-3xl:gap-y-1">
          <.detection_cell
            detection={detection}
            counting={@counting}
            labels={@labels}
            now={@now}
            time_zone={@time_zone}
            toward={toward_text(section)}
            current_scope={@current_scope}
          />
          <div class="w-37.5 shrink-0 pt-0.5 @max-5xl:hidden">
            <HealthTimeline.strip detection={detection} counting={@counting} from={strip_from(detection, @now)} until={@now} now={@now} />
          </div>
          <div class="flex w-7 shrink-0 justify-end @max-3xl:w-auto">
            <.dismiss detection={detection} current_scope={@current_scope} />
          </div>
        </div>
        <div :if={@entry.also != []} class="flex flex-wrap items-center gap-1.5 pl-4 text-2xs text-content-muted">
          <span>Also open:</span>
          <span
            :for={%{detection: detection, section: section} <- @entry.also}
            class="flex items-center gap-1 rounded-sm border border-line-subtle px-1.5 py-0.5 text-content-body"
          >
            <span class={["size-1.5 shrink-0 rounded-xs", mark_class(detection.kind)]} aria-hidden="true"></span>
            <span class={detection.kind == :alarm && "font-mono"}>{title(detection, @labels)}</span>
            <span class={also_class(section)}>· {toward_text(section)}</span>
          </span>
        </div>
      </div>
    </div>
    """
  end

  defp status_line(%{status: status, status_since: %DateTime{} = since}, time_zone)
       when status in [:unhealthy, :warning] do
    {"#{status_title(status)} since #{short(since, time_zone)}", "text-#{status_tone(status)}-content"}
  end

  defp status_line(_entry, _time_zone), do: nil

  defp status_tone(:unhealthy), do: "alert"
  defp status_tone(:warning), do: "warning"

  defp toward_text(:unhealthy), do: "counts as Unhealthy"
  defp toward_text(:warning), do: "counts as Warning"
  defp toward_text(:none), do: "doesn’t count"
  defp toward_text(:suspected), do: "not confirmed yet"

  defp also_class(:unhealthy), do: "text-alert-content"
  defp also_class(:warning), do: "text-warning-content"
  defp also_class(_section), do: "text-content-muted"

  ## Ended

  attr(:days, :list, required: true)
  attr(:expanded, :list, default: [])
  attr(:total, :integer, required: true)
  attr(:filtered?, :boolean, default: false)
  attr(:counting, :map, required: true)
  attr(:labels, :map, default: %{})
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)
  attr(:path, :any, required: true)

  defp days(assigns) do
    ~H"""
    <div
      id="detection-ended"
      role="table"
      aria-label="Ended detections"
      class="flex flex-col overflow-clip rounded-card border border-line-default bg-surface-raised max-sm:border-0 max-sm:bg-transparent"
    >
      <%= if @days == [] do %>
        <.empty filtered?={@filtered?} view={:ended} path={@path} />
      <% else %>
        <div class="flex items-baseline gap-2 border-b border-line-subtle px-5 py-3 max-sm:hidden">
          <span class="text-card-title text-content-strong">Ended in the last {DetectionList.ended_days()} days</span>
          <span class="text-xs text-content-muted">{delimited(@total)}, newest first</span>
        </div>
        <.ended_headers />
        <div :for={day <- @days} id={"detection-day-#{day.day}"} role="rowgroup" class="flex flex-col">
          <div class="flex min-h-8 items-center gap-2 border-t border-line-subtle bg-surface-muted px-5 py-1.5 text-xs max-sm:mt-2 max-sm:border-0 max-sm:bg-transparent max-sm:px-1">
            <span class="font-semibold text-content-strong">{ended_day(day, @time_zone)}</span>
            <span class="font-mono text-content-muted">{delimited(day.count)}</span>
          </div>
          <.ended_row
            :for={row <- day.rows}
            row={row}
            counting={@counting}
            labels={@labels}
            now={@now}
            time_zone={@time_zone}
            current_scope={@current_scope}
          />
          <.show_more count={day.count} shown={length(day.rows)} expanded?={day.day in @expanded} value={Date.to_iso8601(day.day)} />
        </div>
      <% end %>
    </div>
    """
  end

  defp ended_day(%{rows: [%{detection: %Detection{ended_at: ended_at}} | _rest]}, time_zone),
    do: DateTimes.day_label(ended_at, time_zone)

  defp ended_day(%{day: day}, _time_zone), do: Calendar.strftime(day, "%b %-d")

  defp ended_headers(assigns) do
    ~H"""
    <div role="row" class="flex h-9 shrink-0 items-center gap-4 border-t border-line-subtle px-5 text-label text-content-muted uppercase @max-3xl:hidden">
      <span role="columnheader" class="w-43 shrink-0">Device</span>
      <span role="columnheader" class="min-w-0 flex-1">Detection</span>
      <span role="columnheader" class="w-40 shrink-0">How it ended</span>
      <span class="w-24 shrink-0"><span class="sr-only">Useful</span></span>
    </div>
    """
  end

  attr(:row, :map, required: true, doc: "`%{detection:, anomaly:, reset_to:}`")
  attr(:show_device?, :boolean, default: true)
  attr(:counting, :map, required: true)
  attr(:labels, :map, default: %{})
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  defp ended_row(assigns) do
    assigns = assign(assigns, :ending, ending(assigns.row, assigns.time_zone))

    ~H"""
    <div
      id={"detection-#{@row.detection.id}"}
      role="row"
      class={[
        "flex items-center gap-4 border-t border-line-subtle px-5 py-2.5 @max-3xl:flex-wrap @max-3xl:gap-x-3 @max-3xl:gap-y-1.5",
        @show_device? && "max-sm:mt-2 max-sm:rounded-card max-sm:border max-sm:border-line-default max-sm:bg-surface-raised max-sm:px-3"
      ]}
    >
      <.device_cell :if={@show_device?} device={@row.detection.device} current_scope={@current_scope} />
      <.detection_cell detection={@row.detection} counting={@counting} labels={@labels} now={@now} time_zone={@time_zone} current_scope={@current_scope} />
      <div role="cell" class="flex w-40 shrink-0 flex-col gap-0.5 @max-3xl:min-w-0 @max-3xl:flex-1">
        <span class="flex items-center gap-1.5">
          <span class={["h-2 w-3.5 shrink-0 rounded-xs bg-surface-muted inset-ring", ended_mark(@row.detection)]} aria-hidden="true"></span>
          <span class="text-xs font-medium text-content-strong">{@ending.label}</span>
        </span>
        <span :if={@ending.sub} class="truncate pl-5 text-2xs text-content-muted">{@ending.sub}</span>
      </div>
      <div role="cell" class="flex w-24 shrink-0 justify-end @max-3xl:w-auto">
        <.useful :if={@row.anomaly} anomaly={@row.anomaly} current_scope={@current_scope} />
      </div>
    </div>
    """
  end

  defp ended_mark(%Detection{kind: :anomaly}), do: "inset-ring-anomaly-ended-edge"
  defp ended_mark(%Detection{kind: :outlier}), do: "inset-ring-outlier-ended-edge"
  defp ended_mark(%Detection{kind: :flapping}), do: "inset-ring-flapping-ended-edge"
  defp ended_mark(%Detection{kind: :update_failure}), do: "inset-ring-update-failure-ended-edge"
  defp ended_mark(%Detection{kind: :alarm}), do: "inset-ring-alarm-ended-edge"
  defp ended_mark(%Detection{}), do: "inset-ring-line-strong"

  attr(:anomaly, Anomaly, required: true)
  attr(:current_scope, :any, required: true)

  # Whether an ended anomaly was useful: what someone said, or Useful? for
  # a member who may say. A dismissed one already says what it was.
  defp useful(%{anomaly: %Anomaly{end_reason: :dismissed}} = assigns), do: ~H""

  defp useful(%{anomaly: %Anomaly{rating: rating}} = assigns) when not is_nil(rating) do
    ~H"""
    <span class="flex h-5.5 max-w-full min-w-0 items-center gap-1.25 rounded bg-surface-muted px-1.75 text-xs text-content-body">
      <span class={[if(@anomaly.rating == :useful, do: "lucide-thumbs-up", else: "lucide-thumbs-down"), "size-3.25 shrink-0 text-content-muted"]} aria-hidden="true"></span>
      <span class="truncate">{if @anomaly.rating == :useful, do: "Useful", else: "Not useful"}</span>
    </span>
    """
  end

  defp useful(assigns) do
    ~H"""
    <div :if={authorized?(:"anomaly:feedback", @current_scope)} class="relative">
      <button
        id={"detection-#{@anomaly.id}-useful"}
        type="button"
        phx-click={JS.toggle(to: "#detection-#{@anomaly.id}-rate", display: "flex")}
        class="text-xs font-medium text-primary hover:cursor-pointer hover:underline light:text-indigo-600"
      >
        Useful?
      </button>
      <div
        id={"detection-#{@anomaly.id}-rate"}
        style="display: none"
        phx-click-away={JS.hide(to: "#detection-#{@anomaly.id}-rate")}
        class="absolute top-full right-0 z-10 mt-1 flex-col gap-1 rounded-md border border-line-default bg-surface-raised p-1 shadow-card"
      >
        <button
          :for={{rating, label, icon} <- [{"useful", "Useful", "lucide-thumbs-up"}, {"not_useful", "Not useful", "lucide-thumbs-down"}]}
          type="button"
          phx-click="rate"
          phx-value-id={@anomaly.id}
          phx-value-rating={rating}
          class="flex h-7 items-center gap-1.5 rounded px-2 text-xs whitespace-nowrap text-content-body hover:cursor-pointer hover:bg-surface-muted"
        >
          <span class={[icon, "pointer-events-none size-3.25 text-content-muted"]} aria-hidden="true"></span> {label}
        </button>
      </div>
    </div>
    """
  end

  attr(:ended, :map, required: true)
  attr(:expanded, :list, default: [])
  attr(:filtered?, :boolean, default: false)
  attr(:counting, :map, required: true)
  attr(:labels, :map, default: %{})
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)
  attr(:path, :any, required: true)

  defp ended_devices(assigns) do
    ~H"""
    <div
      id="detection-ended-devices"
      role="table"
      aria-label="Devices with ended detections"
      class="flex flex-col overflow-clip rounded-card border border-line-default bg-surface-raised max-sm:border-0 max-sm:bg-transparent"
    >
      <%= if @ended.devices == [] do %>
        <.empty filtered?={@filtered?} view={:ended} path={@path} />
      <% else %>
        <div
          :for={%{device: device, rows: rows} <- @ended.devices}
          id={"detection-ended-device-#{device.id}"}
          class="flex items-start gap-4 border-t border-line-subtle px-5 py-3 first:border-t-0 max-sm:mt-2 max-sm:rounded-card max-sm:border max-sm:border-line-default max-sm:bg-surface-raised max-sm:px-3 @max-3xl:flex-col @max-3xl:gap-2"
        >
          <.device_cell device={device} current_scope={@current_scope} />
          <div class="flex min-w-0 flex-1 flex-col @max-3xl:w-full">
            <.ended_row
              :for={row <- rows}
              row={row}
              show_device?={false}
              counting={@counting}
              labels={@labels}
              now={@now}
              time_zone={@time_zone}
              current_scope={@current_scope}
            />
          </div>
        </div>
        <.show_more count={@ended.count} shown={length(@ended.devices)} expanded?={:all in @expanded} value={:all} label=" devices" />
      <% end %>
    </div>
    """
  end

  ## Empty

  attr(:filtered?, :boolean, required: true)
  attr(:view, :atom, required: true)
  attr(:picked, :list, default: [])
  attr(:path, :any, required: true)

  defp empty(%{filtered?: true} = assigns) do
    ~H"""
    <div id="detections-no-matches" class="flex flex-col items-center gap-2 px-4 py-12 text-center">
      <span class="text-sm font-medium text-content-strong">No detection matches these filters</span>
      <.link
        patch={@path.(%{"health" => nil, "detail" => nil, "firmware" => nil, "search" => nil})}
        class="text-ui font-medium text-notice-content hover:underline"
      >
        Clear filters
      </.link>
    </div>
    """
  end

  defp empty(%{view: :ended} = assigns) do
    ~H"""
    <div id="detections-none-ended" class="flex flex-col items-center gap-2 px-4 py-12 text-center">
      <span class="text-sm font-medium text-content-strong">Nothing ended in the last {DetectionList.ended_days()} days</span>
      <span class="max-w-lg text-ui text-content-muted">A detection shows here once it recovers, is dismissed or ends another way.</span>
    </div>
    """
  end

  defp empty(assigns) do
    ~H"""
    <div id="detections-none-open" class="flex flex-col items-center gap-2 px-4 py-12 text-center">
      <span class="lucide-circle-check size-7 text-success" aria-hidden="true"></span>
      <span class="text-sm font-medium text-content-strong">
        {if @picked != [], do: "No #{picked_names(@picked)} open", else: "Nothing detected right now"}
      </span>
      <span class="max-w-lg text-ui text-content-muted">Every device is clear of the detections listed here.</span>
    </div>
    """
  end

  # "thresholds, alarms or anomalies"
  defp picked_names(picked) do
    names = Enum.map(picked, &String.downcase(kind_label(&1)))

    case Enum.split(names, -1) do
      {[], [name]} -> name
      {rest, [last]} -> Enum.join(rest, ", ") <> " or " <> last
    end
  end

  ## What a row says

  @doc false
  # A detection's name, as its row leads with it.
  def title(%Detection{kind: :threshold} = detection, labels), do: Names.detection(detection, labels)
  def title(%Detection{kind: :flapping} = detection, _labels), do: Names.flapping(detection)
  def title(%Detection{kind: :update_failure} = detection, _labels), do: Names.update_failure(detection)
  def title(%Detection{kind: :anomaly, key: key}, labels), do: "#{Names.metric(key, labels)} anomaly"
  def title(%Detection{kind: :outlier, key: key}, labels), do: "Unlike its peers on #{Names.metric(key, labels)}"
  def title(%Detection{kind: :alarm, key: key}, _labels), do: key

  # What it reads now or read last, after the row's kind.
  defp detail_line(%Detection{kind: :threshold, ended_at: nil} = detection, _labels) do
    other =
      case detection.level do
        :unhealthy -> {"Warning", detection.metadata["warning"]}
        _warning -> {"Alert", detection.metadata["alert"]}
      end

    join([
      is_number(detection.latest) && "#{Names.value(detection.key, detection.latest)} now",
      match?({_, value} when is_number(value), other) &&
        "#{elem(other, 0)} at #{Names.value(detection.key, elem(other, 1))}"
    ])
  end

  defp detail_line(%Detection{kind: :threshold} = detection, _labels),
    do: if(is_number(detection.latest), do: "back to #{Names.value(detection.key, detection.latest)}")

  defp detail_line(%Detection{kind: :anomaly, key: key} = detection, _labels) do
    range? = is_number(detection.usual_low) and is_number(detection.usual_high)
    usual = if range?, do: "usually #{Anomalies.format_range(key, detection.usual_low, detection.usual_high)}"

    # Beside its range, a reading has as many decimals as the range.
    value = fn value ->
      if range?,
        do: Anomalies.format_value(key, value, detection.usual_low, detection.usual_high),
        else: Anomalies.format_value(key, value)
    end

    reading =
      cond do
        is_nil(detection.ended_at) and is_number(detection.latest) ->
          "#{value.(detection.latest)} now"

        is_number(detection.peak) ->
          "#{value.(detection.peak)} at its #{if detection.direction == :down, do: "lowest", else: "peak"}"

        true ->
          nil
      end

    join([reading, usual])
  end

  defp detail_line(%Detection{kind: :outlier, key: key} = detection, _labels) do
    if is_number(detection.latest) and is_number(detection.typical),
      do: "#{Names.value(key, detection.latest)} vs #{Names.value(key, detection.typical)} typical"
  end

  defp detail_line(%Detection{kind: :flapping} = detection, _labels) do
    usual =
      cond do
        not is_number(detection.typical) -> nil
        detection.typical == 0 -> "usually none"
        detection.typical < 1 -> "usually under 1 a day"
        true -> "usually #{round(detection.typical)} a day"
      end

    join([usual, FlappingConnections.interface_label(Detection.interface(detection))])
  end

  defp detail_line(%Detection{kind: :update_failure, end_reason: :recovered, latest: latest}, _labels)
       when is_number(latest), do: "took it on the #{FlappingConnections.ordinal(trunc(latest) + 1)} try"

  defp detail_line(%Detection{kind: :update_failure} = detection, _labels) do
    case Detection.update_failure(detection) do
      %{how: :failed, reason: reason} when is_binary(reason) and reason != "" -> "last: #{reason}"
      %{how: :reverted} -> "last: reverted after booting"
      %{how: :expired, progress: progress} when is_integer(progress) -> "last: timed out at #{progress}%"
      %{how: :expired} -> "last: timed out"
      %{how: :abandoned} -> "last: came back without it"
      _other -> nil
    end
  end

  defp detail_line(%Detection{kind: :alarm} = detection, _labels) do
    raises = round(detection.latest || 1)

    join([
      Detection.description(detection),
      raises > 1 && "raised #{Names.times(raises)}",
      # Open with the alarm cleared: it ends once the alarm stays clear.
      (is_nil(detection.ended_at) and not Detection.raised?(detection)) && "cleared"
    ])
  end

  # The setting an outlier was last flagged by, as the peers detector keeps
  # it at each hourly check: "15 points either way". Nil for one not
  # checked since the setting was kept.
  defp flags_at(%Detection{kind: :outlier, key: key, metadata: %{"setting" => %{"direction" => direction} = setting}})
       when direction in ["higher", "lower", "either"] do
    least = if is_number(setting["min_difference"]), do: setting["min_difference"]
    OutliersView.setting(key, String.to_existing_atom(direction), least)
  end

  defp flags_at(_detection), do: nil

  @doc """
  A metric's row in the Outliers section of the Health signals page's
  Settings tab, which a patch scrolls to.
  """
  @spec outlier_setting_path(map(), String.t()) :: String.t()
  def outlier_setting_path(scope, key) do
    ~p"/org/#{scope.org}/#{scope.product}/health?#{[tab: "settings", section: "outliers"]}" <>
      "#outlier-metric-" <> URI.encode(key, &URI.char_unreserved?/1)
  end

  defp join(parts) do
    case Enum.filter(parts, &is_binary/1) do
      [] -> nil
      parts -> Enum.join(parts, ", ")
    end
  end

  defp note(%Detection{end_reason: :dismissed, note: note}) when is_binary(note) and note != "", do: note
  defp note(_detection), do: nil

  # Where an open one is: a threshold by the level it's at, else confirmed
  # or suspected, and since when.
  defp stage(%Detection{kind: :threshold} = detection, time_zone) do
    level = detection.level || :warning

    since =
      detection
      |> Detection.levels()
      |> Enum.reverse()
      |> Enum.find_value(detection.started_at, fn {at, at_level} -> if at_level == level, do: at end)

    %{
      label: if(level == :unhealthy, do: "Alert level", else: "Warning level"),
      sub: "since #{short(since, time_zone)}",
      mark: if(level == :unhealthy, do: "bg-alert", else: "bg-warning")
    }
  end

  defp stage(%Detection{stage: :confirmed} = detection, time_zone),
    do: %{
      label: "Confirmed",
      sub: short(detection.confirmed_at || detection.started_at, time_zone),
      mark: mark_class(detection.kind)
    }

  defp stage(%Detection{} = detection, time_zone),
    do: %{label: "Suspected", sub: short(detection.started_at, time_zone), mark: hatch_class(detection.kind)}

  # How an ended one ended, and when, or what it was when dismissed. An
  # anomaly or outlier an update reset names the version it reset to.
  defp ending(%{detection: %Detection{end_reason: :dismissed} = detection}, _time_zone),
    do: %{
      label: "Dismissed",
      sub: if(detection.feedback == :not_a_problem, do: "Not a problem", else: "Expected change")
    }

  defp ending(%{detection: %Detection{} = detection} = row, time_zone) do
    after_text = "after #{span(DateTime.diff(detection.ended_at, detection.started_at))}"

    label =
      if detection.end_reason == :reset and is_binary(row[:reset_to]),
        do: "Updated to #{row.reset_to}",
        else: end_label(detection)

    %{label: label, sub: "#{short(detection.ended_at, time_zone)}, #{after_text}"}
  end

  defp end_label(%Detection{end_reason: :recovered}), do: "Recovered"
  defp end_label(%Detection{end_reason: :reset, kind: :update_failure}), do: "Nothing left to take"
  defp end_label(%Detection{end_reason: :reset}), do: "Reset by an update"
  defp end_label(%Detection{end_reason: :offline}), do: "Went offline"
  # An alarm is switched off by its product ignoring its name.
  defp end_label(%Detection{end_reason: :switched_off, kind: :alarm}), do: "Ignored"
  defp end_label(%Detection{end_reason: :switched_off}), do: "Switched off"
  defp end_label(%Detection{end_reason: :moved}), do: "Moved"
  defp end_label(%Detection{}), do: "Ended"

  # What an ended one did to its device's health while it was open, by what
  # its kind counts as in the product now.
  defp effect(%Detection{} = detection, counting) do
    counted = Timeline.counted(detection, counting, detection.ended_at)

    case Enum.split_with(counted, &(&1.level == :unhealthy)) do
      {[], []} -> :none
      {[], warning} -> {:warning, total_seconds(warning)}
      {unhealthy, _warning} -> {:unhealthy, total_seconds(unhealthy)}
    end
  end

  defp total_seconds(spans), do: Enum.sum_by(spans, &DateTime.diff(&1.until, &1.from))

  defp effect_text(:none), do: "didn’t count"
  defp effect_text({:unhealthy, seconds}), do: "Unhealthy for #{span(seconds)}"
  defp effect_text({:warning, seconds}), do: "Warning for #{span(seconds)}"

  defp effect_class(:none), do: nil
  defp effect_class({:unhealthy, _seconds}), do: "text-alert-content"
  defp effect_class({:warning, _seconds}), do: "text-warning-content"

  # "40 min", "7 h", "3 d".
  defp span(seconds) when seconds < 3_600, do: "#{max(round(seconds / 60), 1)} min"
  defp span(seconds) when seconds < 172_800, do: "#{round(seconds / 3_600)} h"
  defp span(seconds), do: "#{round(seconds / 86_400)} d"

  # Today's time is a time; any other day's, its date and time.
  defp short(nil, _time_zone), do: nil

  defp short(at, time_zone) do
    if DateTimes.day_label(at, time_zone) == "Today",
      do: DateTimes.to_local_string(at, time_zone, :time, false),
      else: DateTimes.to_local_string(at, time_zone, :short_datetime, false)
  end

  defp firmware_line(%{firmware_metadata: %{platform: platform, version: version}}) do
    [platform, version] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ") |> then(&if(&1 != "", do: &1))
  end

  defp firmware_line(_device), do: nil

  # A device that has moved to another product since is found under that one.
  defp health_path(scope, %Device{product: %Product{} = product} = device),
    do: ~p"/org/#{scope.org}/#{product}/devices/#{device}/health"

  defp health_path(scope, device), do: ~p"/org/#{scope.org}/#{scope.product}/devices/#{device}/health"
end
