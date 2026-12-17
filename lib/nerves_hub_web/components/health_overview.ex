defmodule NervesHubWeb.Components.HealthOverview do
  @moduledoc """
  The Health signals page's Overview and History tabs.

  Overview is the product's health now, from `NervesHub.HealthDetections.Overview`:
  how many devices are at each status, with the change since yesterday for
  a member who sees every device; the devices Unhealthy or Warning longest;
  and what drives them, each kind and metric with an open detection, whose
  row opens the Detections tab on the detections it counts.

  History is how it went over a period, from `NervesHub.HealthDetections.History`:
  how many devices weren't healthy at some point and how long they took to
  come back, a bar per day of the devices not healthy at their worst, and
  what each detector did. Its chart is SVG drawn on the server.
  """
  use NervesHubWeb, :component

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]

  alias NervesHub.Anomalies
  alias NervesHub.HealthDetections.Names
  alias NervesHub.HealthDetections.Overview
  alias NervesHubWeb.Components.DeviceHealth.StatusBadge
  alias NervesHubWeb.Components.DeviceSleep
  alias Phoenix.LiveView.AsyncResult

  @statuses [:unhealthy, :warning, :healthy, :unknown]

  @kind_names %{
    threshold: "thresholds",
    flapping: "flapping connections",
    update_failure: "failing updates",
    anomaly: "anomalies",
    outlier: "outliers",
    alarm: "alarms"
  }

  ## Overview

  attr(:counts, :map, required: true, doc: "from `Overview.counts/3`")
  attr(:changes, :any, required: true, doc: "an `AsyncResult` of `History.changes/3`, or nil")
  attr(:devices_path, :any, required: true, doc: "the devices list's path, given its filters")

  @doc "The four statuses, a bar of them, and what each is made of."
  def figures(assigns) do
    ~H"""
    <section id="health-figures" aria-label="Devices by status" class="flex flex-col gap-4">
      <div class="flex flex-wrap items-start gap-x-14 gap-y-5 max-sm:gap-x-8">
        <div :for={status <- statuses()} id={"health-figure-#{status}"} class="flex w-fit shrink-0 flex-col gap-1.5">
          <div class="flex items-center gap-1.5">
            <span class={["size-1.75 shrink-0 rounded-full", dot(status)]} aria-hidden="true"></span>
            <span class="text-label text-content-muted uppercase">{status_name(status)}</span>
          </div>
          <div class="flex items-baseline gap-2">
            <.link navigate={@devices_path.(%{"health_status" => Atom.to_string(status)})} class="text-figure-xl font-semibold text-content-strong hover:underline">
              {delimited(Map.fetch!(@counts, status))}
            </.link>
            <span :if={note(status, @counts, @changes)} class="text-ui/4 text-content-body">{note(status, @counts, @changes)}</span>
          </div>
          <span :if={subline(status, @counts)} class="text-xs text-content-muted">{subline(status, @counts)}</span>
        </div>
      </div>

      <div :if={@counts.total > 0} class="flex flex-col gap-2">
        <div class="flex h-2.5 gap-0.5 overflow-clip rounded-xs" aria-hidden="true">
          <span
            :for={status <- statuses()}
            :if={Map.fetch!(@counts, status) > 0}
            class={["h-full", bar(status)]}
            style={"flex-grow: #{Map.fetch!(@counts, status)}"}
          ></span>
        </div>
        <p class="text-xs text-content-muted">
          Each device counts once, under its status. A device that's offline keeps the status it last had.
        </p>
      </div>
    </section>
    """
  end

  defp statuses(), do: @statuses

  defp status_name(:unhealthy), do: "Unhealthy"
  defp status_name(:warning), do: "Warning"
  defp status_name(:healthy), do: "Healthy"
  defp status_name(:unknown), do: "Unknown"

  defp dot(:unhealthy), do: "bg-alert"
  defp dot(:warning), do: "bg-warning"
  defp dot(:healthy), do: "bg-success"
  defp dot(:unknown), do: "bg-line-strong light:bg-zinc-300"

  defp bar(:unknown), do: "bg-base-800"
  defp bar(status), do: dot(status)

  # Beside the figure: the change since yesterday for the two that aren't
  # healthy, a share of every device for healthy, and why unknown is.
  defp note(status, _counts, %AsyncResult{ok?: true, result: changes}) when status in [:unhealthy, :warning] do
    case Map.fetch!(changes, status) do
      0 -> "same as yesterday"
      change when change > 0 -> "+#{delimited(change)} since yesterday"
      change -> "−#{delimited(-change)} since yesterday"
    end
  end

  defp note(:healthy, %{total: total, healthy: healthy}, _changes) when total > 0 do
    "#{percent(healthy, total)}%"
  end

  defp note(:unknown, %{unknown: unknown}, _changes) when unknown > 0, do: "no readings yet"
  defp note(_status, _counts, _changes), do: nil

  # A share that's nonzero never shows as 0%, nor one short of every device
  # as 100%.
  defp percent(count, total) do
    share = count * 100 / total

    cond do
      count == total -> 100
      share >= 99 -> 99
      share > 0 and share < 1 -> 1
      true -> round(share)
    end
  end

  # Under the figure: what drives the devices that aren't healthy, how many
  # healthy ones have something open that doesn't count, and how many
  # unknown ones never connected.
  defp subline(status, %{drivers: drivers} = counts) when status in [:unhealthy, :warning] do
    count = Map.fetch!(counts, status)
    by_kind = Map.fetch!(drivers, status)

    cond do
      count == 0 ->
        nil

      Map.keys(by_kind) in [[], [:threshold]] ->
        "All from thresholds"

      match?([_one], Map.keys(by_kind)) and Map.values(by_kind) == [count] ->
        "All from #{@kind_names[hd(Map.keys(by_kind))]}"

      true ->
        by_kind
        |> Enum.reject(fn {kind, _count} -> kind == :threshold end)
        |> Enum.sort_by(fn {kind, count} -> {-count, Enum.find_index(Overview.kinds(), &(&1 == kind))} end)
        |> Enum.map_join(" · ", fn {kind, count} -> "#{delimited(count)} from #{@kind_names[kind]}" end)
    end
  end

  defp subline(:healthy, %{quiet: quiet}) when quiet > 0, do: "#{delimited(quiet)} with a detection that doesn't count"

  defp subline(:unknown, %{unknown: unknown, registered: unknown}) when unknown > 0, do: "Registered, never reported"

  defp subline(:unknown, %{registered: registered}) when registered > 0,
    do: "#{delimited(registered)} registered, never reported"

  defp subline(_status, _counts), do: nil

  attr(:drivers, :list, required: true, doc: "from `Overview.drivers/3`")
  attr(:settings, :any, required: true, doc: "what each kind counts as, from `Status.counting/1`")
  attr(:flapping, :boolean, required: true, doc: "whether flapping connections are looked for")
  attr(:labels, :map, default: %{}, doc: "the product's custom metric labels")
  attr(:settings_path, :string, required: true)

  attr(:detections_path, :any,
    required: true,
    doc: "the Detections tab on a driver's detections, given the driver, or nil where the tab doesn't list them"
  )

  @doc """
  Each kind and metric with an open detection, and what it does to the
  devices it's on. A row whose detections the Detections tab lists opens it
  there, its name a link stretched over the row.
  """
  def drivers_card(assigns) do
    assigns =
      assign(assigns,
        rows: Enum.map(assigns.drivers, &{&1, assigns.detections_path.(&1)}),
        widest: assigns.drivers |> Enum.map(&(&1.unhealthy + &1.warning)) |> Enum.max(fn -> 0 end),
        widest_quiet: assigns.drivers |> Enum.map(& &1.not_counted) |> Enum.max(fn -> 0 end)
      )

    ~H"""
    <section id="health-drivers" aria-labelledby="health-drivers-title" class="overflow-hidden rounded-card border border-line-default bg-surface-raised">
      <header class="flex items-end justify-between gap-4 px-5 pt-4 pb-3.5 max-sm:px-4">
        <div class="flex min-w-0 flex-col gap-1">
          <h2 id="health-drivers-title" class="text-card-title text-content-strong">What's driving it</h2>
          <p class="text-xs text-content-body">Open detections by detector and metric. What each counts as comes from Settings.</p>
        </div>
        <.link patch={@settings_path} class="shrink-0 text-xs font-medium text-primary hover:underline max-sm:hidden light:text-indigo-600">
          What counts toward health →
        </.link>
      </header>

      <div role="table" aria-labelledby="health-drivers-title">
        <div role="row" class="flex h-8 items-center gap-4 border-y border-line-subtle bg-surface-muted px-5 text-label text-content-muted uppercase max-lg:hidden">
          <span role="columnheader" class="w-75 shrink-0">Detection</span>
          <span role="columnheader" class="w-42.5 shrink-0">Counts as</span>
          <span role="columnheader" class="min-w-0 flex-1">Unhealthy · Warning devices</span>
          <span role="columnheader" class="w-37.5 shrink-0 text-right">Open, not counted</span>
        </div>

        <p :if={@drivers == []} id="health-drivers-empty" class="border-t border-line-subtle px-5 py-6 text-ui text-content-muted max-lg:border-t-0">
          Nothing open. Every device is clear of thresholds{if @flapping, do: ", flapping connections"}, failing updates and the rest.
        </p>

        <div
          :for={{driver, path} <- @rows}
          id={"health-driver-#{driver.kind}-#{driver.key || "others"}"}
          role="row"
          class={[
            "flex min-h-12 items-center gap-4 border-b border-line-subtle px-5 py-2 last:border-b-0 max-lg:flex-wrap max-lg:gap-x-3 max-lg:gap-y-2 max-lg:py-3",
            path && "relative hover:bg-surface-muted"
          ]}
        >
          <div role="cell" class="flex w-75 shrink-0 items-center gap-2.5 max-lg:w-full">
            <.swatch kind={driver.kind} />
            <div class="flex min-w-0 flex-col gap-px">
              <%!-- The link covers the row, the detail under it too, so its title is the detail's,
                    which is cut short where it's long (the names of the alarms that don't count). --%>
              <.link
                :if={path}
                patch={path}
                title={driver_detail(driver)}
                class={["truncate text-ui/4 text-content-strong after:absolute after:inset-0 hover:underline", driver.kind == :alarm && driver.key && "font-mono font-medium"]}
              >
                {driver_name(driver, @labels)}
              </.link>
              <span :if={!path} class={["truncate text-ui/4 text-content-strong", driver.kind == :alarm && driver.key && "font-mono font-medium"]}>
                {driver_name(driver, @labels)}
              </span>
              <span class={["truncate text-2xs text-content-muted", driver.kind == :alarm && !driver.key && "font-mono"]} title={!path && driver_detail(driver)}>
                {driver_detail(driver)}
              </span>
            </div>
          </div>

          <div role="cell" class="flex w-42.5 shrink-0 items-center gap-1 max-lg:w-auto">
            <.counts_as kind={driver.kind} key={driver.key} settings={@settings} />
          </div>

          <%!-- Under lg there's no column header, so the counts that aren't zero are named, the bar
                gives way to them, and None is left out. --%>
          <div
            role="cell"
            class={[
              "flex min-w-0 flex-1 items-center gap-2.5 max-lg:basis-full",
              driver.unhealthy + driver.warning == 0 && "max-lg:hidden"
            ]}
          >
            <%= if driver.unhealthy + driver.warning > 0 do %>
              <%!-- The widest row's bar is 240px, and the counts follow each bar's end. --%>
              <span class="flex h-2 max-w-[60%] shrink-0 gap-px max-lg:min-w-0 max-lg:shrink" aria-hidden="true">
                <span :if={driver.unhealthy > 0} class="h-2 min-w-0.5 rounded-[1px] bg-alert" style={"width: #{share(driver.unhealthy, @widest) * 2.4}px"}></span>
                <span :if={driver.warning > 0} class="h-2 min-w-0.5 rounded-[1px] bg-warning" style={"width: #{share(driver.warning, @widest) * 2.4}px"}></span>
              </span>
              <span class="font-mono text-xs whitespace-nowrap text-content-body">
                <span class="sr-only">{delimited(driver.unhealthy)} Unhealthy, {delimited(driver.warning)} Warning</span>
                <span class="max-lg:hidden" aria-hidden="true">{delimited(driver.unhealthy)} · {delimited(driver.warning)}</span>
                <span class="lg:hidden" aria-hidden="true">{named_counts(driver)}</span>
              </span>
            <% else %>
              <span class="text-xs text-content-faint">None</span>
            <% end %>
          </div>

          <%!-- Under lg there's no column header, so the cell says what it counts, and is hidden when every open one counts. --%>
          <div
            role="cell"
            class={[
              "flex w-37.5 shrink-0 items-center justify-end gap-2 max-lg:w-auto max-lg:justify-start",
              driver.suspected == 0 && driver.not_counted == 0 && "max-lg:hidden"
            ]}
          >
            <%= cond do %>
              <% driver.suspected > 0 -> %>
                <span class="font-mono text-xs text-content-body">{delimited(driver.suspected)} suspected</span>
              <% driver.not_counted > 0 -> %>
                <span class={["h-2 shrink-0 rounded-[1px]", soft(driver.kind)]} style={"width: #{max(round(share(driver.not_counted, @widest_quiet) * 0.64), 4)}px"} aria-hidden="true"></span>
                <span class="font-mono text-xs text-content-body">{delimited(driver.not_counted)}<span class="lg:sr-only"> open, not counted</span></span>
              <% true -> %>
                <span class="font-mono text-xs text-content-faint" aria-label="None">—</span>
            <% end %>
          </div>
        </div>
      </div>
    </section>
    """
  end

  # "6 Unhealthy · 18 Warning", leaving out a level with none.
  defp named_counts(driver) do
    [{driver.unhealthy, "Unhealthy"}, {driver.warning, "Warning"}]
    |> Enum.reject(fn {count, _level} -> count == 0 end)
    |> Enum.map_join(" · ", fn {count, level} -> "#{delimited(count)} #{level}" end)
  end

  defp share(_count, 0), do: 0
  defp share(count, widest), do: Float.round(count * 100 / widest, 1)

  attr(:kind, :atom, required: true)

  defp swatch(%{kind: :threshold} = assigns) do
    ~H"""
    <span class="flex h-4 w-2 shrink-0 flex-col overflow-clip rounded-[1px]" aria-hidden="true">
      <span class="h-2 bg-alert"></span>
      <span class="h-2 bg-warning"></span>
    </span>
    """
  end

  defp swatch(assigns) do
    ~H"""
    <span class={["h-4 w-2 shrink-0 rounded-[1px]", kind_color(@kind)]} aria-hidden="true"></span>
    """
  end

  defp kind_color(:flapping), do: "bg-flapping"
  defp kind_color(:update_failure), do: "bg-update-failure"
  defp kind_color(:anomaly), do: "bg-anomaly"
  defp kind_color(:outlier), do: "bg-outlier"
  defp kind_color(:alarm), do: "bg-alarm"
  defp kind_color(_threshold), do: "bg-warning"

  defp soft(:flapping), do: "bg-flapping-soft"
  defp soft(:update_failure), do: "bg-update-failure-soft"
  defp soft(:anomaly), do: "bg-anomaly-soft"
  defp soft(:outlier), do: "bg-outlier-soft"
  defp soft(:alarm), do: "bg-alarm-soft"
  defp soft(_threshold), do: "bg-warning-soft"

  attr(:kind, :atom, required: true)
  attr(:key, :string, default: nil, doc: "an alarm's name, whose rule says what it counts as")
  attr(:settings, :any, required: true)
  attr(:short, :boolean, default: false, doc: "leave out how it counts, as the History tab's cards do")

  # What a kind counts as: a chip per level, then how.
  defp counts_as(assigns) do
    assigns = assign(assigns, :counts_as, Overview.counts_as(assigns.settings, assigns.kind, assigns.key))

    ~H"""
    <%= case @counts_as do %>
      <% :none -> %>
        <span class="text-xs text-content-muted">Doesn't count</span>
      <% levels -> %>
        <.level_chip :for={level <- List.wrap(levels)} level={level} />
        <span :if={!@short} class="text-2xs text-content-muted">{if @kind == :threshold, do: "by level", else: "once confirmed"}</span>
    <% end %>
    """
  end

  attr(:level, :atom, required: true)

  defp level_chip(%{level: :unhealthy} = assigns) do
    ~H"""
    <span class="rounded-sm bg-alert-soft px-1.5 py-px text-2xs text-alert-content">Unhealthy</span>
    """
  end

  defp level_chip(assigns) do
    ~H"""
    <span class="rounded-sm bg-warning-soft px-1.5 py-px text-2xs text-warning-content">Warning</span>
    """
  end

  # "Memory over its threshold", "Flapping connections", "Memory anomaly",
  # "CPU outlier", an alarm by its name, or "2 alarms that don't count" for
  # the names that don't.
  defp driver_name(%{kind: :threshold, key: key, direction: direction}, labels),
    do: Names.threshold(key, direction, nil, labels)

  defp driver_name(%{kind: :flapping}, _labels), do: "Flapping connections"
  defp driver_name(%{kind: :update_failure}, _labels), do: "Failing updates"
  defp driver_name(%{kind: :anomaly, key: key}, labels), do: Names.metric(key, labels) <> " anomaly"
  defp driver_name(%{kind: :outlier, key: key}, labels), do: Names.metric(key, labels) <> " outlier"
  defp driver_name(%{kind: :alarm, key: key}, _labels) when is_binary(key), do: key

  defp driver_name(%{kind: :alarm, names: names}, _labels),
    do: count_noun(length(names), "alarm that doesn't count", "alarms that don't count")

  defp driver_detail(%{kind: :threshold, key: key, thresholds: {warning, alert}})
       when is_number(warning) or is_number(alert) do
    levels = [{"warning", warning}, {"alert", alert}] |> Enum.filter(&is_number(elem(&1, 1)))
    "Threshold · " <> Enum.map_join(levels, ", ", fn {name, value} -> "#{name} #{Names.value(key, value)}" end)
  end

  defp driver_detail(%{kind: :threshold, thresholds: :mixed}), do: "Threshold · differs by health profile"
  defp driver_detail(%{kind: :threshold}), do: "Threshold"
  defp driver_detail(%{kind: :flapping}), do: "Reconnecting far more than usual"
  defp driver_detail(%{kind: :update_failure}), do: "Can't take firmware, several times in a row"
  defp driver_detail(%{kind: :anomaly}), do: "Unlike its own usual range"
  defp driver_detail(%{kind: :outlier}), do: "Unlike its peers"
  defp driver_detail(%{kind: :alarm, key: nil, names: names}), do: Enum.join(names, ", ")
  defp driver_detail(%{kind: :alarm, key: key, rule: %{pattern: key}}), do: "Alarm · by its own rule"
  defp driver_detail(%{kind: :alarm, rule: %{pattern: pattern}}), do: "Alarm · by #{pattern}"
  defp driver_detail(%{kind: :alarm}), do: "Alarm · as any other alarm"

  attr(:rows, :list, required: true, doc: "from `Overview.longest/3`")
  attr(:not_healthy, :integer, required: true, doc: "how many devices are Unhealthy or Warning")
  attr(:labels, :map, default: %{})
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:health_path, :any, required: true, doc: "a device's Health tab, given the device")
  attr(:devices_path, :string, required: true)

  @doc "The devices that have been Unhealthy longest, then Warning, which the Overview opens with."
  def longest_card(assigns) do
    ~H"""
    <section id="health-longest" aria-labelledby="health-longest-title" class="overflow-hidden rounded-card border border-line-default bg-surface-raised">
      <header class="flex items-end justify-between gap-4 px-5 pt-4 pb-3.5 max-sm:px-4">
        <div class="flex min-w-0 flex-col gap-1">
          <h2 id="health-longest-title" class="text-card-title text-content-strong">Longest-running problems</h2>
          <p class="text-xs text-content-body">
            Devices that have been Unhealthy or Warning the longest, Unhealthy first.
          </p>
        </div>
        <.link :if={@not_healthy > 0} navigate={@devices_path} class="shrink-0 text-xs font-medium text-primary hover:underline light:text-indigo-600">
          All {delimited(@not_healthy)} in Devices →
        </.link>
      </header>

      <p :if={@rows == []} id="health-longest-empty" class="border-t border-line-subtle px-5 py-6 text-ui text-content-muted">
        Every device is healthy or hasn't reported yet.
      </p>

      <div :if={@rows != []} role="table" aria-labelledby="health-longest-title">
        <div role="row" class="flex h-8 items-center gap-4 border-y border-line-subtle bg-surface-muted px-5 text-label text-content-muted uppercase max-lg:hidden">
          <span role="columnheader" class="w-50 shrink-0">Device</span>
          <span role="columnheader" class="w-65 shrink-0">Health</span>
          <span role="columnheader" class="w-40 shrink-0">Since</span>
          <span role="columnheader" class="w-20 shrink-0">Firmware</span>
          <span role="columnheader" class="min-w-0 flex-1">Also open</span>
        </div>

        <div
          :for={%{device: device, also_open: also_open} <- @rows}
          id={"health-longest-#{device.id}"}
          role="row"
          class="flex min-h-11 items-center gap-4 border-b border-line-subtle px-5 py-2 last:border-b-0 max-lg:flex-wrap max-lg:gap-x-3 max-lg:gap-y-1.5 max-lg:py-3"
        >
          <% status = DeviceSleep.list_status(device.latest_connection, @now) %>
          <div role="cell" class="flex w-50 shrink-0 items-center gap-2.5 max-lg:w-auto max-lg:min-w-0 max-lg:flex-1">
            <DeviceSleep.status_mark status={status} connection={device.latest_connection} />
            <.link navigate={@health_path.(device)} class="min-w-0 truncate font-mono text-ui/4 text-content-strong hover:underline">
              {device.identifier}
            </.link>
          </div>
          <div role="cell" class="flex w-65 min-w-0 shrink-0 max-lg:order-1 max-lg:w-full">
            <StatusBadge.render
              id={"health-longest-#{device.id}-badge"}
              health={device.latest_health}
              labels={@labels}
              time_zone={@time_zone}
              strategy="fixed"
            />
          </div>
          <div role="cell" class="w-40 shrink-0 text-ui/4 text-content-body max-lg:order-2 max-lg:w-auto max-lg:text-xs">
            <span class="lg:hidden">Since </span>{since(device.latest_health.status_since, @time_zone)}
          </div>
          <div role="cell" class="w-20 shrink-0 truncate font-mono text-xs text-content-body max-lg:order-2 max-lg:w-auto">
            {firmware(device)}
          </div>
          <div role="cell" class="flex min-w-0 flex-1 flex-wrap items-center gap-1 max-lg:order-3 max-lg:basis-full">
            <%= cond do %>
              <% status != "online" -> %>
                <span class="text-xs text-content-muted">{offline_text(device.latest_connection, status, @time_zone)}</span>
              <% also_open == [] -> %>
                <span class="text-xs text-content-faint max-lg:hidden" aria-label="Nothing">—</span>
              <% true -> %>
                <.open_chip :for={detection <- also_open} detection={detection} labels={@labels} />
            <% end %>
          </div>
        </div>
      </div>
    </section>
    """
  end

  defp since(nil, _time_zone), do: "—"
  defp since(at, time_zone), do: to_local_string(at, time_zone, :short_datetime, false)

  defp firmware(%{firmware_metadata: %{version: version}}) when is_binary(version), do: version
  defp firmware(_device), do: "—"

  # "Offline since 1:40 PM, last known status", or asleep.
  defp offline_text(connection, status, time_zone) do
    went = connection && connection.disconnected_at

    case {status, went} do
      {"asleep", _went} -> "Asleep, last known status"
      {_status, nil} -> "Offline, last known status"
      {_status, at} -> "Offline since #{at_text(at, time_zone)}, last known status"
    end
  end

  defp at_text(at, time_zone) do
    if day_label(at, time_zone) == "Today",
      do: to_local_string(at, time_zone, :time, false),
      else: to_local_string(at, time_zone, :short_datetime, false)
  end

  attr(:detection, :any, required: true)
  attr(:labels, :map, default: %{})

  defp open_chip(assigns) do
    ~H"""
    <span class={["inline-flex h-4.5 shrink-0 items-center gap-1 rounded-sm px-1.5 text-2xs", chip_tone(@detection.kind)]}>
      <span class={["size-1.25 shrink-0 rounded-full", kind_color(@detection.kind)]} aria-hidden="true"></span>
      {chip_name(@detection, @labels)}
    </span>
    """
  end

  defp chip_tone(:flapping), do: "bg-flapping-soft text-flapping-content"
  defp chip_tone(:update_failure), do: "bg-update-failure-soft text-update-failure-content"
  defp chip_tone(:anomaly), do: "bg-anomaly-soft text-anomaly-content"
  defp chip_tone(:outlier), do: "bg-outlier-soft text-outlier-content"
  defp chip_tone(:alarm), do: "bg-alarm-soft text-alarm-content"
  defp chip_tone(_threshold), do: "bg-warning-soft text-warning-content"

  defp chip_name(%{kind: :flapping, stage: :suspected}, _labels), do: "Flapping, not confirmed"
  defp chip_name(%{kind: :update_failure, stage: :suspected}, _labels), do: "Failing updates, not confirmed"
  defp chip_name(%{kind: :threshold} = detection, labels), do: Names.detection(detection, labels)
  defp chip_name(%{kind: :alarm, key: key}, _labels), do: Names.alarm(key)
  defp chip_name(detection, labels), do: driver_name(detection, labels)

  ## History

  attr(:history, :any, required: true, doc: "an `AsyncResult` of the tab's figures")
  attr(:days, :integer, required: true)
  attr(:kinds, :list, required: true)
  attr(:settings, :any, required: true)
  attr(:total, :integer, required: true, doc: "how many devices the product has")
  attr(:time_zone, :string, required: true)
  attr(:paths, :map, required: true, doc: "each card's link, by kind, and `:settings`")

  @doc "The History tab: its figures, a bar per day, and a card per detector."
  def history(assigns) do
    ~H"""
    <div id="health-history" class="flex flex-col gap-5">
      <.async_result :let={history} assign={@history}>
        <:loading>
          <div class="flex flex-col gap-5" aria-busy="true">
            <div class="h-20 animate-pulse rounded-card bg-surface-muted"></div>
            <div class="h-44 animate-pulse rounded-card bg-surface-muted"></div>
          </div>
        </:loading>
        <:failed>
          <p id="health-history-failed" class="rounded-card border border-dashed border-line-dashed px-5 py-6 text-ui text-content-muted">
            Health history couldn't be loaded right now. It's read again when the page refreshes.
          </p>
        </:failed>

        <.history_figures history={history} days={@days} total={@total} />
        <.days_chart statuses={history.statuses} release={history.release} time_zone={@time_zone} />

        <div class="grid grid-cols-[repeat(auto-fill,minmax(18rem,1fr))] gap-4">
          <.detector_card
            :for={kind <- @kinds}
            kind={kind}
            stats={Map.fetch!(history.detections, kind)}
            settings={@settings}
            days={@days}
            path={Map.get(@paths, kind)}
          />
          <.dismissed_card detections={history.detections} kinds={@kinds} />
          <.policy_card kinds={@kinds} settings={@settings} path={@paths.settings} />
        </div>
      </.async_result>
    </div>
    """
  end

  attr(:history, :map, required: true)
  attr(:days, :integer, required: true)
  attr(:total, :integer, required: true)

  defp history_figures(assigns) do
    detections = Map.values(assigns.history.detections)
    sum = fn field -> Enum.sum_by(detections, &Map.fetch!(&1, field)) end

    assigns =
      assign(assigns,
        statuses: assigns.history.statuses,
        opened: sum.(:opened),
        opened_before: sum.(:opened_before),
        still_open: sum.(:still_open),
        ended: sum.(:ended),
        dismissed: sum.(:dismissed),
        expected: sum.(:expected)
      )

    ~H"""
    <section id="history-figures" aria-label="Over the period" class="flex flex-wrap items-start gap-x-14 gap-y-5 max-sm:gap-x-8">
      <%!-- A share of today's devices, as Insights' trends are. The history
            keeps devices deleted or moved since, so a count above today's
            gets no share. --%>
      <.history_figure id="history-not-healthy" label="Not healthy at some point" figure={delimited(@statuses.unhealthy + @statuses.warning)}>
        <:note :if={@total > 0 and @statuses.unhealthy + @statuses.warning <= @total}>
          {percent(@statuses.unhealthy + @statuses.warning, @total)}% of devices
        </:note>
        {delimited(@statuses.unhealthy)} Unhealthy · {delimited(@statuses.warning)} Warning at worst
      </.history_figure>

      <.history_figure id="history-opened" label="Detections opened" figure={delimited(@opened)}>
        <:note :if={@opened_before > 0}>{change(@opened, @opened_before)} on the {@days} days before</:note>
        {delimited(@still_open)} still open
      </.history_figure>

      <.history_figure id="history-dismissed" label="Dismissed" figure={delimited(@dismissed)}>
        <:note :if={@ended > 0}>{percent(@dismissed, @ended)}% of those that ended</:note>
        {delimited(@expected)} expected change · {delimited(@dismissed - @expected)} not a problem
      </.history_figure>

      <.history_figure
        id="history-time-not-healthy"
        label="Time not healthy"
        figure={if @statuses.median_seconds, do: Anomalies.format_duration(@statuses.median_seconds), else: "—"}
      >
        <:note :if={@statuses.median_seconds}>median</:note>
        From leaving healthy to healthy again
      </.history_figure>
    </section>
    """
  end

  # "+12%" or "−8%" on the period before.
  defp change(now, before) do
    case round((now - before) * 100 / before) do
      0 -> "Level"
      change when change > 0 -> "+#{delimited(change)}%"
      change -> "−#{delimited(-change)}%"
    end
  end

  attr(:id, :string, required: true)
  attr(:label, :string, required: true)
  attr(:figure, :string, required: true)
  slot(:note)
  slot(:inner_block, required: true)

  defp history_figure(assigns) do
    ~H"""
    <div id={@id} class="flex w-fit shrink-0 flex-col gap-1.5">
      <div class="flex items-center gap-1.5">
        <span class="size-1.75 shrink-0 rounded-full bg-content-faint" aria-hidden="true"></span>
        <span class="text-label text-content-muted uppercase">{@label}</span>
      </div>
      <div class="flex items-baseline gap-2">
        <span class="text-figure-xl font-semibold text-content-strong">{@figure}</span>
        <span :for={note <- @note} class="text-ui/4 text-content-body">{render_slot(note)}</span>
      </div>
      <span class="text-xs text-content-muted">{render_slot(@inner_block)}</span>
    </div>
    """
  end

  attr(:statuses, :map, required: true)
  attr(:release, :any, required: true)
  attr(:time_zone, :string, required: true)

  # A bar per day, Unhealthy under Warning, scaled to the busiest day, with
  # the day a version was first released marked.
  defp days_chart(assigns) do
    days = assigns.statuses.days
    count = length(days)
    slot = 1144 / max(count, 1)
    tallest = days |> Enum.map(&(&1.unhealthy + &1.warning)) |> Enum.max(fn -> 0 end)
    scale = if tallest > 0, do: 110 / tallest, else: 0.0

    release_date =
      assigns.release && assigns.release.at |> DateTime.shift_zone!(assigns.time_zone) |> DateTime.to_date()

    bars =
      days
      |> Enum.with_index()
      |> Enum.map(fn {day, index} ->
        unhealthy = Float.round(day.unhealthy * scale, 1)
        warning = Float.round(day.warning * scale, 1)

        %{
          day: day,
          x: Float.round(index * slot + slot * 0.08, 1),
          width: Float.round(slot * 0.84, 1),
          unhealthy: unhealthy,
          warning: warning,
          gap: if(unhealthy > 0 and warning > 0, do: 1, else: 0)
        }
      end)

    release_x =
      case Enum.find_index(days, &(&1.date == release_date)) do
        nil -> nil
        index -> Float.round(index * slot, 1)
      end

    # Every day of a week, or five evenly spaced over a longer period.
    labels =
      if count > 7,
        do: Enum.map(0..4, &Enum.at(days, round(&1 * (count - 1) / 4))) |> Enum.uniq(),
        else: days

    assigns = assign(assigns, bars: bars, release_x: release_x, labels: labels, last: List.last(days))

    ~H"""
    <section id="history-chart" aria-labelledby="history-days-title" class="flex flex-col gap-3 rounded-card border border-line-default bg-surface-raised px-5 py-4 max-sm:px-4">
      <header class="flex flex-wrap items-center justify-between gap-x-4 gap-y-1">
        <div class="flex items-center gap-4">
          <h2 id="history-days-title" class="text-card-title text-content-strong">Devices not healthy, each day</h2>
          <span class="flex items-center gap-1.5 text-xs text-content-body">
            <span class="size-2 rounded-xs bg-alert" aria-hidden="true"></span> Unhealthy
          </span>
          <span class="flex items-center gap-1.5 text-xs text-content-body">
            <span class="size-2 rounded-xs bg-warning" aria-hidden="true"></span> Warning
          </span>
        </div>
        <p class="text-xs text-content-muted">
          Worst status each device had that day<span :if={@release}> · {@release.version} released {to_local_string(@release.at, @time_zone, :short_date, false)}</span>
        </p>
      </header>
      <div class="flex flex-col gap-1.5">
        <svg viewBox="0 0 1144 120" preserveAspectRatio="none" class="block h-30 w-full" role="img" aria-labelledby="history-days-title">
          <line :for={y <- [30, 60, 90]} x1="0" x2="1144" y1={y} y2={y} class="stroke-line-subtle" vector-effect="non-scaling-stroke" />
          <g :for={bar <- @bars}>
            <title>{Calendar.strftime(bar.day.date, "%b %-d")}: {bar.day.unhealthy} Unhealthy, {bar.day.warning} Warning</title>
            <rect :if={bar.unhealthy > 0} x={bar.x} y={120 - bar.unhealthy} width={bar.width} height={bar.unhealthy} rx="1" class="fill-alert" />
            <rect :if={bar.warning > 0} x={bar.x} y={120 - bar.unhealthy - bar.gap - bar.warning} width={bar.width} height={bar.warning} rx="1" class="fill-warning" />
            <rect x={bar.x} y="0" width={bar.width} height="120" fill="transparent" />
          </g>
          <line :if={@release_x} x1={@release_x} x2={@release_x} y1="0" y2="120" stroke-dasharray="3 3" class="stroke-content-faint" vector-effect="non-scaling-stroke" />
        </svg>
        <%!-- A date per bar sits under its bar; five over a longer period span the chart. --%>
        <div class={["flex text-2xs text-content-muted", if(length(@labels) == length(@bars), do: "justify-around", else: "justify-between")]} aria-hidden="true">
          <span :for={day <- @labels}>{if day == @last, do: "Today", else: Calendar.strftime(day.date, "%b %-d")}</span>
        </div>
      </div>
    </section>
    """
  end

  attr(:kind, :atom, required: true)
  attr(:stats, :map, required: true)
  attr(:settings, :any, required: true)
  attr(:days, :integer, required: true)
  attr(:path, :string, default: nil)

  defp detector_card(assigns) do
    assigns = assign(assigns, :counts_as, Overview.counts_as(assigns.settings, assigns.kind))

    ~H"""
    <section id={"history-#{@kind}"} aria-labelledby={"history-#{@kind}-title"} class="flex min-w-0 flex-col rounded-card border border-line-default bg-surface-raised">
      <header class="flex items-center justify-between gap-2 px-4 pt-3.5 pb-2.5">
        <div class="flex items-center gap-2">
          <%= if @kind == :threshold do %>
            <span class="flex size-2.5 shrink-0 flex-col overflow-clip rounded-xs" aria-hidden="true">
              <span class="h-1.25 bg-alert"></span><span class="h-1.25 bg-warning"></span>
            </span>
          <% else %>
            <span class={["size-2.5 shrink-0 rounded-xs", kind_color(@kind)]} aria-hidden="true"></span>
          <% end %>
          <h2 id={"history-#{@kind}-title"} class="text-group-title text-content-strong">{title(@kind)}</h2>
        </div>
        <div class="flex items-center gap-1">
          <.counts_as kind={@kind} settings={@settings} short />
        </div>
      </header>
      <div class="flex flex-1 flex-col gap-2.5 px-4 pb-3.5">
        <div class="flex items-baseline gap-2">
          <span class="text-figure font-semibold text-content-strong">{delimited(@stats.opened)}</span>
          <span class="text-ui/4 text-content-body">opened, {delimited(@stats.still_open)} still open</span>
        </div>
        <p class="text-xs text-content-body">
          <%= if @counts_as != :none do %>
            <%= case @stats.made do %>
              <% %{unhealthy: 0, warning: 0} -> %>
                Made no device unhealthy or warning
              <% %{unhealthy: unhealthy, warning: 0} -> %>
                Made <span class="font-medium text-alert-content">{delimited(unhealthy)} Unhealthy</span>
              <% %{unhealthy: 0, warning: warning} -> %>
                Made <span class="font-medium text-warning-content">{delimited(warning)} Warning</span>
              <% %{unhealthy: unhealthy, warning: warning} -> %>
                Made <span class="font-medium text-alert-content">{delimited(unhealthy)} Unhealthy</span>, <span class="font-medium text-warning-content">{delimited(warning)} Warning</span>
            <% end %>
            · {delimited(@stats.dismissed)} dismissed{if @kind == :flapping && @stats.top, do: " · most on #{@stats.top}"}
          <% else %>
            {delimited(@stats.dismissed)} dismissed{kind_extra(@kind, @stats)}
          <% end %>
        </p>
        <.sparkline values={@stats.per_day} class={spark_color(@kind)} label={"#{title(@kind)} opened each day"} />
      </div>
      <footer class="flex items-center justify-between gap-2 border-t border-line-subtle px-4 py-2.5 text-xs">
        <span class="text-content-muted">{footer(@kind)}</span>
        <.link :if={@path} patch={@path} class="shrink-0 font-medium text-primary hover:underline light:text-indigo-600">{link_text(@kind)} →</.link>
      </footer>
    </section>
    """
  end

  defp title(:threshold), do: "Thresholds"
  defp title(:flapping), do: "Flapping connections"
  defp title(:update_failure), do: "Failing updates"
  defp title(:anomaly), do: "Anomalies"
  defp title(:outlier), do: "Outliers"

  defp kind_extra(:anomaly, %{useful: useful}) when useful > 0, do: " · #{delimited(useful)} of the ended rated useful"
  defp kind_extra(:outlier, %{top: top}) when is_binary(top), do: " · most in the #{top} group"
  defp kind_extra(:flapping, %{top: top}) when is_binary(top), do: " · most on #{top}"
  defp kind_extra(_kind, _stats), do: ""

  defp footer(:threshold), do: "Past a metric's warning or alert level"
  defp footer(:flapping), do: "Keeps dropping its connection"
  defp footer(:update_failure), do: "Keeps failing to take firmware"
  defp footer(:anomaly), do: "Unlike its own usual range"
  defp footer(:outlier), do: "Unlike its peers"

  defp link_text(:threshold), do: "Devices"
  defp link_text(:flapping), do: "Flapping tab"
  defp link_text(:update_failure), do: "Failing updates tab"
  defp link_text(:anomaly), do: "Anomalies tab"
  defp link_text(:outlier), do: "Outliers tab"

  defp spark_color(:threshold), do: "fill-warning"
  defp spark_color(:flapping), do: "fill-flapping"
  defp spark_color(:update_failure), do: "fill-update-failure"
  defp spark_color(:anomaly), do: "fill-anomaly"
  defp spark_color(:outlier), do: "fill-outlier"

  attr(:values, :list, required: true)
  attr(:class, :string, required: true)
  attr(:label, :string, required: true)

  # A bar per day, scaled to the busiest, with a sliver for an empty day.
  defp sparkline(assigns) do
    count = max(length(assigns.values), 1)
    slot = 348 / count
    tallest = Enum.max([1 | assigns.values])

    bars =
      assigns.values
      |> Enum.with_index()
      |> Enum.map(fn {value, index} ->
        height = if value > 0, do: Float.round(max(value / tallest * 26, 2.0), 1), else: 1.0

        %{
          x: Float.round(index * slot + slot * 0.13, 1),
          width: Float.round(slot * 0.74, 1),
          height: height,
          value: value
        }
      end)

    assigns = assign(assigns, :bars, bars)

    ~H"""
    <svg viewBox="0 0 348 28" preserveAspectRatio="none" class="block h-7 w-full" role="img" aria-label={@label}>
      <rect :for={bar <- @bars} x={bar.x} y={28 - bar.height} width={bar.width} height={bar.height} rx="1" class={if bar.value > 0, do: @class, else: "fill-line-subtle"} />
    </svg>
    """
  end

  attr(:detections, :map, required: true)
  attr(:kinds, :list, required: true)

  defp dismissed_card(assigns) do
    stats = Enum.map(assigns.kinds, &{&1, Map.fetch!(assigns.detections, &1)})
    dismissed = Enum.sum_by(stats, fn {_kind, stats} -> stats.dismissed end)
    expected = Enum.sum_by(stats, fn {_kind, stats} -> stats.expected end)

    per_day =
      stats
      |> Enum.map(fn {_kind, stats} -> stats.dismissed_per_day end)
      |> Enum.zip_with(&Enum.sum/1)

    by_kind =
      stats
      |> Enum.filter(fn {_kind, stats} -> stats.dismissed > 0 end)
      |> Enum.sort_by(fn {_kind, stats} -> -stats.dismissed end)
      |> Enum.map_join(" · ", fn {kind, stats} -> "#{title(kind)} #{delimited(stats.dismissed)}" end)

    assigns = assign(assigns, dismissed: dismissed, expected: expected, per_day: per_day, by_kind: by_kind)

    ~H"""
    <section id="history-dismissed-card" aria-labelledby="history-dismissed-title" class="flex min-w-0 flex-col rounded-card border border-line-default bg-surface-raised">
      <header class="flex items-center justify-between gap-2 px-4 pt-3.5 pb-2.5">
        <div class="flex items-center gap-2">
          <span class="lucide-circle-minus--bold size-3 text-content-muted" aria-hidden="true"></span>
          <h2 id="history-dismissed-title" class="text-group-title text-content-strong">Dismissed</h2>
        </div>
        <span class="text-2xs text-content-muted">Every kind</span>
      </header>
      <div class="flex flex-1 flex-col gap-2.5 px-4 pb-3.5">
        <div class="flex items-baseline gap-2">
          <span class="text-figure font-semibold text-content-strong">{delimited(@dismissed)}</span>
          <span class="text-ui/4 text-content-body">dismissed, {delimited(@expected)} as expected change</span>
        </div>
        <p class="text-xs text-content-body">{if @by_kind == "", do: "None in this period", else: @by_kind}</p>
        <.sparkline values={@per_day} class="fill-content-faint" label="Dismissed each day" />
      </div>
      <footer class="border-t border-line-subtle px-4 py-2.5 text-xs text-content-muted">Who and why, on each device's Health tab</footer>
    </section>
    """
  end

  attr(:kinds, :list, required: true)
  attr(:settings, :any, required: true)
  attr(:path, :string, required: true)

  defp policy_card(assigns) do
    ~H"""
    <section id="history-policy" aria-labelledby="history-policy-title" class="flex min-w-0 flex-col gap-3 rounded-card border border-dashed border-line-dashed px-4 py-3.5">
      <h2 id="history-policy-title" class="text-group-title text-content-strong">What counts toward health</h2>
      <dl class="flex flex-col gap-2 text-xs">
        <div :for={kind <- @kinds} class="flex justify-between gap-2">
          <dt class="text-content-body">{title(kind)}</dt>
          <dd class={policy_tone(Overview.counts_as(@settings, kind))}>{policy_text(Overview.counts_as(@settings, kind))}</dd>
        </div>
      </dl>
      <.button type="link" patch={@path} class="mt-auto w-full justify-center">Change in Settings</.button>
    </section>
    """
  end

  defp policy_text([_one, _two]), do: "By level"
  defp policy_text([level]), do: policy_text(level)
  defp policy_text(:unhealthy), do: "Unhealthy"
  defp policy_text(:warning), do: "Warning"
  defp policy_text(:none), do: "None"

  defp policy_tone([_one, _two]), do: "text-content-body"
  defp policy_tone([level]), do: policy_tone(level)
  defp policy_tone(:unhealthy), do: "text-alert-content"
  defp policy_tone(:warning), do: "text-warning-content"
  defp policy_tone(:none), do: "text-content-muted"

  @doc false
  def summary(%{total: total, unhealthy: unhealthy, warning: warning}) do
    "#{delimited(unhealthy + warning)} of #{count_noun(total, "device", "devices")} #{if unhealthy + warning == 1, do: "isn't", else: "aren't"} healthy"
  end
end
