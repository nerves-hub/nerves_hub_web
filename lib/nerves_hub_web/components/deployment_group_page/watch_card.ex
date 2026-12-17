defmodule NervesHubWeb.Components.DeploymentGroupPage.WatchCard do
  @moduledoc """
  A monitor step watching, or stopped, on a group's Overview, in place of the
  devices the release didn't reach: how long it has watched, when the devices
  it watches got better or worse, a square for each, and the devices that got
  worse.

  By default the squares are only the devices that changed, so a step
  watching thousands stays small; Show all draws one for every device it
  watches (up to `NervesHub.ManagedDeployments.Monitor.devices/4`'s limit),
  in identifier order so a device keeps its place. Each square opens its
  device, and the X on a row that got worse by its health opens the dialog
  that dismisses the detection behind it, which takes it off the count.

  Everything is drawn from the entry's `watch`
  (`NervesHubWeb.Components.DeploymentGroups.load/1`) and the rows
  `NervesHubWeb.Live.DeploymentGroups.Show` loads, and its buttons send their
  events there.
  """
  use NervesHubWeb, :component
  use Gettext, backend: NervesHubWeb.Gettext

  import NervesHubWeb.Components.Fleet, only: [delimited: 1]
  import NervesHubWeb.Helpers.Authorization

  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.ManagedDeployments.Monitor
  alias NervesHubWeb.Components.DeploymentGroups
  alias NervesHubWeb.Components.DeviceHealth.StatusBadge
  alias NervesHubWeb.Components.Switch

  attr(:entry, :map, required: true, doc: "a `DeploymentGroups.load/1` entry with a `watch`")
  attr(:rows, :list, required: true, doc: "the devices `Monitor.devices/4` read for the squares and the table")
  attr(:show_all, :boolean, required: true)
  attr(:labels, :map, required: true, doc: "the product's custom health metric labels")
  attr(:current_scope, :map, required: true)
  attr(:time_zone, :string, required: true)
  attr(:now, DateTime, default: nil)

  def render(assigns) do
    %{entry: entry, rows: rows} = assigns
    %{step: step, summary: summary, limit: limit} = entry.watch
    now = assigns.now || DateTime.utc_now()

    assigns =
      assign(assigns,
        step: step,
        summary: summary,
        limit: limit,
        now: now,
        watching?: step.status == :in_progress,
        worse: Enum.filter(rows, &(&1.verdict == :worse)),
        squares: squares(rows, assigns.show_all),
        window: Monitor.window(step)
      )

    ~H"""
    <section id="watch" aria-labelledby="watch-title" class="rounded-card border border-line-default bg-surface-raised shadow-card">
      <div class="flex items-start justify-between gap-3 border-b border-line-default px-4 py-3.5 max-sm:flex-col">
        <div class="flex min-w-0 flex-col gap-0.5">
          <h2 id="watch-title" class="text-sm/5 font-semibold text-content-strong">{DeploymentGroups.step_name(@step)}</h2>
          <p class="text-xs text-content-muted">{description(@step, @entry.steps, @summary.watched)}</p>
        </div>
        <div class="flex shrink-0 items-center gap-3">
          <.link
            navigate={~p"/org/#{@current_scope.org}/#{@current_scope.product}/devices?deployment_id=#{@entry.group.id}&firmware_version=#{@entry.group.current_release.firmware.version}"}
            class="text-xs font-medium text-notice-content hover:underline"
          >
            View them in Devices
          </.link>
          <.button :if={@watching? and authorized?(:"deployment_group:release:manage", @current_scope)} size="sm" phx-click="end-watch">
            End watch early
          </.button>
        </div>
      </div>

      <.timeline :if={@window} step={@step} entry={@entry} rows={@rows} window={@window} now={@now} watching?={@watching?} time_zone={@time_zone} />

      <div class="flex flex-col gap-3 border-b border-line-default p-4">
        <div class="flex items-center justify-between gap-3">
          <span class="text-label text-content-faint uppercase">{ngettext("1 device watched", "%{count} devices watched", @summary.watched)}</span>
          <label :if={@summary.watched > 0} for="watch-show-all" class="flex cursor-pointer items-center gap-2 text-xs font-medium text-content-body">
            Show all {delimited(@summary.watched)}
            <Switch.switch id="watch-show-all" name="show_all" checked={@show_all} phx-click="toggle-watch-all" />
          </label>
        </div>

        <ul :if={@squares != [] or hidden(@summary, @show_all) > 0} aria-label="Devices watched" class="flex flex-wrap items-center gap-1">
          <li :for={row <- @squares} class="group relative">
            <.link
              navigate={~p"/org/#{@current_scope.org}/#{@current_scope.product}/devices/#{row.identifier}"}
              aria-label={"#{row.identifier}: #{verdict_text(row.verdict)}"}
              class={["block size-3.5 rounded-xs focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-focus-ring", square_class(row)]}
            ></.link>
            <span
              role="tooltip"
              class="pointer-events-none absolute bottom-full left-0 z-20 mb-2 hidden w-max max-w-72 flex-col gap-0.5 rounded-md border border-line-default bg-surface-overlay px-2 py-1.5 text-xs shadow-overlay group-focus-within:flex group-hover:flex"
            >
              <span class="font-mono text-content-strong">{row.identifier}</span>
              <span class="text-content-body">{change_line(row, @labels)}</span>
              <span :if={after_updating(row)} class="text-2xs text-content-muted">{after_updating(row)} after updating · click to open</span>
            </span>
          </li>
          <li :if={hidden(@summary, @show_all) > 0} class="pl-1.5 text-xs text-content-muted">{hidden_note(@summary, @show_all)}</li>
        </ul>
        <p :if={@summary.watched > length(@rows) and @show_all} class="text-xs text-content-muted">
          Showing the first {delimited(length(@rows))}.
        </p>

        <ul :if={@summary.watched > 0} aria-label="Key" class="flex flex-wrap items-center gap-x-5 gap-y-1.5 text-xs text-content-muted">
          <li class="flex items-center gap-1.5">
            <span class="size-2 rounded-xs bg-alert" aria-hidden="true"></span>
            <span>
              Got worse <span class="font-mono text-content-strong">{delimited(@summary.worse)}</span>
              <span :if={@limit != :never}>· {(@watching? && "stops at") || "limit"} {@limit}</span>
            </span>
          </li>
          <li :if={@summary.better > 0} class="flex items-center gap-1.5">
            <span class="size-2 rounded-xs bg-success" aria-hidden="true"></span>
            <span>Got better <span class="font-mono text-content-strong">{delimited(@summary.better)}</span></span>
          </li>
          <li :if={@show_all and @summary.not_counted > 0} class="flex items-center gap-1.5">
            <span class="size-2 rounded-xs border-[1.5px] border-content-faint bg-surface-raised" aria-hidden="true"></span>
            <span>Unhealthy or Warning, not counted <span class="font-mono text-content-strong">{delimited(@summary.not_counted)}</span></span>
          </li>
          <li :if={@show_all and @summary.same > 0} class="flex items-center gap-1.5">
            <span class="size-2 rounded-xs bg-line-default" aria-hidden="true"></span>
            <span>Same as before <span class="font-mono text-content-strong">{delimited(@summary.same)}</span></span>
          </li>
        </ul>
      </div>

      <div role="table" aria-label="Devices that got worse" class="flex flex-col">
        <div role="row" class="flex h-9 items-center gap-4 border-b border-line-default bg-surface-muted px-4 text-label text-content-faint uppercase max-sm:hidden">
          <span role="columnheader" class="w-28 shrink-0">Device</span>
          <span role="columnheader" class="w-52 shrink-0">Before → now</span>
          <span role="columnheader" class="min-w-0 flex-1">Why</span>
          <span role="columnheader" class="w-33 shrink-0">After updating</span>
          <span class="w-6 shrink-0" aria-hidden="true"></span>
        </div>
        <p :if={@worse == []} class="px-4 py-5 text-ui text-content-muted">
          {(@watching? && "None of them has got worse so far.") || "None of them got worse."}
        </p>
        <div
          :for={row <- @worse}
          id={"watch-#{row.device_id}"}
          role="row"
          class="flex min-h-13 items-center gap-4 border-b border-line-subtle px-4 py-2 last:border-b-0 max-sm:flex-wrap max-sm:gap-y-1.5"
        >
          <span role="cell" class="w-28 shrink-0 truncate max-sm:w-full">
            <.link navigate={~p"/org/#{@current_scope.org}/#{@current_scope.product}/devices/#{row.identifier}"} class="font-mono text-xs text-notice-content hover:underline">
              {row.identifier}
            </.link>
          </span>
          <span role="cell" class="flex w-52 shrink-0 items-center gap-1.5">
            <.status before={row.before} />
            <span class="lucide-arrow-right size-3 text-content-faint" aria-label="to"></span>
            <.now row={row} />
          </span>
          <span role="cell" class="min-w-0 flex-1 text-ui text-content-body max-sm:basis-full">{why(row, @labels) || "—"}</span>
          <span role="cell" class="w-33 shrink-0 text-ui text-content-muted max-sm:w-auto">{after_updating(row) || "—"}</span>
          <span role="cell" class="flex w-6 shrink-0 justify-center">
            <button
              :if={dismissible(row, @current_scope)}
              id={"watch-dismiss-#{row.device_id}"}
              type="button"
              phx-click="watch-dismiss-open"
              phx-value-id={dismissible(row, @current_scope)["id"]}
              aria-label={"Dismiss #{why(row, @labels)} on #{row.identifier}"}
              title="Dismiss"
              class="flex size-6 cursor-pointer items-center justify-center rounded text-content-muted hover:bg-surface-muted hover:text-content-strong"
            >
              <span class="lucide-x size-3.5" aria-hidden="true"></span>
            </button>
          </span>
        </div>
      </div>
    </section>
    """
  end

  attr(:step, :map, required: true)
  attr(:entry, :map, required: true)
  attr(:rows, :list, required: true)
  attr(:window, :any, required: true)
  attr(:now, DateTime, required: true)
  attr(:watching?, :boolean, required: true)
  attr(:time_zone, :string, required: true)

  # How long it has watched, along a track from when it started to when it
  # ends, with a dot where each device got better or worse.
  defp timeline(assigns) do
    {started_at, ends_at} = assigns.window
    until = DeploymentGroups.watched_until(assigns.step, assigns.now)
    total = max(DateTime.diff(ends_at, started_at), 1)
    at = fn time -> min(max(DateTime.diff(time, started_at) * 100 / total, 0), 100) end

    assigns =
      assign(assigns,
        started_at: started_at,
        ends_at: ends_at,
        until: until,
        marker: at.(until),
        dots:
          for(
            row <- assigns.rows,
            row.verdict in [:worse, :better] and row.changed_at,
            do: {row, at.(row.changed_at)}
          ),
        previous: assigns.entry.steps |> Enum.filter(&(&1.number < assigns.step.number)) |> List.last(),
        next: Enum.find(assigns.entry.steps, &(&1.number > assigns.step.number))
      )

    ~H"""
    <div class="flex flex-col gap-2 border-b border-line-default px-4 pt-4 pb-5">
      <div class="flex flex-wrap items-baseline justify-between gap-x-4 gap-y-1">
        <p class="flex items-baseline gap-1.5">
          <%= if @watching? do %>
            <span class="text-figure text-content-strong">{DeploymentGroups.time_left(@step, @now)}</span>
            <span class="text-ui text-content-muted">left of {DeploymentGroups.short_duration(DateTime.diff(@ends_at, @started_at))}</span>
          <% else %>
            <span class="text-figure text-content-strong">{DeploymentGroups.short_duration(DateTime.diff(@until, @started_at))}</span>
            <span class="text-ui text-content-muted">of {DeploymentGroups.short_duration(DateTime.diff(@ends_at, @started_at))} watched</span>
          <% end %>
        </p>
        <span class="text-xs text-content-muted">
          Started {to_local_string(@started_at, @time_zone, :short_datetime, false)} · {(@watching? && "ends") || "stopped"} {to_local_string(
            (@watching? && @ends_at) || @until,
            @time_zone,
            :short_datetime,
            false
          )}
        </span>
      </div>

      <div class="relative h-4.5" aria-hidden="true">
        <span class={["absolute inset-x-0 top-1.5 h-1.5 rounded-full", (@watching? && "bg-notice-soft") || "bg-surface-muted"]}></span>
        <span class={["absolute top-1.5 left-0 h-1.5 rounded-full", (@watching? && "bg-notice/45") || "bg-line-control"]} style={"width: #{@marker}%"}></span>
        <span
          :for={{row, position} <- @dots}
          class={[
            "absolute -translate-x-1/2 rounded-full border-2 border-surface-raised",
            (row.verdict == :worse && "top-0.75 size-3 bg-alert") || "top-1 size-2.5 bg-success"
          ]}
          style={"left: #{position}%"}
        ></span>
        <span class={["absolute top-0 h-4.5 w-0.5 -translate-x-1/2 rounded-xs", (@watching? && "bg-notice-content") || "bg-alert"]} style={"left: #{@marker}%"}></span>
      </div>

      <div class="relative flex justify-between gap-3 text-2xs text-content-muted">
        <span :if={@previous}>{DeploymentGroups.step_name(@previous)} done</span>
        <span
          :if={@marker > 15 and @marker < 85}
          class={["absolute -translate-x-1/2 font-medium", (@watching? && "text-notice-content") || "text-alert-content"]}
          style={"left: #{@marker}%"}
        >
          {(@watching? && "Now") || "Stopped"}
        </span>
        <span :if={@next} class="ml-auto">{DeploymentGroups.step_name(@next)} {(@watching? && "starts") || "waiting"}</span>
      </div>
    </div>
    """
  end

  attr(:before, :atom, required: true)

  defp status(assigns) do
    ~H"""
    <.badge tone={tone(@before)} dot>{label(@before)}</.badge>
    """
  end

  attr(:row, :map, required: true)

  # Where a device that got worse is now: what made it count.
  defp now(assigns) do
    ~H"""
    <%= case @row.reason do %>
      <% :reverted -> %>
        <.badge tone="alert" dot>Reverted</.badge>
      <% :quiet -> %>
        <.badge tone="alert" dot>Gone quiet</.badge>
      <% _health -> %>
        <.badge tone={tone(@row.status)} dot>{label(@row.status)}</.badge>
    <% end %>
    """
  end

  defp tone(:healthy), do: "success"
  defp tone(:warning), do: "warning"
  defp tone(:unhealthy), do: "alert"
  defp tone(_unknown), do: "neutral"

  defp label(:healthy), do: "Healthy"
  defp label(:warning), do: "Warning"
  defp label(:unhealthy), do: "Unhealthy"
  defp label(_unknown), do: "Unknown"

  # The header's line: which devices, and how they're judged.
  defp description(step, steps, watched) do
    which =
      case Monitor.watched_steps(step, steps) do
        [one] ->
          "#{ngettext("The 1 device", "The %{count} devices", watched)} #{DeploymentGroups.step_name(one)} updated"

        _several ->
          "#{ngettext("The 1 device", "The %{count} devices", watched)} updated so far"
      end

    how =
      if step.monitor.compare_to_before,
        do: "each compared with its health before updating",
        else: "each judged by its health now"

    "#{which}, #{how}"
  end

  # The squares to draw: every device read with Show all, in identifier
  # order, or only those that changed, worse first.
  defp squares(rows, true), do: Enum.sort_by(rows, & &1.identifier)
  defp squares(rows, false), do: Enum.filter(rows, &(&1.verdict in [:worse, :better]))

  # How many devices the squares leave out.
  defp hidden(_summary, true), do: 0
  defp hidden(summary, false), do: summary.not_counted + summary.same

  defp hidden_note(%{not_counted: 0, same: same}, false), do: "+ #{delimited(same)} the same as before"

  defp hidden_note(%{not_counted: not_counted, same: same}, false),
    do:
      "+ #{delimited(not_counted + same)} others: #{delimited(same)} the same as before, #{delimited(not_counted)} not counted"

  defp square_class(%{verdict: :worse}), do: "bg-alert"
  defp square_class(%{verdict: :better}), do: "bg-success"
  defp square_class(%{verdict: :not_counted, status: :warning}), do: "border-[1.5px] border-warning bg-surface-raised"
  defp square_class(%{verdict: :not_counted}), do: "border-[1.5px] border-alert bg-surface-raised"
  defp square_class(_same), do: "bg-line-default"

  defp verdict_text(:worse), do: "got worse"
  defp verdict_text(:better), do: "got better"
  defp verdict_text(:not_counted), do: "not counted"
  defp verdict_text(:same), do: "the same as before"

  # A square's tooltip line: before and now, and why.
  defp change_line(row, labels) do
    now =
      case row.reason do
        :reverted -> "Reverted"
        :quiet -> "Gone quiet"
        _health -> label(row.status)
      end

    case why(row, labels) do
      nil -> "#{label(row.before)} → #{now}"
      why -> "#{label(row.before)} → #{now} · #{why}"
    end
  end

  # Why a device counts: the firmware it went back to, how long it's been
  # quiet, or what its status names.
  defp why(%{reason: :reverted, firmware_version: version}, _labels),
    do: "Rebooted back onto #{version || "other firmware"}"

  defp why(%{reason: :quiet, disconnected_at: %DateTime{} = at}, _labels), do: "Hasn’t connected since #{from_now(at)}"

  defp why(%{reason: :quiet}, _labels), do: "Hasn’t connected since updating"

  defp why(%{health: health}, labels) do
    case StatusBadge.lead(health, labels) do
      {name, 0} -> name
      {name, more} -> "#{name} and #{more} more"
      # A status kept from before it named its detections.
      nil -> nil
    end
  end

  # How long after its update a device changed, written short.
  defp after_updating(%{updated_at: %DateTime{} = updated_at, changed_at: %DateTime{} = changed_at}) do
    case DateTime.diff(changed_at, updated_at) do
      seconds when seconds >= 0 -> DeploymentGroups.short_duration(seconds)
      _before -> nil
    end
  end

  defp after_updating(_row), do: nil

  # The detection the X dismisses: the one the device's status names, if the
  # member may dismiss its kind. A device that reverted or went quiet has
  # none to dismiss.
  defp dismissible(%{reason: reason, health: health}, scope) when reason in [:unhealthy, :warning] do
    case StatusBadge.lead_cause(health) do
      %{"id" => id, "kind" => kind} = cause when is_integer(id) ->
        detection = %Detection{kind: String.to_existing_atom(kind)}
        authorized?(HealthDetections.dismiss_permission(detection), scope) && cause

      _none ->
        nil
    end
  end

  defp dismissible(_row, _scope), do: nil
end
