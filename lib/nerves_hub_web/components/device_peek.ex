defmodule NervesHubWeb.Components.DevicePeek do
  @moduledoc """
  The panel a row of the devices list opens (`NervesHubWeb.Live.Devices.Index`):
  enough about one device to decide whether to open it, without leaving the
  list.

  Its first section (`focus/5`) is about what the list is narrowed to, when
  that's an anomaly or an outlier the device has, and otherwise a problem
  the device has, then an anomaly of its own, then how it's an outlier,
  unlike its peers (`NervesHubWeb.Components.Outliers.peek_section/1`), then
  an update it is installing or a warning; a device with none of these has
  no such section.
  Its other open anomalies are listed under it, after its problem when the
  first section is about an anomaly or an outlier. The list owns the device,
  its connection status, update progress and anomalies; what the panel
  loads for itself (update attempts, recent activity, the latest metrics)
  arrives in `data`, and its sections show placeholders until then.
  """
  use NervesHubWeb, :component

  import NervesHubWeb.Helpers.Authorization, only: [authorized?: 2]

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Anomalies.PeersDetector
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceFiltering
  alias NervesHub.Devices.Updates
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Names
  alias NervesHubWeb.Components.DateTimes
  alias NervesHubWeb.Components.DeviceHealth.StatusBadge
  alias NervesHubWeb.Components.DeviceList
  alias NervesHubWeb.Components.DevicePage.ActivityTab
  alias NervesHubWeb.Components.DeviceSleep
  alias NervesHubWeb.Components.Fleet
  alias NervesHubWeb.Components.Outliers
  alias Phoenix.LiveView.AsyncResult
  alias Phoenix.LiveView.JS

  require DeviceSleep

  # The metrics shown beside an unhealthy device's reasons, as
  # `{key, label, unit}`, in the order shown. Others stay on the Health tab.
  @metrics [
    {"mem_used_percent", "Memory", "%"},
    {"cpu_usage_percent", "CPU", "%"},
    {"cpu_temp", "Temperature", "°C"},
    {"load_1min", "Load", ""}
  ]

  @typedoc "What the \"why\" section is about, from `reason/3`."
  @type reason ::
          nil
          | {:failing, Detection.t()}
          | {:health, map()}
          | {:not_seen, non_neg_integer() | nil}
          | {:updating, map(), String.t() | nil}

  @doc """
  What the panel's "why" section is about, if anything: failing updates (its
  confirmed failing updates detection, `failing`), a warning or unhealthy
  health report, not being seen for #{DeviceFiltering.not_seen_days()} days
  or more, or an update it is installing, in that order.
  How long it hasn't been seen is nil when its last connection is older than
  any connection record (`Connections.last_seen_unrecorded?/2`).
  """
  @spec reason(Device.t(), String.t() | nil, map() | nil, Detection.t() | nil) :: reason()
  def reason(device, status, progress, failing \\ nil)

  def reason(
        _device,
        _status,
        _progress,
        %Detection{kind: :update_failure, stage: :confirmed, ended_at: nil} = failing
      ), do: {:failing, failing}

  def reason(device, status, progress, _failing),
    do: health_reason(device, status, DeviceList.update_state(device, progress))

  defp health_reason(%Device{latest_health: %{status: status} = health}, _status, _state)
       when status in [:warning, :unhealthy], do: {:health, health}

  defp health_reason(device, status, state) do
    not_seen = DeviceFiltering.not_seen_seconds()

    case {status, last_seen_seconds(device), state} do
      {"online", _seconds, {:updating, progress, version}} -> {:updating, progress, version}
      {"online", _seconds, _state} -> nil
      {_status, seconds, _state} when is_integer(seconds) and seconds >= not_seen -> {:not_seen, seconds}
      {_status, :unrecorded, _state} -> {:not_seen, nil}
      {_status, _seconds, {:updating, progress, version}} -> {:updating, progress, version}
      _ -> nil
    end
  end

  @typedoc "What the panel's first section is about, from `focus/5`."
  @type focus :: {:reason, reason()} | {:anomaly, Anomaly.t()} | {:peers, [Anomaly.t(), ...]}

  @doc """
  What the panel's first section is about, in order of precedence.

  An anomaly of its own or being an outlier when the list is narrowed to it
  (`prefer` `"anomaly"` or `"peers"`) and the device has it, then a problem
  (failing updates, unhealthy), then an anomaly of its own, then being an
  outlier, and then the rest of `reason/4`: a warning, not being seen, or an
  update in progress. `anomalies` are the device's open episodes, as
  `NervesHub.Anomalies.open_for_devices/3` gives them, and `failing` its open
  failing updates detection, if any.
  """
  @spec focus(Device.t(), [Anomaly.t()], String.t(), String.t() | nil, map() | nil, Detection.t() | nil) :: focus()
  def focus(device, anomalies, prefer, status, progress, failing \\ nil) do
    own = Enum.find(anomalies, &(not Anomalies.peers?(&1)))
    peers = Enum.filter(anomalies, &Anomalies.peers?/1)
    reason = reason(device, status, progress, failing)

    case {prefer, own, peers} do
      {"anomaly", %Anomaly{}, _peers} -> {:anomaly, own}
      {"peers", _own, [_ | _]} -> {:peers, peers}
      _other -> unpreferred_focus(reason, own, peers)
    end
  end

  # `focus/5` once the list isn't narrowed to something the device has.
  defp unpreferred_focus(reason, own, peers) do
    cond do
      problem?(reason) -> {:reason, reason}
      match?(%Anomaly{}, own) -> {:anomaly, own}
      peers != [] -> {:peers, peers}
      true -> {:reason, reason}
    end
  end

  defp problem?({:failing, _detection}), do: true
  defp problem?({:health, %{status: :unhealthy}}), do: true
  defp problem?(_reason), do: false

  defp focus_reason({:reason, reason}), do: reason
  defp focus_reason(_unusual), do: nil

  # A problem the device has that the first section isn't about, when the
  # list is narrowed to an anomaly or an outlier it also has.
  defp also_problem({:reason, _reason}, _device, _status, _progress, _failing), do: nil

  defp also_problem(_unusual, device, status, progress, failing) do
    reason = reason(device, status, progress, failing)
    if problem?(reason), do: reason
  end

  # The device's open anomalies the first section isn't about.
  defp other_anomalies({:anomaly, shown}, anomalies), do: Enum.reject(anomalies, &(&1.id == shown.id))
  defp other_anomalies({:peers, _shown}, anomalies), do: Enum.reject(anomalies, &Anomalies.peers?/1)
  defp other_anomalies(_focus, anomalies), do: anomalies

  defp last_seen_seconds(%Device{latest_connection: %{last_seen_at: %DateTime{} = seen}}),
    do: max(DateTime.diff(DateTime.utc_now(), seen), 0)

  defp last_seen_seconds(%Device{latest_connection: connection} = device) do
    if Connections.last_seen_unrecorded?(device, connection), do: :unrecorded
  end

  attr(:device, Device, required: true)

  attr(:status, :string,
    default: nil,
    doc: ~s("online", "offline", "asleep" or "overdue", as the list tracks it; see `DeviceSleep.list_status/2`)
  )

  attr(:progress, :map, default: nil, doc: "the update in progress the list is tracking, if any")
  attr(:data, AsyncResult, required: true, doc: "`%{attempts:, attempt_count:, activity:, metrics:}`, loading at first")
  attr(:current_scope, :map, required: true)

  attr(:anomalies, :list, default: [], doc: "the device's open anomaly episodes the viewer sees")
  attr(:failing, :any, default: nil, doc: "the device's open failing updates detection, if any")
  attr(:prefer, :string, default: "", doc: "the reason the list is narrowed to")
  attr(:family, :string, default: "", doc: "the family of metrics Outliers is narrowed to, if any")
  attr(:time_zone, :string, default: "Etc/UTC")

  attr(:comparison, AsyncResult,
    default: nil,
    doc: "for a device unlike its peers, `NervesHub.Insights.Outliers.compare/3`"
  )

  attr(:docked, :boolean,
    default: false,
    doc: "beside the list on a wide screen, which makes room for it, rather than over it"
  )

  attr(:list_query, :string,
    default: "",
    doc: "the list, for the device's page to step through (`NervesHubWeb.Helpers.DeviceListParams.to_query/1`)"
  )

  @doc """
  The panel, fixed to the right of the page below the top bar. On a phone it
  is a sheet over the bottom of the list instead, with buttons for the
  previous and next device in place of the arrow keys.
  """
  def panel(assigns) do
    focus = focus(assigns.device, assigns.anomalies, assigns.prefer, assigns.status, assigns.progress, assigns.failing)

    assigns =
      assigns
      |> assign(:focus, focus)
      |> assign(:reason, focus_reason(focus))
      |> assign(:also, other_anomalies(focus, assigns.anomalies))
      |> assign(:problem, also_problem(focus, assigns.device, assigns.status, assigns.progress, assigns.failing))
      |> assign(:online?, assigns.status == "online")
      |> assign(:sleeping?, DeviceSleep.sleeping_status?(assigns.status))
      |> assign(:path, ~p"/org/#{assigns.current_scope.org}/#{assigns.current_scope.product}/devices/#{assigns.device}")

    ~H"""
    <div class="fixed inset-0 z-50 bg-backdrop sm:hidden" phx-click="close-peek" aria-hidden="true"></div>
    <aside
      id="device-peek"
      phx-hook="DevicePeek"
      data-device-id={@device.id}
      aria-labelledby="peek-title"
      class={[
        "fixed top-(--topbar-height) right-0 bottom-0 z-40 flex w-150 max-w-full flex-col border-l border-line-default bg-surface-raised shadow-[-12px_0_32px_-12px_rgb(0_0_0/0.18)]",
        "max-sm:top-auto max-sm:left-0 max-sm:z-50 max-sm:max-h-[88dvh] max-sm:w-full max-sm:rounded-t-xl max-sm:border-t max-sm:border-l-0 max-sm:shadow-[0_-12px_32px_rgb(0_0_0/0.18)]",
        @docked && "lg:shadow-none"
      ]}
    >
      <div class="mx-auto mt-2 h-1 w-9 shrink-0 rounded-full bg-line-strong sm:hidden" aria-hidden="true"></div>
      <div class="min-h-0 flex-1 overflow-y-auto pb-10 max-sm:pb-0">
        <header class="border-b border-line-default px-6 pt-5 pb-4.5 max-sm:px-4 max-sm:pt-3 max-sm:pb-3.5">
          <div class="flex items-center gap-3 max-sm:gap-2">
            <DeviceSleep.sleep_mark :if={@sleeping?} status={@status} title={DeviceSleep.describe(@device.latest_connection) || "Asleep"} />
            <.status_dot :if={!@sleeping?} class={["size-2 shrink-0", if(@online?, do: "bg-status-online", else: "bg-status-offline")]} />
            <h2 id="peek-title" class="min-w-0 truncate font-mono text-xl/6.5 font-medium text-content-strong max-sm:text-base/6">
              {@device.identifier}
            </h2>
            <.button type="link" size="sm" navigate={@path <> @list_query} data-peek-open class="ml-auto shrink-0 max-sm:hidden">
              Open device <span class="lucide-arrow-right size-3.5" aria-hidden="true"></span>
            </.button>
            <div class="ml-auto flex shrink-0 gap-1.5 sm:hidden">
              <.button type="button" square aria-label="Previous device" phx-click={JS.push("peek-move", value: %{by: -1})} class="max-sm:size-9">
                <span class="lucide-chevron-up size-4" aria-hidden="true"></span>
              </.button>
              <.button type="button" square aria-label="Next device" phx-click={JS.push("peek-move", value: %{by: 1})} class="max-sm:size-9">
                <span class="lucide-chevron-down size-4" aria-hidden="true"></span>
              </.button>
            </div>
            <.button type="button" size="sm" square aria-label="Close" title="Close" phx-click="close-peek" class="shrink-0 max-sm:size-9 max-sm:border-transparent">
              <span class="lucide-x size-3.5 max-sm:size-4" aria-hidden="true"></span>
            </.button>
          </div>
          <%!-- Indented to the identifier: past the 8px dot or the 12px z's, and the gap after it. --%>
          <div class={[
            "mt-2 flex flex-wrap items-center gap-x-2 gap-y-1 text-ui/4 text-content-muted max-sm:mt-1.5",
            if(@sleeping?, do: "pl-6 max-sm:pl-5", else: "pl-5 max-sm:pl-4")
          ]}>
            <span :if={@online?}><span class="font-medium text-success-content">Online</span> {DeviceList.connected_for(@device.latest_connection)}</span>
            <DeviceSleep.sleep_summary :if={@online? or @sleeping?} id="peek-sleep-status" connection={@device.latest_connection} compact />
            <span :if={!@online? and !@sleeping?} class="font-medium text-content-body">Offline</span>
            <.dot_separator :if={StatusBadge.concerning?(@device.latest_health)} />
            <StatusBadge.render :if={StatusBadge.concerning?(@device.latest_health)} health={@device.latest_health} />
            <.dot_separator :if={@device.firmware_metadata} />
            <span :if={@device.firmware_metadata} class="font-mono text-xs">{@device.firmware_metadata.platform}</span>
            <.dot_separator :if={@device.deployment_group} />
            <span :if={@device.deployment_group}>{@device.deployment_group.name}</span>
            <.dot_separator :if={@device.firmware_metadata} />
            <span :if={@device.firmware_metadata} class="font-mono text-xs">{@device.firmware_metadata.version}</span>
          </div>
        </header>

        <Outliers.peek_section
          :if={match?({:peers, _}, @focus)}
          outlier={PeersDetector.as_outlier(elem(@focus, 1))}
          family={@family}
          comparison={@comparison || AsyncResult.loading()}
        />
        <.anomaly :if={match?({:anomaly, _}, @focus)} anomaly={elem(@focus, 1)} time_zone={@time_zone} current_scope={@current_scope} />
        <.why reason={@reason} device={@device} data={@data} time_zone={@time_zone} />
        <.also :if={@also != [] or @problem} anomalies={@also} problem={@problem} device={@device} />

        <div class="flex flex-wrap items-center gap-2 border-b border-line-default px-6 py-4">
          <.button :if={@online? && authorized?(:"device:console", @current_scope)} type="link" size="sm" navigate={"#{@path}/console#{@list_query}"}>
            <span class="lucide-terminal size-3.5" aria-hidden="true"></span> Console
          </.button>
          <.button :if={match?({:failing, _}, @reason || @problem)} type="link" size="sm" navigate={"#{@path}/firmware_history#{@list_query}"}>
            <span class="lucide-list-restart size-3.5" aria-hidden="true"></span> Update attempts
          </.button>
          <.button
            :if={@also != [] or elem(@focus, 0) != :reason or match?({:health, _}, @reason || @problem)}
            type="link"
            size="sm"
            navigate={"#{@path}/health#{@list_query}"}
          >
            <span class="lucide-heart-pulse size-3.5" aria-hidden="true"></span> Health history
          </.button>
          <.button
            :if={authorized?(:"device:reboot", @current_scope)}
            type="button"
            size="sm"
            phx-click="peek-reboot"
            data-confirm={"Reboot #{@device.identifier}?"}
            disabled={!@online?}
            title={reboot_title(@online?, @sleeping?)}
          >
            <span class="lucide-rotate-ccw size-3.5" aria-hidden="true"></span> Reboot…
          </.button>
        </div>

        <section aria-labelledby="peek-activity" class="border-b border-line-default px-6 py-5">
          <h3 id="peek-activity" class="text-label font-medium text-content-faint uppercase">Recent activity</h3>
          <ul :if={!@data.ok?} class="mt-3 flex flex-col gap-3" aria-hidden="true">
            <li :for={_ <- 1..3} class="h-4 w-2/3 animate-pulse rounded bg-surface-muted"></li>
          </ul>
          <p :if={@data.ok? && @data.result.activity == []} class="mt-3 text-ui/4 text-content-faint">Nothing yet.</p>
          <ul :if={@data.ok? && @data.result.activity != []} id="peek-activity-entries" class="mt-2 flex flex-col">
            <li :for={entry <- @data.result.activity} class="flex min-h-8 items-center gap-2.5">
              <span class={[ActivityTab.kind_icon(entry.kind), "size-3.5 shrink-0 text-content-muted"]} aria-hidden="true"></span>
              <span class="min-w-0 grow truncate text-ui/4 text-content-body" title={entry.description}>{entry.description}</span>
              <span class="shrink-0 text-xs whitespace-nowrap text-content-faint">{ago(entry.inserted_at)}</span>
            </li>
          </ul>
          <.link navigate={"#{@path}/activity#{@list_query}"} class="mt-2 inline-flex items-center gap-1 text-ui/4 text-content-muted hover:text-content-strong">
            All activity <span class="lucide-arrow-right size-3" aria-hidden="true"></span>
          </.link>
        </section>

        <dl class="px-6 [&>div]:flex [&>div]:min-h-9 [&>div]:items-center [&>div]:border-b [&>div]:border-line-subtle [&>div]:text-ui/4">
          <div>
            <dt class="w-33 shrink-0 text-content-muted">Deployment group</dt>
            <dd :if={@device.deployment_group} class="flex min-w-0 items-center gap-1.5 text-content-body">
              <.link
                navigate={~p"/org/#{@current_scope.org}/#{@current_scope.product}/deployment_groups/#{@device.deployment_group}"}
                class="truncate text-content-strong hover:underline hover:decoration-line-strong"
              >
                {@device.deployment_group.name}
              </.link>
              <.group_release device={@device} />
            </dd>
            <dd :if={!@device.deployment_group} class="text-content-faint">None</dd>
          </div>
          <div>
            <dt class="w-33 shrink-0 text-content-muted">{connection_label(@device, @online?)}</dt>
            <dd class="flex min-w-0 items-center gap-2 text-content-body">
              <span>{connection_time(@device, @online?)}</span>
              <span :if={@device.latest_connection && @device.latest_connection.ip_address} class="font-mono text-xs text-content-muted">
                {@device.latest_connection.ip_address}
              </span>
            </dd>
          </div>
          <div class="py-1.5">
            <dt class="w-33 shrink-0 text-content-muted">Tags</dt>
            <dd :if={@device.tags not in [nil, []]} class="flex flex-wrap gap-1">
              <.tag :for={tag <- @device.tags}>{tag}</.tag>
            </dd>
            <dd :if={@device.tags in [nil, []]} class="text-content-faint">None</dd>
          </div>
        </dl>
      </div>

      <div class="shrink-0 border-t border-line-default px-4 pt-3 pb-[max(--spacing(3),env(safe-area-inset-bottom))] sm:hidden">
        <.button type="link" style="primary" navigate={@path <> @list_query} class="h-11 w-full justify-center text-sm">
          Open device <span class="lucide-arrow-right size-3.5" aria-hidden="true"></span>
        </.button>
      </div>

      <footer class="absolute inset-x-0 bottom-0 flex h-10 items-center gap-5 border-t border-line-default bg-surface-raised px-6 text-xs text-content-muted max-sm:hidden">
        <span class="flex items-center gap-1.5"><.kbd>↑</.kbd><.kbd>↓</.kbd>
        Next device</span>
        <span class="flex items-center gap-1.5"><.kbd>↵</.kbd>
        Open device</span>
        <span class="flex items-center gap-1.5"><.kbd>esc</.kbd>
        Close</span>
      </footer>
    </aside>
    """
  end

  attr(:anomaly, Anomaly, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :map, required: true)

  # An anomaly of the device's own: its stage and when it began, how long the
  # metric has been above its usual range (below, for one that goes `:down`),
  # what it reads against that range, and for a member who may, the buttons
  # that dismiss it. The chart behind it is on the Health tab.
  defp anomaly(assigns) do
    assigns =
      assigns
      |> assign(:duration, Anomalies.format_duration(DateTime.diff(DateTime.utc_now(), assigns.anomaly.started_at)))
      |> assign(:moving, if(assigns.anomaly.direction == :down, do: "falling", else: "climbing"))

    ~H"""
    <section id="peek-why" class="border-b border-line-default px-6 py-5">
      <p class="text-label font-medium text-anomaly-content uppercase">
        Anomaly · {if @anomaly.stage == :confirmed, do: "Confirmed", else: "Suspected"} · since {DateTimes.to_local_string(
          @anomaly.started_at,
          @time_zone,
          :short_datetime,
          false
        )}
      </p>
      <p class="mt-1.5 text-base/5.5 font-semibold text-content-strong">
        {Anomalies.metric_name(@anomaly.key)} has been {@moving} for {@duration}
      </p>
      <dl class="mt-4 grid grid-cols-3 overflow-hidden rounded-card border border-anomaly-line">
        <div class="px-3 py-2.5">
          <dt class="text-label font-medium text-content-faint uppercase">Now</dt>
          <dd class="mt-0.5 font-mono text-figure-sm font-normal text-anomaly-content">{Anomalies.format_value(@anomaly.key, @anomaly.latest, @anomaly.usual_low, @anomaly.usual_high)}</dd>
        </div>
        <div class="border-l border-line-subtle px-3 py-2.5">
          <dt class="text-label font-medium text-content-faint uppercase">Usual</dt>
          <dd class="mt-0.5 font-mono text-figure-sm font-normal text-content-strong">
            {Anomalies.format_range(@anomaly.key, @anomaly.usual_low, @anomaly.usual_high)}
          </dd>
        </div>
        <div class="border-l border-line-subtle px-3 py-2.5">
          <dt class="text-label font-medium text-content-faint uppercase">Peak</dt>
          <dd class="mt-0.5 font-mono text-figure-sm font-normal text-content-strong">{Anomalies.format_value(@anomaly.key, @anomaly.peak || @anomaly.latest, @anomaly.usual_low, @anomaly.usual_high)}</dd>
        </div>
      </dl>
      <div :if={authorized?(:"anomaly:dismiss", @current_scope)} class="mt-4 flex flex-wrap items-center gap-x-3 gap-y-2">
        <.button
          id="peek-anomaly-expected"
          size="sm"
          phx-click="peek-anomaly-dismiss"
          phx-value-id={@anomaly.id}
          phx-value-feedback="expected"
          data-confirm="Dismiss it as an expected change? Its usual range is relearned from the new level."
        >
          Expected change
        </.button>
        <.button
          id="peek-anomaly-not-a-problem"
          size="sm"
          phx-click="peek-anomaly-dismiss"
          phx-value-id={@anomaly.id}
          phx-value-feedback="not_a_problem"
          data-confirm="Dismiss it as not a problem? It counts as a false alarm, and its usual range is relearned."
        >
          Not a problem
        </.button>
        <span class="text-xs text-content-faint">Either one ends it and teaches the detector</span>
      </div>
    </section>
    """
  end

  attr(:anomalies, :list, required: true)
  attr(:problem, :any, default: nil, doc: "a problem from `reason/3` the first section isn't about")
  attr(:device, Device, required: true)

  # The device's problem, when the first section isn't about it, and its
  # other open anomalies, a line each, under the first section.
  defp also(assigns) do
    ~H"""
    <section id="peek-also" aria-labelledby="peek-also-title" class="border-b border-line-default px-6 py-4">
      <h3 id="peek-also-title" class="text-label font-medium text-content-faint uppercase">Also needs attention for</h3>
      <ul class="mt-2 flex flex-col gap-1.5">
        <li :if={@problem} id="peek-also-problem" class="text-ui/5 text-content-body">
          <.problem_line problem={@problem} device={@device} />
        </li>
        <li :for={anomaly <- @anomalies} class="text-ui/5 text-content-body">
          <.also_line anomaly={anomaly} />
        </li>
      </ul>
    </section>
    """
  end

  attr(:anomaly, Anomaly, required: true)

  defp also_line(assigns) do
    assigns =
      assign(assigns,
        peers?: Anomalies.peers?(assigns.anomaly),
        duration: Anomalies.format_duration(DateTime.diff(DateTime.utc_now(), assigns.anomaly.started_at))
      )

    ~H"""
    <span :if={@peers?}>
      <span class="font-medium text-outlier-content">Outlier for {@duration}</span>
      · {Outliers.label(@anomaly.key)} {Outliers.value(@anomaly.key, @anomaly.latest)} against {Outliers.value(@anomaly.key, @anomaly.typical)} typical on {group_label(@anomaly)}
    </span>
    <span :if={!@peers?}>
      <span class="font-medium text-anomaly-content">{if @anomaly.stage == :suspected, do: "Suspected anomaly", else: "Anomaly"} for {@duration}</span>
      · {Anomalies.metric_name(@anomaly.key)} {Anomalies.format_value(@anomaly.key, @anomaly.latest, @anomaly.usual_low, @anomaly.usual_high)}, usually {Anomalies.format_range(
        @anomaly.key,
        @anomaly.usual_low,
        @anomaly.usual_high
      )}
    </span>
    """
  end

  attr(:problem, :any, required: true)
  attr(:device, Device, required: true)

  defp problem_line(%{problem: {:failing, detection}} = assigns) do
    assigns = assign(assigns, :line, Names.update_failure(detection, in_a_row: true))

    ~H"""
    <span class="font-medium text-update-failure-content">Failing updates</span> · {@line}
    """
  end

  defp problem_line(%{problem: {:health, health}} = assigns) do
    assigns = assign(assigns, :summary, DeviceList.health_summary(health))

    ~H"""
    <span class="font-medium text-alert-content">Unhealthy</span> · {@summary}
    """
  end

  # The firmware and memory size a peers episode's device was compared on.
  defp group_label(%Anomaly{} = anomaly), do: Outliers.group_label(PeersDetector.as_outlier([anomaly]).group)

  attr(:reason, :any, required: true)
  attr(:device, Device, required: true)
  attr(:data, AsyncResult, required: true)
  attr(:time_zone, :string, default: "Etc/UTC")

  defp why(%{reason: nil} = assigns), do: ~H""

  defp why(%{reason: {:failing, detection}} = assigns) do
    assigns =
      assigns
      |> assign(:line, Names.update_failure(detection, in_a_row: true))
      |> assign(:firmware, Names.firmware_name(Detection.update_failure(detection).target))
      |> assign(:penalty_until, penalty_until(assigns.device))

    ~H"""
    <section id="peek-why" class="border-b border-line-default px-6 py-5">
      <p class="text-label font-medium text-update-failure-content uppercase">Failing updates</p>
      <p class="mt-1.5 text-base/5.5 font-semibold text-content-strong">
        {@line}{latest_reason(@data)}
      </p>
      <p :if={@penalty_until} id="peek-why-penalty" class="mt-1.5 text-ui text-content-body">
        {if @device.deployment_group, do: @device.deployment_group.name, else: "Its deployment group"} holds it in the penalty box until
        <.local_datetime
          at={@penalty_until}
          time_zone={@time_zone}
          format={:short_datetime}
          zone_label={false}
        />, then sends {@firmware} again.
      </p>
      <div :if={!@data.ok?} class="mt-4 h-24 animate-pulse rounded-card bg-surface-muted" aria-hidden="true"></div>
      <div :if={@data.ok? && @data.result.attempts != []} class="mt-4 overflow-hidden rounded-card border border-line-default">
        <table class="w-full text-left text-ui/4">
          <thead>
            <tr class="h-8 bg-surface-muted [&>th]:px-3 [&>th]:text-label [&>th]:font-medium [&>th]:text-content-faint [&>th]:uppercase">
              <th class="w-14">Try</th>
              <th class="w-28">When</th>
              <th class="w-24">Outcome</th>
              <th>Error</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={{attempt, try} <- numbered(@data.result)} class="h-9 border-t border-line-subtle [&>td]:px-3">
              <td class="font-mono text-xs text-content-muted">#{try}</td>
              <td class="whitespace-nowrap text-content-body">{ago(attempt.timestamp)}</td>
              <td class={["whitespace-nowrap", outcome_colour(attempt.status)]}>{outcome(attempt.status)}</td>
              <td class="max-w-0 truncate text-content-body" title={attempt.reason}>{attempt.reason || "—"}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>
    """
  end

  # Leads with the detection the badge names, and how long it has counted,
  # then the others that count, each with when it began.
  defp why(%{reason: {:health, health}} = assigns) do
    lead = StatusBadge.lead_cause(health)

    assigns =
      assign(assigns,
        health: health,
        summary: health_title(health, lead),
        lines: for(cause <- StatusBadge.causes(health), cause != lead, do: cause)
      )

    ~H"""
    <section id="peek-why" class="border-b border-line-default px-6 py-5">
      <p class={[
        "text-label font-medium uppercase",
        if(@health.status == :unhealthy, do: "text-alert-content", else: "text-warning-content")
      ]}>
        {if @health.status == :unhealthy, do: "Unhealthy", else: "Warning"}
      </p>
      <p class="mt-1.5 text-base/5.5 font-semibold text-content-strong">{@summary}</p>
      <p :for={cause <- @lines} class="mt-1 text-ui/5 text-content-muted">
        {Names.cause(cause)}{StatusBadge.since(cause["since"], @time_zone, ", ")}
      </p>
      <div :if={!@data.ok?} class="mt-4 h-15 animate-pulse rounded-card bg-surface-muted" aria-hidden="true"></div>
      <dl :if={@data.ok? && metrics(@data.result.metrics) != []} class="mt-4 grid grid-cols-4 overflow-hidden rounded-card border border-line-default">
        <div :for={{label, value} <- metrics(@data.result.metrics)} class="border-l border-line-subtle px-3 py-2.5 first:border-l-0">
          <dt class="text-label font-medium text-content-faint uppercase">{label}</dt>
          <dd class="mt-0.5 font-mono text-figure-sm font-normal text-content-strong">{value}</dd>
        </div>
      </dl>
    </section>
    """
  end

  defp why(%{reason: {:not_seen, nil}} = assigns) do
    ~H"""
    <section id="peek-why" class="border-b border-line-default px-6 py-5">
      <p class="text-label text-alert-content uppercase">Last seen unknown</p>
      <p class="mt-1.5 text-base/5.5 font-semibold text-content-strong">Last connected before connection records were kept</p>
      <p :if={@device.first_seen_at} class="mt-1 text-ui/5 text-content-muted">First seen {Calendar.strftime(@device.first_seen_at, "%-d %b %Y")}</p>
    </section>
    """
  end

  defp why(%{reason: {:not_seen, seconds}} = assigns) do
    assigns = assign(assigns, :seconds, seconds)

    ~H"""
    <section id="peek-why" class="border-b border-line-default px-6 py-5">
      <p class="text-label font-medium text-alert-content uppercase">Not seen in {Fleet.duration(@seconds)}</p>
      <p class="mt-1.5 text-base/5.5 font-semibold text-content-strong">
        Last seen {Calendar.strftime(@device.latest_connection.last_seen_at, "%-d %b %Y")}{last_ip(@device)}
      </p>
    </section>
    """
  end

  defp why(%{reason: {:updating, progress, version}} = assigns) do
    assigns = assign(assigns, stage: progress[:stage], percent: progress[:percent] || 0, version: version)

    ~H"""
    <section id="peek-why" class="border-b border-line-default px-6 py-5">
      <p class="text-label font-medium text-notice-content uppercase">Updating</p>
      <p class="mt-1.5 text-base/5.5 font-semibold text-content-strong">
        {if @version, do: "Installing ", else: "Installing an update"}<span :if={@version} class="font-mono">{@version}</span>
      </p>
      <div class="mt-3 flex items-center gap-3">
        <span class="flex h-1.5 flex-1 rounded-full bg-line-subtle" aria-hidden="true">
          <span class="h-1.5 rounded-full bg-primary" style={"width: #{min(@percent, 100)}%"}></span>
        </span>
        <span class="font-mono text-xs text-content-muted">{@stage} {@percent}%</span>
      </div>
    </section>
    """
  end

  attr(:device, Device, required: true)

  # Where the device stands against its group's release, beside the group's name.
  defp group_release(assigns) do
    assigns = assign(assigns, :state, DeviceList.update_state(assigns.device, nil))

    ~H"""
    <span :if={@state == :up_to_date} class="shrink-0 text-content-muted">up to date</span>
    <span :if={release_version(@state)} class="shrink-0 text-content-muted">
      wants <span class="font-mono text-xs">{release_version(@state)}</span>
    </span>
    <span :if={@state == :group_paused} class="shrink-0 text-content-faint">paused</span>
    """
  end

  defp release_version({:waiting, version}), do: version
  defp release_version({:failing, version, _failures}), do: version
  defp release_version(_state), do: nil

  slot(:inner_block, required: true)

  defp kbd(assigns) do
    ~H"""
    <kbd class="inline-flex h-4.5 min-w-4.5 items-center justify-center rounded border border-line-default px-1 font-sans text-2xs/3.5 text-content-muted">
      {render_slot(@inner_block)}
    </kbd>
    """
  end

  defp dot_separator(assigns) do
    ~H"""
    <span class="text-content-faint" aria-hidden="true">·</span>
    """
  end

  defp reboot_title(true, _sleeping?), do: nil
  defp reboot_title(false, true), do: "The device is asleep"
  defp reboot_title(false, false), do: "The device is offline"

  defp connection_label(_device, true), do: "Connected"
  defp connection_label(%Device{latest_connection: %{last_seen_at: %DateTime{}}}, false), do: "Last seen"
  defp connection_label(device, false), do: if(unrecorded?(device), do: "Last seen", else: "Connection")

  defp connection_time(%Device{latest_connection: %{established_at: %DateTime{} = at}}, true), do: ago(at)
  defp connection_time(%Device{latest_connection: %{last_seen_at: %DateTime{} = at}}, false), do: ago(at)
  defp connection_time(device, _online?), do: if(unrecorded?(device), do: "Unknown", else: "Never connected")

  defp unrecorded?(%Device{latest_connection: connection} = device),
    do: Connections.last_seen_unrecorded?(device, connection)

  # "12 minutes ago", or "just now" under a minute.
  defp ago(%DateTime{} = at) do
    case DateTime.diff(DateTime.utc_now(), at) do
      seconds when seconds < 60 -> "just now"
      seconds -> "#{Fleet.duration(seconds)} ago"
    end
  end

  defp ago(%NaiveDateTime{} = at), do: ago(DateTime.from_naive!(at, "Etc/UTC"))

  # ": <the latest attempt's error>", once the attempts have loaded.
  defp latest_reason(%AsyncResult{ok?: true, result: %{attempts: [%{reason: reason} | _]}})
       when is_binary(reason) and reason != "", do: ": #{reason}"

  defp latest_reason(_data), do: ""

  # Attempts come newest first, so the newest is numbered the attempt count.
  defp numbered(%{attempts: attempts, attempt_count: count}) do
    Enum.with_index(attempts, fn attempt, index -> {attempt, count - index} end)
  end

  defp outcome(:succeeded), do: "Succeeded"
  defp outcome(:rescheduled), do: "Rescheduled"
  defp outcome(:failed), do: "Failed"
  defp outcome(:ignored), do: "Ignored"
  defp outcome(:expired), do: "Expired"
  defp outcome(:abandoned), do: "Abandoned"

  defp outcome_colour(:succeeded), do: "text-success-content"
  defp outcome_colour(:rescheduled), do: "text-content-muted"
  defp outcome_colour(_status), do: "text-alert-content"

  # "Memory over 85% for 26 h", or what the list says when nothing does.
  defp health_title(_health, %{"since" => since} = lead) when is_binary(since) do
    case DateTime.from_iso8601(since) do
      {:ok, at, _offset} -> "#{Names.cause(lead)} for #{Fleet.duration(max(DateTime.diff(DateTime.utc_now(), at), 0))}"
      _not_a_time -> Names.cause(lead)
    end
  end

  defp health_title(_health, %{} = lead), do: Names.cause(lead)
  defp health_title(health, nil), do: upcase_first(DeviceList.health_summary(health))

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp upcase_first(text), do: text

  defp last_ip(%Device{latest_connection: %{ip_address: ip}}) when is_binary(ip), do: ", from #{ip}"
  defp last_ip(_device), do: ""

  # The latest values of the metrics the panel shows, as `{label, value}`.
  defp metrics(latest) do
    Enum.flat_map(@metrics, fn {key, label, unit} ->
      case latest[key] do
        value when is_number(value) -> [{label, "#{DeviceList.format_number(value)}#{unit}"}]
        _ -> []
      end
    end)
  end

  # When the device's deployment group sends it firmware again, while it's
  # in the penalty box.
  defp penalty_until(%Device{} = device) do
    if Updates.device_in_penalty_box?(device), do: device.updates_blocked_until
  end
end
