defmodule NervesHubWeb.Components.DevicePage.HealthTab do
  use NervesHubWeb, tab_component: :health

  import Number.Delimit, only: [number_to_delimited: 2]

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.Accounts.User.DisplayPreferences
  alias NervesHub.Anomalies
  alias NervesHub.Devices.ConnectionTimeline
  alias NervesHub.Devices.Health
  alias NervesHub.Devices.Metrics
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Names
  alias NervesHub.HealthDetections.Status
  alias NervesHub.HealthDetections.Timeline
  alias NervesHub.Helpers.RelativeTime
  alias NervesHub.Insights.Outliers
  alias NervesHub.Products
  alias NervesHub.Products.HealthProfiles
  alias NervesHubWeb.Components.AnomalyDismissal
  alias NervesHubWeb.Components.DateTimes
  alias NervesHubWeb.Components.DetectionDismissal
  alias NervesHubWeb.Components.DeviceHealth.MetricLabels
  alias NervesHubWeb.Components.DeviceHealth.StatusBadge
  alias NervesHubWeb.Components.DevicePage.HealthTimeline
  alias NervesHubWeb.Components.Fleet
  alias NervesHubWeb.Components.Outliers, as: OutliersView
  alias NervesHubWeb.Components.Utils
  alias Phoenix.LiveView.AsyncResult

  @time_frame_opts [
    {"hour", 3},
    {"day", 1},
    {"day", 7}
  ]
  @default_time_frame {"hour", 3}

  @manual_metrics [
    "cpu_temp",
    "cpu_usage_percent",
    "mem_used_mb",
    "mem_size_mb",
    "mem_used_percent",
    "load_1min",
    "load_5min",
    "load_15min",
    "disk_used_percentage",
    "disk_total_kb",
    "disk_available_kb",
    "timestamp"
  ]

  @load_keys ["load_1min", "load_5min", "load_15min"]

  # Will not be rendered as chart: sizes that only qualify another metric.
  @no_chart_metrics [
    "mem_size_mb",
    "disk_total_kb",
    "disk_available_kb"
  ]

  # A chart that another one makes redundant, charted only when the device
  # doesn't report the one that replaces it: the 15 minute load average reads
  # as the trend the shorter ones are noise around, and memory as a share of
  # the total says what the megabytes do.
  @superseded_charts %{
    "load_1min" => "load_15min",
    "load_5min" => "load_15min",
    "mem_used_mb" => "mem_used_percent"
  }

  # The well-known metrics' chart titles, each with the unit or window shown
  # faintly beside it, in the order they're charted. Other metrics follow.
  @chart_titles %{
    "cpu_usage_percent" => {"CPU usage", "%"},
    "mem_used_percent" => {"Memory used", "%"},
    "mem_used_mb" => {"Memory used", "MB"},
    "disk_used_percentage" => {"Disk used", "%"},
    "cpu_temp" => {"CPU temperature", "°C"},
    "load_15min" => {"Load average", "15 min"},
    "load_5min" => {"Load average", "5 min"},
    "load_1min" => {"Load average", "1 min"}
  }

  @chart_order ~w(cpu_usage_percent mem_used_percent mem_used_mb disk_used_percentage cpu_temp load_15min load_5min load_1min)

  @tick_interval 55_000

  def tab_params(_params, _uri, socket) do
    profile = HealthProfiles.resolve(socket.assigns.device)

    socket
    |> schedule_tick()
    |> update_from_and_until_timestamps()
    |> assign(:time_frame_opts, @time_frame_opts)
    # The charts read ClickHouse; the numbers above them do not. Without a
    # ClickHouse the tab still has current values to show, so the tab stays and
    # the charts say why they are empty.
    |> assign(:analytics_enabled, analytics_enabled?())
    |> assign(:latest_metrics, Metrics.get_latest_metric_set(socket.assigns.device.id))
    |> assign(:health_profile, profile)
    |> assign(:threshold_specs, threshold_specs(profile))
    |> assign(:custom_health_labels, Products.custom_health_metrics_labels(socket.assigns.product))
    |> assign(:editing_label_key, nil)
    |> assign(:chart_data, %{})
    |> assign(:has_chart_data, %{})
    |> assign(:offline_periods, [])
    |> assign(:health_timeline, nil)
    |> assign(:zoom, nil)
    |> assign(:peer_bands_reading, nil)
    |> assign(:anomaly_updates, %{})
    |> assign(:detection_dismiss, nil)
    |> assign(:open_detections, HealthDetections.open_on_device(socket.assigns.current_scope, socket.assigns.device))
    |> async_assign_charts()
    |> load_timeline()
    |> load_peers()
    |> load_anomalies()
    |> cont()
  end

  # `:analytics_enabled` is deliberately absent: the Logs, Errors and Data
  # History tabs set it too, and `cleanup/0` runs for every inactive tab -- a
  # shared key listed here is deleted out from under whichever tab is active.
  # See `NervesHubWeb.Components.DevicePage.TabCleanupTest`.
  def cleanup() do
    [
      :time_frame,
      :time_frame_opts,
      :charts,
      :chart_data,
      :has_chart_data,
      :custom_health_labels,
      :editing_label_key,
      :health_profile,
      :offline_periods,
      :health_timeline,
      :zoom,
      :peers,
      :peer_bands,
      :peer_bands_reading,
      :open_anomalies,
      :anomaly_bands,
      :anomaly_updates,
      :anomalies_read_at,
      :open_detections,
      :detection_dismiss
    ]
  end

  def hooked_async("load_chart:" <> key, {:ok, results}, socket) do
    socket
    |> put_chart_data(key, AsyncResult.ok(chart_data(socket, key), results))
    |> halt()
  end

  def hooked_async("load_chart:" <> key, {:exit, reason}, socket) do
    _ =
      Sentry.capture_message("Unexpected error when loading device health charts",
        extra: %{key: key, reason: reason},
        result: :none
      )

    socket
    |> put_chart_data(key, AsyncResult.failed(chart_data(socket, key), {:exit, reason}))
    |> halt()
  end

  def hooked_async("update_chart:" <> key, {:ok, results}, socket) do
    socket
    |> put_has_chart_data(key, Enum.any?(results))
    |> push_event("update-charts", Map.merge(%{key: key, data: results}, time_frame_bounds(socket)))
    |> halt()
  end

  def hooked_async("update_chart:" <> key, {:exit, reason}, socket) do
    _ =
      Sentry.capture_message("Unexpected error when updating device health charts",
        extra: %{key: key, reason: reason},
        result: :none
      )

    halt(socket)
  end

  def hooked_async("load_timeline", {:ok, {timeline, periods}}, socket) do
    socket
    |> assign(:health_timeline, timeline)
    |> assign(:offline_periods, periods)
    |> push_event("offline-periods", %{periods: periods})
    |> halt()
  end

  # The charts are still worth showing without the timeline and its
  # offline spans.
  def hooked_async("load_timeline", {:exit, reason}, socket) do
    _ =
      Sentry.capture_message("Unexpected error when loading the device's health timeline",
        extra: %{device_id: socket.assigns.device.id, reason: reason},
        result: :none
      )

    halt(socket)
  end

  def hooked_async("load_peers", {:ok, comparison}, socket) do
    socket
    |> assign(:peers, AsyncResult.ok(socket.assigns.peers, comparison))
    |> load_peer_bands()
    |> halt()
  end

  # The tab is whole without its peers: it says nothing of them.
  def hooked_async("load_peers", {:exit, reason}, socket) do
    socket
    |> assign(:peers, AsyncResult.failed(socket.assigns.peers, {:exit, reason}))
    |> halt()
  end

  # A band is for the time frame `peer_bands_reading` names. One for a time
  # frame since left is dropped, and the one shown now is read in its place.
  def hooked_async("load_peer_bands", result, %{assigns: %{peer_bands_reading: time_frame}} = socket) do
    current = socket.assigns.time_frame
    socket = assign(socket, :peer_bands_reading, nil)

    case result do
      _result when time_frame != current -> load_peer_bands(socket)
      {:ok, series} -> put_peer_bands(socket, series)
      {:exit, _reason} -> socket
    end
    |> halt()
  end

  def hooked_async(_name, _async_fun_result, socket), do: {:cont, socket}

  @decorate requires_membership()
  def hooked_event("set-time-frame", %{"unit" => unit, "amount" => amount}, socket) do
    socket
    |> assign(:time_frame, offered_time_frame(unit, amount))
    |> assign(:zoom, nil)
    |> update_from_and_until_timestamps()
    |> update_charts()
    |> load_timeline()
    |> load_peer_bands()
    |> load_anomalies()
    |> halt()
  end

  # Sent by the chart hook when a drag across a chart zooms them all, as unix
  # milliseconds, so the header can name the span and offer to undo it.
  @decorate requires_membership()
  def hooked_event("charts-zoomed", %{"from" => from, "until" => until}, socket)
      when is_number(from) and is_number(until) do
    %{charts_from_timestamp: frame_from, charts_until_timestamp: frame_until, zoom: current} = socket.assigns

    # Inside what the charts hold: the time frame, reaching back to an earlier
    # zoom's start, since the charts stay put while zoomed as the frame moves.
    shown_from =
      case current do
        {zoom_from, _zoom_until} -> earliest(zoom_from, frame_from)
        nil -> frame_from
      end

    zoom = {
      latest(unix_ms_datetime(from, shown_from), shown_from),
      earliest(unix_ms_datetime(until, frame_until), frame_until)
    }

    socket
    |> assign(:zoom, zoom)
    |> halt()
  end

  @decorate requires_membership()
  def hooked_event("reset-zoom", _params, socket) do
    socket
    |> assign(:zoom, nil)
    |> update_from_and_until_timestamps()
    |> push_time_frame()
    |> load_anomalies()
    |> halt()
  end

  @decorate requires_membership()
  def hooked_event("set-chart-style", %{"style" => style}, socket) do
    %{user: user, current_scope: scope} = socket.assigns

    case Accounts.update_user_health_chart_style(user, style) do
      {:ok, user} ->
        socket
        |> assign(:user, user)
        |> assign(:current_scope, %{scope | user: user})
        |> push_event("chart-style", %{style: DisplayPreferences.health_chart_style(user.display_preferences)})
        |> halt()

      {:error, _changeset} ->
        socket
        |> put_flash(:error, "Your chart style couldn't be saved. Please reload the page and try again.")
        |> halt()
    end
  end

  @decorate requires_membership()
  def hooked_event("edit-health-label", %{"key" => key}, socket) do
    socket
    |> assign(:editing_label_key, key)
    |> halt()
  end

  @decorate requires_membership()
  def hooked_event("cancel-health-label", _params, socket) do
    socket
    |> assign(:editing_label_key, nil)
    |> halt()
  end

  @decorate requires_permission(:"product:update")
  def hooked_event("save-health-label", %{"key" => key, "label" => label}, socket) do
    %{product: product} = socket.assigns

    case Products.set_custom_health_metrics_label(product, key, label) do
      {:ok, _} ->
        socket
        |> assign(:custom_health_labels, Products.custom_health_metrics_labels(product))
        |> assign(:editing_label_key, nil)
        |> halt()

      {:error, _changeset} ->
        socket
        |> put_flash(:error, "Could not update the metric label.")
        |> halt()
    end
  end

  # Dismiss, on a row of the detections table or the Now card's "Why" list,
  # and Expected change or Not a problem on an anomaly's callout, ask what it
  # was, with the answer the button picked. Who may depends on its kind.
  @decorate authorizes_in_body(:detection_kind)
  def hooked_event("health-detection-dismiss-open", %{"id" => id} = params, socket) do
    %{current_scope: scope, device: device, product: product} = socket.assigns

    with {id, ""} <- Integer.parse(to_string(id)),
         {:ok, detection} <- Timeline.fetch_open(scope, device, detection_kinds(scope, product), id) do
      authorized!(HealthDetections.dismiss_permission(detection), scope)

      feedback =
        if match?({:ok, _}, Anomalies.parse_feedback(params["feedback"])), do: params["feedback"], else: "expected"

      socket
      |> assign(:detection_dismiss, %{detection: detection, feedback: feedback, note: ""})
      |> halt()
    else
      _ended_or_unseen -> halt(socket)
    end
  end

  # Keeps the answer and the note as they're changed, so a re-render while
  # the dialog is open doesn't put back the answer it opened with.
  @decorate requires_membership()
  def hooked_event("health-detection-dismiss-change", params, socket) do
    with %{detection: %{id: id}} = dismissing <- socket.assigns.detection_dismiss,
         true <- params["detection_id"] == Integer.to_string(id) do
      socket
      |> assign(:detection_dismiss, AnomalyDismissal.change(dismissing, params))
      |> halt()
    else
      _closed_or_another -> halt(socket)
    end
  end

  @decorate requires_membership()
  def hooked_event("health-detection-dismiss-cancel", _params, socket) do
    socket
    |> assign(:detection_dismiss, nil)
    |> halt()
  end

  @decorate authorizes_in_body(:detection_kind)
  def hooked_event("health-detection-dismiss", %{"detection_id" => id, "feedback" => feedback} = params, socket) do
    %{current_scope: scope, device: device, product: product} = socket.assigns

    with {id, ""} <- Integer.parse(to_string(id)),
         {:ok, feedback} <- Anomalies.parse_feedback(feedback),
         {:ok, detection} <- Timeline.fetch_open(scope, device, detection_kinds(scope, product), id),
         true <- authorized!(HealthDetections.dismiss_permission(detection), scope),
         {:ok, _dismissed} <- HealthDetections.dismiss_detection(scope, detection, feedback, params["note"]) do
      socket
      |> assign(:detection_dismiss, nil)
      |> after_dismissal()
      |> put_flash(:info, "#{HealthTimeline.name(detection, socket.assigns.custom_health_labels)} dismissed.")
      |> halt()
    else
      {:error, %Ecto.Changeset{}} ->
        socket
        |> put_flash(:error, "A note can be up to #{Detection.note_max_length()} characters.")
        |> halt()

      _not_found ->
        socket
        |> assign(:detection_dismiss, nil)
        |> after_dismissal()
        |> put_flash(:error, "That has already ended.")
        |> halt()
    end
  end

  @decorate requires_membership()
  def hooked_event(_event, _params, socket), do: {:cont, socket}

  def hooked_info(%Broadcast{event: "health_check_report"}, %{assigns: %{device: device}} = socket) do
    latest_metrics = Metrics.get_latest_metric_set(device.id)

    # A status that changed without a report, as when a detection opens, ends
    # or is dismissed, brings no reading to chart.
    if latest_metrics["timestamp"] == socket.assigns.latest_metrics["timestamp"] do
      socket
      |> reload_health()
      |> halt()
    else
      add_report(socket, latest_metrics)
    end
  end

  # Sent by `NervesHub.Devices.Alarms` whenever the device's raised set
  # moves, which moves its alarm detections too.
  def hooked_info(%Broadcast{event: "alarms:updated"}, socket) do
    socket
    |> reload_health()
    |> load_timeline()
    |> halt()
  end

  # Sent by `NervesHub.Anomalies` whenever one of the device's anomalies is
  # raised, confirmed, ended or dismissed.
  def hooked_info(%Broadcast{event: "anomalies:updated"}, socket) do
    socket
    |> load_anomalies()
    |> load_timeline()
    |> halt()
  end

  def hooked_info(:tick, socket) do
    socket
    |> schedule_tick()
    |> update_from_and_until_timestamps()
    |> push_time_frame()
    |> load_timeline()
    |> load_anomalies()
    |> halt()
  end

  def hooked_info(_event, socket), do: {:cont, socket}

  def render(assigns) do
    assigns =
      assigns
      |> assign(:health_enabled?, assigns.product.extensions.health && assigns.device.extensions.health)
      |> assign(:stale?, disconnected?(assigns.device_connection))
      |> assign(:engaged, StatusBadge.engaged_reasons(assigns.device.latest_health))

    ~H"""
    <div
      id="health-tab"
      phx-mounted={JS.remove_class("opacity-0")}
      class="tab-content flex w-full flex-col gap-4 p-4 opacity-0 transition-all duration-500 sm:p-6 phx-click-loading:opacity-50"
    >
      <.anomaly_callout
        :for={anomaly <- @open_anomalies}
        anomaly={anomaly}
        update={@anomaly_updates[anomaly.id]}
        warning={warning_eta(anomaly, @threshold_specs, @latest_metrics)}
        now={@anomalies_read_at}
        time_zone={@time_zone}
        current_scope={@current_scope}
      />

      <section id="health-now" class={card_class()}>
        <div class="flex min-h-12 flex-wrap items-center justify-between gap-x-3.5 gap-y-1 px-4 py-2.5 sm:py-0">
          <div class="flex items-center gap-2.5">
            <h2 class="text-sm/4.5 font-semibold text-content-strong">Now</h2>
            <StatusBadge.render
              :if={@health_enabled? && Enum.any?(@latest_metrics)}
              id="health-status"
              health={@device.latest_health}
              stale?={@stale?}
              labels={@custom_health_labels}
              time_zone={@time_zone}
              strategy="fixed"
            />
            <OutliersView.chip :if={@health_enabled? && outlying(@peers) != []} count={length(outlying(@peers))} />
            <span
              :if={@open_anomalies != []}
              id="health-anomaly-chip"
              class="flex h-5 items-center gap-1.25 rounded-full bg-anomaly-soft pr-2 pl-1.5 text-xs font-medium whitespace-nowrap text-anomaly-content"
            >
              <span class="size-1.5 shrink-0 rounded-full bg-anomaly" aria-hidden="true"></span>
              {anomaly_chip_text(@open_anomalies)}
            </span>
          </div>
          <div :if={@health_enabled? && Enum.any?(@latest_metrics)} class="flex flex-wrap items-center gap-x-3.5 gap-y-1 text-xs text-content-faint">
            <%= if since = status_since(@device.latest_health, @stale?, @time_zone) do %>
              <span id="health-status-since">{since}</span>
              <span class="hidden h-3.5 w-px bg-line-default sm:block" aria-hidden="true"></span>
            <% end %>
            <.peers_note :if={peer_group(@peers)} group={peer_group(@peers)} path={peers_path(@org, @product, peer_group(@peers))} />
            <span :if={peer_group(@peers)} class="hidden h-3.5 w-px bg-line-default sm:block" aria-hidden="true"></span>
            <span :if={@latest_metrics["timestamp"]}>
              {if @stale?, do: "Last reported", else: "Updated"}
              <time id="health-last-updated" phx-hook="UpdatingTimeAgo" datetime={String.replace(DateTime.to_string(DateTime.truncate(@latest_metrics["timestamp"], :second)), " ", "T")}>
                {RelativeTime.from_now(@latest_metrics["timestamp"])}
              </time>
            </span>
            <span :if={@latest_metrics["timestamp"] && @health_profile} class="hidden h-3.5 w-px bg-line-default sm:block" aria-hidden="true"></span>
            <span :if={@health_profile} class="text-content-muted max-sm:hidden">
              Thresholds from
              <.link
                navigate={~p"/org/#{@org}/#{@product}/health?#{[tab: "settings", section: "thresholds", profile: @health_profile.id]}"}
                class="font-medium text-content-strong underline decoration-1 underline-offset-3 hover:decoration-content-muted"
              >
                {profile_name(@health_profile)}
              </.link>
            </span>
          </div>
        </div>

        <p :if={!@health_enabled?} class="px-4 pb-4 text-ui/4.5 text-content-muted">
          Reporting is not enabled {if(!@product.extensions.health, do: "for your product", else: "for your device")}.
          <.link class="underline decoration-line-strong underline-offset-4 hover:text-content-strong" href={health_docs()}>
            Learn more about device health and alert reporting.
          </.link>
        </p>

        <p :if={@health_enabled? && Enum.empty?(@latest_metrics)} class="px-4 pb-4 text-ui/4.5 text-content-muted">
          No health metrics have been received from the device.
          <.link class="underline decoration-line-strong underline-offset-4 hover:text-content-strong" href={health_docs()}>
            Learn more about device health reporting.
          </.link>
        </p>

        <%!-- On a phone a reading with a bar takes a row of its own, and the
              rest go two to a row, all ruled apart: the gap shows the
              grid's background through as the rules. --%>
        <div
          :if={@health_enabled? && Enum.any?(@latest_metrics)}
          class="grid grid-cols-[repeat(auto-fit,minmax(10rem,1fr))] items-start gap-x-8 gap-y-5 px-4 pt-1 pb-4.5 max-sm:grid-cols-2 max-sm:items-stretch max-sm:gap-px max-sm:border-t max-sm:border-line-subtle max-sm:bg-line-subtle max-sm:p-0"
        >
          <.tile
            :for={tile <- phone_spans(tiles(@latest_metrics, @custom_health_labels))}
            tile={tile}
            spec={@threshold_specs[tile.key]}
            engaged={Enum.find(@engaged, fn {_level, key, _reason} -> key in tile.keys end)}
            peer={peer_for(tile, @peers)}
            usual={tile_usual(tile, @open_anomalies, @latest_metrics)}
          />
        </div>

        <div
          :if={@health_enabled? && Enum.any?(@latest_metrics) && outlying(@peers) != []}
          id="health-peers"
          class="flex flex-wrap items-center gap-x-3 gap-y-1 border-t border-line-subtle px-4 pt-3 pb-3.5 text-ui/4.5"
        >
          <span class="lucide-chart-scatter size-4 text-outlier-mark" aria-hidden="true"></span>
          <span class="font-medium text-content-strong">Outlier</span>
          <span class="min-w-0 flex-1 text-content-muted max-sm:basis-full">
            <span :for={{metric, index} <- Enum.with_index(outlying(@peers))}>{if index > 0, do: "; "}<span class="font-medium text-content-body">{OutliersView.label(metric.key, @custom_health_labels)}</span>
            has run {OutliersView.how_far(metric, "its peers")} {OutliersView.how_long(metric)}</span>
          </span>
          <.link navigate={peers_path(@org, @product, peer_group(@peers))} class="text-xs font-medium text-primary hover:underline light:text-indigo-600">
            Others like it →
          </.link>
        </div>

        <.why
          :if={@health_enabled?}
          health={@device.latest_health}
          detections={@open_detections}
          anomalies={@open_anomalies}
          labels={@custom_health_labels}
          time_zone={@time_zone}
          current_scope={@current_scope}
        />

        <div
          :if={@health_enabled? && Enum.any?(@latest_metrics) && @health_profile}
          class="flex min-h-11 items-center justify-between gap-3 border-t border-line-subtle bg-surface-muted px-4 text-xs text-content-muted sm:hidden"
        >
          Thresholds from
          <.link
            navigate={~p"/org/#{@org}/#{@product}/health?#{[tab: "settings", section: "thresholds", profile: @health_profile.id]}"}
            class="font-medium text-content-strong underline decoration-1 underline-offset-3 hover:decoration-content-muted"
          >
            {profile_name(@health_profile)}
          </.link>
        </div>
      </section>

      <section :if={Enum.any?(@latest_metrics)} id="health-history" class={card_class()}>
        <div class="flex min-h-13 flex-wrap items-center justify-between gap-x-3.5 gap-y-2 px-4 py-2.5 sm:py-0">
          <div class="flex items-baseline gap-2.5">
            <h2 class="text-sm/4.5 font-semibold text-content-strong">History</h2>
            <span :if={!@zoom} class="text-xs text-content-faint">{time_range(@charts_from_timestamp, @charts_until_timestamp, @time_zone)}</span>
            <span :if={@zoom} class="text-xs text-content-faint">{time_range(elem(@zoom, 0), elem(@zoom, 1), @time_zone)}</span>
          </div>
          <%!-- On a phone the time frame takes the width, beside the chart
                style, with how to zoom under them. --%>
          <div class="flex items-center gap-3.5 max-sm:basis-full max-sm:flex-wrap max-sm:gap-2">
            <span
              :if={peer_bands?(@peer_bands) || anomaly_bands?(@anomaly_bands)}
              id="health-chart-legend"
              class="hidden items-center gap-3 text-xs text-content-muted lg:flex"
            >
              <span class="flex items-center gap-1.5">
                <span class="h-0.5 w-3.5 rounded-full bg-(--color-chart-1)" aria-hidden="true"></span> This device
              </span>
              <span :if={peer_bands?(@peer_bands)} class="flex items-center gap-1.5">
                <span class="relative h-2 w-3.5 rounded-xs bg-content-faint/20" aria-hidden="true">
                  <span class="absolute inset-x-0 top-0.75 h-px bg-content-faint"></span>
                </span>
                Peers, typical and spread
              </span>
              <span :if={anomaly_bands?(@anomaly_bands)} class="flex items-center gap-1.5">
                <span class="h-2.5 w-3.5 rounded-xs bg-anomaly/22" aria-hidden="true"></span> Usual range
              </span>
            </span>
            <span
              :if={@analytics_enabled && !@zoom && !peer_bands?(@peer_bands) && !anomaly_bands?(@anomaly_bands)}
              class="hidden text-xs text-content-faint md:inline"
            >
              Drag across a chart to zoom
            </span>
            <span :if={@analytics_enabled && !@zoom} class="order-last basis-full text-xs text-content-muted sm:hidden">
              Pinch a chart to zoom · tap for a reading
            </span>
            <.button :if={@zoom} type="button" size="sm" phx-click="reset-zoom" class="max-sm:order-last max-sm:h-10 max-sm:basis-full max-sm:text-sm">
              <span class="lucide-zoom-out text-content-muted" aria-hidden="true"></span> Reset zoom
            </.button>
            <div role="group" aria-label="Chart style" class="flex h-7 overflow-clip rounded border border-line-default max-sm:order-2 max-sm:h-10 max-sm:rounded-md">
              <button
                :for={{style, icon, label} <- [{:line, "lucide-chart-spline", "Line"}, {:scatter, "lucide-chart-scatter", "Scatter"}]}
                type="button"
                phx-click="set-chart-style"
                phx-value-style={style}
                aria-pressed={to_string(style == DisplayPreferences.health_chart_style(@user.display_preferences))}
                aria-label={label}
                title={label}
                class="flex w-7.5 cursor-pointer items-center justify-center border-l border-line-default text-content-muted first:border-l-0 hover:text-content-strong aria-pressed:bg-surface-muted aria-pressed:text-content-strong max-sm:w-10"
              >
                <span class={[icon, "size-3.5 max-sm:size-4"]} aria-hidden="true"></span>
              </button>
            </div>
            <div role="group" aria-label="Time frame" class="flex h-7 overflow-clip rounded border border-line-default max-sm:order-1 max-sm:h-10 max-sm:flex-1 max-sm:rounded-md">
              <button
                :for={{unit, amount} <- @time_frame_opts}
                type="button"
                phx-click="set-time-frame"
                phx-value-unit={unit}
                phx-value-amount={amount}
                aria-pressed={to_string({unit, amount} == @time_frame)}
                class="flex cursor-pointer items-center border-l border-line-default px-2.5 text-xs font-medium text-content-muted first:border-l-0 hover:text-content-strong aria-pressed:bg-surface-muted aria-pressed:text-content-strong max-sm:flex-1 max-sm:justify-center max-sm:text-sm"
              >
                {time_frame_label(unit, amount)}
              </button>
            </div>
          </div>
        </div>

        <HealthTimeline.timeline
          :if={@health_timeline}
          id="health-timeline"
          statuses={@health_timeline.statuses}
          connection={@health_timeline.timeline}
          detections={@health_timeline.detections}
          counting={@health_timeline.counting}
          from={if @zoom, do: elem(@zoom, 0), else: @charts_from_timestamp}
          until={if @zoom, do: elem(@zoom, 1), else: @charts_until_timestamp}
          now={@health_timeline.read_at}
          time_zone={@time_zone}
          labels={@custom_health_labels}
          current_scope={@current_scope}
        />

        <div class="grid grid-cols-1 gap-x-8 px-4 pb-2 lg:grid-cols-2">
          <div :for={key <- metrics_to_chart(@latest_metrics)} id={"health-chart-#{key}"} class="flex min-w-0 flex-col gap-1.5 border-t border-line-subtle pt-3.5 pb-2">
            <div class="group/label flex min-h-5 items-center justify-between gap-3">
              <form :if={@editing_label_key == key} phx-submit="save-health-label" class="flex min-w-0 items-center gap-1.5">
                <input type="hidden" name="key" value={key} />
                <input
                  type="text"
                  name="label"
                  value={chart_title(key, @custom_health_labels)}
                  aria-label="Label"
                  phx-mounted={JS.focus()}
                  autocomplete="off"
                  maxlength="255"
                  class="h-6 min-w-0 rounded border border-line-control border-b-line-strong bg-surface-raised px-2 text-ui font-medium text-content-strong focus:border-line-control focus:ring-0 focus:outline focus:-outline-offset-1 focus:outline-focus-ring"
                />
                <.button type="submit" size="sm" square aria-label="Save label">
                  <span class="lucide-check" aria-hidden="true"></span>
                </.button>
                <.button type="button" size="sm" square phx-click="cancel-health-label" aria-label="Cancel editing label">
                  <span class="lucide-x" aria-hidden="true"></span>
                </.button>
              </form>
              <div :if={@editing_label_key != key} class="flex min-w-0 items-baseline gap-1.5">
                <h3 class="truncate text-ui/5 font-medium text-content-strong">{chart_title(key, @custom_health_labels)}</h3>
                <span :if={chart_qualifier(key)} class="shrink-0 text-xs text-content-faint">{chart_qualifier(key)}</span>
                <code :if={show_key?(key, @custom_health_labels)} class="shrink-0 font-mono text-xs text-content-faint">{key}</code>
                <button
                  :if={authorized?(:"product:update", @current_scope)}
                  type="button"
                  phx-click="edit-health-label"
                  phx-value-key={key}
                  aria-label={"Edit label for #{chart_title(key, @custom_health_labels)}"}
                  class="flex cursor-pointer self-center text-content-faint opacity-0 transition-opacity group-hover/label:opacity-100 hover:text-content-strong focus-visible:opacity-100"
                >
                  <span class="lucide-pencil size-3.5" aria-hidden="true"></span>
                </button>
              </div>
              <div class="flex shrink-0 items-center gap-2 text-xs">
                <span :if={outlying_key?(@peers, key)} class="flex items-center gap-1.25 font-medium text-outlier-content">
                  <span class="size-1.5 shrink-0 rounded-full bg-outlier" aria-hidden="true"></span> Outlier
                </span>
                <span :if={anomaly_open?(@anomaly_bands, key)} class="flex items-center gap-1.25 font-medium text-anomaly-content">
                  <span class="size-1.5 shrink-0 rounded-full bg-anomaly" aria-hidden="true"></span> Anomaly
                </span>
                <.chart_status key={key} value={@latest_metrics[key]} spec={@threshold_specs[key]} />
                <span :if={is_number(@latest_metrics[key])} class="text-ui/5 font-medium text-content-strong">
                  {with_unit(reading(key, @latest_metrics[key]), value_unit(key))}
                </span>
              </div>
            </div>
            <div class="relative h-39 w-full">
              <.async_result :let={chart_data} assign={@chart_data[key]}>
                <:loading>
                  <div class="absolute inset-0 flex items-center justify-center">
                    <span class="text-xs text-content-faint">Loading history…</span>
                  </div>
                </:loading>
                <:failed :let={_failure}>
                  <div class="absolute inset-0 flex items-center justify-center">
                    <span class="text-xs text-content-faint">Sorry, there was an error loading the history for {key}.</span>
                  </div>
                </:failed>
                <canvas
                  id={key <> "-chart"}
                  phx-hook="Chart"
                  phx-update="ignore"
                  data-key={key}
                  data-metrics={Jason.encode!(chart_data)}
                  data-thresholds={Jason.encode!(@threshold_specs[key])}
                  data-max={suggested_max(key)}
                  data-value-unit={value_unit(key)}
                  data-mintime={Jason.encode!(@charts_from_timestamp)}
                  data-maxtime={Jason.encode!(@charts_until_timestamp)}
                  data-time-unit={get_time_unit(@time_frame)}
                  data-offline={Jason.encode!(@offline_periods)}
                  data-peers={Jason.encode!(@peer_bands[key] || [])}
                  data-anomalies={Jason.encode!(@anomaly_bands[key] || [])}
                  data-chart-style={DisplayPreferences.health_chart_style(@user.display_preferences)}
                ></canvas>
                <div :if={!@has_chart_data[key] && Enum.empty?(chart_data)} class="absolute inset-0 flex items-center justify-center bg-surface-raised/80 px-6 text-center">
                  <span :if={@analytics_enabled} class="text-xs text-content-faint">No metrics for {key} found for the selected period.</span>
                  <span :if={!@analytics_enabled} class="text-xs text-content-faint">
                    Metric history needs analytics, which isn't enabled for your platform. The current values above are up to date.
                  </span>
                </div>
              </.async_result>
            </div>
          </div>
        </div>
      </section>

      <DetectionDismissal.dialog
        :if={@detection_dismiss}
        id="health-detection-dismiss"
        title={"Dismiss #{HealthTimeline.name(@detection_dismiss.detection, @custom_health_labels)}?"}
        dismissing={@detection_dismiss}
        options={DetectionDismissal.options(@detection_dismiss.detection)}
        effect={dismiss_effect(@detection_dismiss.detection, @device.latest_health, @custom_health_labels)}
      >
        {dismiss_description(@detection_dismiss.detection, @product, @device.latest_health, @custom_health_labels)}
      </DetectionDismissal.dialog>
    </div>
    """
  end

  attr(:health, :any, required: true)
  attr(:detections, :list, required: true, doc: "the device's open detections")
  attr(:anomalies, :list, required: true, doc: "the device's open anomalies")
  attr(:labels, :map, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, Scope, required: true)

  # "Why it's Warning": each detection that counts toward the status, in the
  # order it began to count, then those open that don't, each with Dismiss.
  # Nothing at all when there's nothing to list.
  defp why(assigns) do
    assigns = assign(assigns, :rows, why_rows(assigns))

    ~H"""
    <div :if={@rows != []} id="health-why" class="flex flex-col gap-1.5 border-t border-line-subtle bg-surface-muted px-4 pt-3 pb-3.5">
      <p class="text-xs/4 font-medium text-content-body">{why_title(@health)}</p>
      <p :for={row <- @rows} id={"health-why-#{row.id}"} class="flex items-start gap-2 text-xs/4 text-content-body">
        <span class={["mt-0.75 size-2.5 shrink-0 rounded-xs", row.tone]} aria-hidden="true"></span>
        <span>
          <span :if={row[:mono]} class="font-mono">{row.mono}</span>{row.text}. <span class="text-content-muted">{row.note}</span>
          <button
            :if={row.dismiss && authorized?(HealthDetections.dismiss_permission(row.dismiss), @current_scope)}
            type="button"
            phx-click="health-detection-dismiss-open"
            phx-value-id={row.dismiss.id}
            class="cursor-pointer font-medium text-primary hover:underline light:text-indigo-600"
          >
            Dismiss
          </button>
        </span>
      </p>
    </div>
    """
  end

  defp why_title(%{status: status}) when status in [:warning, :unhealthy],
    do: "Why it's #{if status == :unhealthy, do: "Unhealthy", else: "Warning"}"

  defp why_title(_health), do: "Open, not counting toward its status"

  # The rows of the Now card's "Why" list: what counts toward the status, from
  # `device_health.causes`, then the open thresholds, flapping connections,
  # failing updates and alarms that don't, then the device's own confirmed
  # anomalies that don't.
  defp why_rows(%{health: health, detections: detections, anomalies: anomalies} = assigns) do
    causes = for cause <- StatusBadge.causes(health), do: {cause, detection_for(cause, detections)}
    counted = MapSet.new(causes, fn {cause, detection} -> if(detection, do: detection.id, else: cause["id"]) end)

    counting_rows(causes, assigns) ++
      open_rows(detections, counted, assigns) ++ anomaly_rows(anomalies, counted, assigns)
  end

  # The open detection a cause names: by its id, or, for a threshold reason
  # from a row written without causes (by a node on an earlier release, or
  # before the device's first report on this one), by its metric.
  defp detection_for(%{"id" => id}, detections) when not is_nil(id), do: Enum.find(detections, &(&1.id == id))

  defp detection_for(%{"kind" => "threshold", "key" => key}, detections),
    do: Enum.find(detections, &(&1.kind == :threshold and &1.key == key))

  defp detection_for(_cause, _detections), do: nil

  defp counting_rows(causes, %{labels: labels, time_zone: time_zone, current_scope: scope}) do
    for {cause, detection} <- causes do
      unhealthy? = cause["level"] == "unhealthy"

      Map.merge(
        %{
          id: "cause-#{if(detection, do: detection.id, else: cause["id"] || cause["key"])}",
          text: cause_text(cause, detection, labels, time_zone),
          note: "Counts as #{if unhealthy?, do: "Unhealthy", else: "Warning"}.",
          tone:
            cond do
              cause["kind"] == "alarm" -> "bg-alarm"
              unhealthy? -> "bg-alert"
              true -> "bg-warning"
            end,
          dismiss: detection || episode_dismissal(cause, scope)
        },
        mono(cause["kind"], cause["key"])
      )
    end
  end

  # `detections` holds only thresholds, flapping connections, failing
  # updates and alarms, so an anomaly or outlier that counts is dismissed by
  # the id its cause names.
  # An outlier's peers are drawn from every device, so a member who sees
  # only some can't dismiss one.
  defp episode_dismissal(%{"kind" => "anomaly", "id" => id}, _scope) when is_integer(id),
    do: %Detection{id: id, kind: :anomaly}

  defp episode_dismissal(%{"kind" => "outlier", "id" => id}, scope) when is_integer(id),
    do: if(!Scope.devices_limited?(scope), do: %Detection{id: id, kind: :outlier})

  defp episode_dismissal(_cause, _scope), do: nil

  defp open_rows(detections, counted, %{labels: labels, time_zone: time_zone}) do
    for %Detection{} = detection <- detections, !MapSet.member?(counted, detection.id) do
      Map.merge(
        %{
          id: "detection-#{detection.id}",
          text: detection_text(detection, labels, time_zone),
          note: if(detection.stage == :suspected, do: "Not confirmed yet.", else: "Doesn't count in this product."),
          tone: if(detection.kind == :alarm, do: "bg-alarm", else: "bg-content-faint"),
          dismiss: detection
        },
        mono(Atom.to_string(detection.kind), detection.key)
      )
    end
  end

  # An alarm leads with its name, in mono as the device sent it.
  defp mono("alarm", name), do: %{mono: name}
  defp mono(_kind, _key), do: %{}

  defp anomaly_rows(anomalies, counted, %{labels: labels, time_zone: time_zone}) do
    for anomaly <- anomalies,
        anomaly.stage == :confirmed and !Anomalies.peers?(anomaly) and !MapSet.member?(counted, anomaly.id) do
      %{
        id: "anomaly-#{anomaly.id}",
        text: "#{Names.metric(anomaly.key, labels)} anomaly#{at(anomaly.confirmed_at, "confirmed", time_zone)}",
        note: "Doesn't count in this product.",
        tone: "bg-anomaly",
        dismiss: %Detection{id: anomaly.id, kind: :anomaly}
      }
    end
  end

  defp cause_text(%{"kind" => "threshold"} = cause, %Detection{} = detection, labels, time_zone),
    do:
      Names.threshold_at(cause["key"], cause["direction"], detection.level, cause["threshold"], labels) <>
        at(cause["since"] || detection.started_at, "since", time_zone)

  defp cause_text(%{"kind" => "update_failure"} = cause, %Detection{} = detection, _labels, time_zone),
    do: Names.update_failure(detection, in_a_row: true) <> at(cause["since"], "confirmed", time_zone)

  defp cause_text(%{"kind" => "alarm"}, detection, _labels, time_zone),
    do: " raised" <> alarm_description(detection) <> at(detection && detection.confirmed_at, "confirmed", time_zone)

  defp cause_text(%{"kind" => kind} = cause, _detection, labels, time_zone)
       when kind in ["flapping", "anomaly", "update_failure"],
       do: Names.cause(cause, labels) <> at(cause["since"], "confirmed", time_zone)

  defp cause_text(cause, _detection, labels, time_zone),
    do: Names.cause(cause, labels) <> at(cause["since"], "since", time_zone)

  defp detection_text(%Detection{kind: :flapping, stage: :confirmed} = detection, _labels, time_zone),
    do: "Flapping connections" <> at(detection.confirmed_at, "confirmed", time_zone)

  defp detection_text(%Detection{kind: :flapping} = detection, _labels, time_zone),
    do: "Flapping connections" <> at(detection.started_at, "since", time_zone)

  defp detection_text(%Detection{kind: :update_failure} = detection, _labels, time_zone),
    do: Names.update_failure(detection, in_a_row: true) <> at(detection.started_at, "since", time_zone)

  defp detection_text(%Detection{kind: :alarm} = detection, _labels, time_zone),
    do: " raised" <> alarm_description(detection) <> at(detection.started_at, "since", time_zone)

  defp detection_text(%Detection{} = detection, labels, time_zone),
    do: HealthTimeline.name(detection, labels) <> at(detection.started_at, "since", time_zone)

  # ", battery at 3.41 V": what the device said when it last raised it.
  defp alarm_description(%Detection{} = detection) do
    case Detection.description(detection) do
      nil -> ""
      description -> ", " <> description
    end
  end

  defp alarm_description(nil), do: ""

  # ", since Dec 9, 2:00 PM" (or "confirmed"), or nothing without a time.
  defp at(time, word, time_zone), do: StatusBadge.since(time, time_zone, ", ", word)

  # "since Dec 10, 11:00 AM" beside the badge: when the status began, for a
  # device still reporting.
  defp status_since(%{status: status, status_since: %DateTime{} = since}, false, time_zone)
       when status in [:healthy, :warning, :unhealthy], do: StatusBadge.since(since, time_zone, "")

  defp status_since(_health, _stale?, _time_zone), do: nil

  # What dismissing it does to the device's status, when it counts toward
  # it: the status now, the status after, and what still counts.
  defp dismiss_effect(%Detection{} = detection, health, labels) do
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

  # What dismissing it does, over the dialog's answers.
  defp dismiss_description(%Detection{kind: :anomaly, key: key}, _product, _health, labels),
    do: "It ends here, and the usual range of #{Names.in_sentence(key, labels)} is relearned from where it is now."

  defp dismiss_description(%Detection{} = detection, product, health, labels) do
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
      "The alarm stays raised on the device: dismissing doesn't clear it, and raising it again after that is a new detection"
  end

  defp until_text(%Detection{kind: :outlier, key: key}, _product, labels),
    do:
      "until the device is back with its peers on #{Names.in_sentence(key, labels)}, or runs other firmware. If it stands out again, that's a new detection"

  defp after_dismissal(socket) do
    socket
    |> reload_health()
    |> load_anomalies()
    |> load_timeline()
  end

  # The kinds of detection the History card lists for this person: those
  # the platform raises itself, then anomalies where they're visible, and
  # outliers too where they're on, for a member who sees every device.
  defp detection_kinds(scope, product) do
    anomalies? = Anomalies.visible?(scope, product)
    outliers? = anomalies? and Outliers.enabled?(product) and not Scope.devices_limited?(scope)

    [:threshold, :flapping, :update_failure, :alarm] ++
      if(anomalies?, do: [:anomaly], else: []) ++ if(outliers?, do: [:outlier], else: [])
  end

  defp card_class(),
    do: "flex flex-col overflow-clip rounded-card border border-line-default bg-surface-raised shadow-card"

  # An open anomaly above the Now card: how long the metric has been past its
  # usual range, the way it's watched, what it reads, when it began and
  # whether an update came before it, and for a member who may, the buttons
  # that dismiss it.
  attr(:anomaly, Anomalies.Anomaly, required: true)
  attr(:update, :string, default: nil, doc: "the version the device was updated to before it began")
  attr(:warning, :map, default: nil, doc: "when it reaches its Warning threshold, from `warning_eta/3`")
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, Scope, required: true)

  defp anomaly_callout(assigns) do
    ~H"""
    <section
      id={"anomaly-#{@anomaly.id}"}
      aria-label={"#{Anomalies.metric_name(@anomaly.key)} anomaly"}
      class="flex items-start gap-3.5 rounded-card border border-anomaly-line bg-anomaly-wash p-4 max-sm:flex-wrap max-sm:gap-3"
    >
      <span class="flex size-8 shrink-0 items-center justify-center rounded-sm bg-anomaly-soft" aria-hidden="true">
        <span class={[if(@anomaly.direction == :down, do: "lucide-trending-down", else: "lucide-trending-up"), "size-4 text-anomaly-mark"]}></span>
      </span>
      <div class="flex min-w-0 grow basis-0 flex-col gap-1.25 max-sm:basis-[calc(100%-2.75rem)]">
        <div class="flex flex-wrap items-center gap-x-2.5 gap-y-1">
          <h2 class="text-card-title/5 text-content-strong">
            {Anomalies.metric_name(@anomaly.key)} has been {if @anomaly.direction == :down, do: "falling", else: "climbing"} for {Anomalies.format_duration(DateTime.diff(@now, @anomaly.started_at))}
          </h2>
          <span
            :if={@anomaly.stage == :confirmed}
            class="flex h-5 shrink-0 items-center rounded-full bg-anomaly-strong px-1.75 text-xs font-medium text-white"
          >
            Confirmed
          </span>
          <span
            :if={@anomaly.stage == :suspected}
            class="flex h-5 shrink-0 items-center rounded-full border border-anomaly-line bg-surface-raised px-1.75 text-xs font-medium text-anomaly-content"
          >
            Suspected
          </span>
        </div>
        <p class="max-w-190 text-ui/5 text-content-body">
          {Anomalies.format_value(@anomaly.key, @anomaly.latest)} now, {if @anomaly.direction == :down, do: "down", else: "up"} from a usual {Anomalies.format_range(
            @anomaly.key,
            @anomaly.usual_low,
            @anomaly.usual_high
          )}.
          It began {DateTimes.to_local_string(@anomaly.started_at, @time_zone, :short_date, false)} at {DateTimes.to_local_string(@anomaly.started_at, @time_zone, :time, false)}
          {if @update, do: "after an update to #{@update}", else: "with no update before it"}.<span :if={@warning}>
            At this rate it reaches {@warning.label} around {DateTimes.to_local_string(@warning.at, @time_zone, :short_date, false)}.
          </span>
        </p>
        <p class="pt-0.5 text-xs text-content-muted">
          Suspected {DateTimes.to_local_string(@anomaly.detected_at, @time_zone, :short_datetime, false)}
          <span :if={@anomaly.confirmed_at}>
            · confirmed {DateTimes.to_local_string(@anomaly.confirmed_at, @time_zone, :short_datetime, false)}, after holding {Anomalies.format_duration(
              DateTime.diff(@anomaly.confirmed_at, @anomaly.started_at)
            )}
          </span>
        </p>
      </div>
      <div :if={authorized?(:"anomaly:dismiss", @current_scope)} class="relative flex shrink-0 items-center gap-2 max-sm:basis-full max-sm:pl-11.5">
        <.button size="sm" phx-click="health-detection-dismiss-open" phx-value-id={@anomaly.id} phx-value-feedback="expected">
          Expected change
        </.button>
        <.button size="sm" phx-click="health-detection-dismiss-open" phx-value-id={@anomaly.id} phx-value-feedback="not_a_problem">
          Not a problem
        </.button>
      </div>
    </section>
    """
  end

  # One reading in the Now card: a label, the value with its unit, a bar with
  # the thresholds marked on it for a percentage, and under that the
  # thresholds, or why the metric engaged in the level's colour.
  attr(:tile, :map, required: true)
  attr(:spec, :map, default: nil)
  attr(:engaged, :any, default: nil)
  attr(:peer, :map, default: nil, doc: "what the device's peers read, from `peer_for/2`")
  attr(:usual, :string, default: nil, doc: "its usual range while it has an open anomaly, from `tile_usual/3`")

  defp tile(%{tile: %{kind: :load}} = assigns) do
    ~H"""
    <div id={"health-tile-#{@tile.id}"} class={["flex min-w-0 flex-col gap-1.5", phone_tile_class(@tile)]}>
      <span class="text-xs font-medium text-content-muted max-sm:text-sm max-sm:font-normal max-sm:text-content-body">{@tile.label}</span>
      <div class="flex h-7.5 items-baseline gap-3 max-sm:h-6 max-sm:gap-2">
        <span class="w-15 shrink-0 font-mono text-figure font-normal text-content-strong max-sm:w-auto max-sm:text-figure-sm">
          {load_value(@tile.values["load_1min"])}
        </span>
        <span class="w-10 shrink-0 font-mono text-base text-content-body max-sm:w-auto max-sm:text-sm">{load_value(@tile.values["load_5min"])}</span>
        <span class="w-10 shrink-0 font-mono text-base text-content-body max-sm:w-auto max-sm:text-sm">{load_value(@tile.values["load_15min"])}</span>
      </div>
      <div class="flex h-4 items-center gap-3 text-xs text-content-faint max-sm:hidden">
        <span class="w-15 shrink-0">1 min</span><span class="w-10 shrink-0">5 min</span><span class="w-10 shrink-0">15 min</span>
      </div>
      <span class="text-xs text-content-faint sm:hidden">1 · 5 · 15 min</span>
      <.tile_footnote spec={@spec} engaged={@engaged} prefix="15 min: " />
      <.peer_line :if={@peer || @usual} peer={@peer} usual={@usual} />
    </div>
    """
  end

  defp tile(assigns) do
    # The bar shows the reading, so it takes the colour of the threshold the
    # reading is past, as the chart's current value does.
    assigns = assign(assigns, :level, breach_level(assigns.tile.percent, assigns.spec))

    ~H"""
    <%!-- On a phone a reading with a bar puts its value at the end of its
          label's line. --%>
    <div
      id={"health-tile-#{@tile.id}"}
      class={[
        "flex min-w-0 flex-col gap-1.5",
        @tile.percent && "max-sm:grid max-sm:grid-cols-[minmax(0,1fr)_auto] max-sm:items-baseline max-sm:gap-x-3 max-sm:gap-y-1",
        phone_tile_class(@tile)
      ]}
    >
      <span class="truncate text-xs font-medium text-content-muted max-sm:text-sm max-sm:font-normal max-sm:text-content-body">
        {@tile.label}<span :if={@tile.detail} class="font-normal max-sm:text-xs max-sm:text-content-faint"> · {@tile.detail}</span>
      </span>
      <div class="flex h-7.5 items-baseline gap-0.5 max-sm:h-6">
        <span class="font-mono text-figure font-normal text-content-strong max-sm:text-figure-sm">{@tile.value}</span>
        <span :if={@tile.unit} class="text-sm text-content-muted">{@tile.unit}</span>
      </div>
      <div :if={@tile.percent} class="relative flex h-4 items-center max-sm:col-span-2" aria-hidden="true">
        <div class={["flex h-1 grow rounded-full", level_track(@level)]}>
          <div class={["h-1 rounded-full", level_fill(@level)]} style={"width: #{clamp_percent(@tile.percent)}%"}></div>
        </div>
        <span
          :for={{level, threshold} <- bar_ticks(@spec)}
          class={["absolute top-0.75 h-2.5 w-0.5 rounded-full", if(level == :alert, do: "bg-alert", else: "bg-warning")]}
          style={"left: #{threshold}%"}
        ></span>
      </div>
      <div :if={!@tile.percent} class="h-4 max-sm:hidden"></div>
      <.tile_footnote spec={@spec} engaged={@engaged} unit={@tile.unit} prefix="" class={@tile.percent && "max-sm:col-span-2"} />
      <.peer_line :if={@peer || @usual} peer={@peer} usual={@usual} class={@tile.percent && "max-sm:col-span-2"} />
    </div>
    """
  end

  attr(:peer, :map, default: nil)
  attr(:usual, :string, default: nil)
  attr(:class, :any, default: nil)

  # Under a reading: its usual range while it has an open anomaly, then what
  # its peers read, and how far off it is when it's unlike them.
  defp peer_line(%{usual: nil} = assigns) do
    ~H"""
    <span class={["text-xs", if(@peer.outlier, do: "text-outlier-content", else: "text-content-faint"), @class]}>
      Peers{peer_window(@peer.key)} {OutliersView.value(@peer.key, @peer.typical)}<span :if={@peer.outlier}> · {OutliersView.how_far(@peer.outlier)}</span>
    </span>
    """
  end

  defp peer_line(assigns) do
    ~H"""
    <span class={["text-xs font-medium text-content-muted", @class]}>
      <span class="text-anomaly-content">{@usual}</span><span :if={@peer} class={@peer.outlier && "text-outlier-content"}> · Peers{peer_window(@peer.key)} {OutliersView.value(@peer.key, @peer.typical)}<span :if={
        @peer.outlier
      }> · {OutliersView.how_far(@peer.outlier)}</span></span>
    </span>
    """
  end

  attr(:group, :map, required: true)
  attr(:path, :string, required: true)

  # Who the device is compared with, beside when it last reported.
  defp peers_note(%{group: %{compared?: true}} = assigns) do
    ~H"""
    <span id="health-peers-group" class="text-content-muted max-sm:hidden">
      Compared with
      <.link navigate={@path} class="font-medium text-content-strong underline decoration-1 underline-offset-3 hover:decoration-content-muted">
        {others(@group.devices - 1)} on {OutliersView.group_label(@group)}
      </.link>
    </span>
    """
  end

  defp peers_note(assigns) do
    ~H"""
    <span id="health-peers-group" class="text-content-faint max-sm:hidden">
      {if @group.devices > 1, do: "Only #{others(@group.devices - 1)}", else: "No others"} on {OutliersView.group_label(@group)} to compare with
    </span>
    """
  end

  defp others(1), do: "1 other"
  defp others(count), do: "#{number_to_delimited(count, precision: 0)} others"

  attr(:spec, :map)
  attr(:engaged, :any)
  attr(:unit, :string, default: nil)
  attr(:prefix, :string, default: "")
  attr(:class, :any, default: nil)

  defp tile_footnote(assigns) do
    ~H"""
    <%= cond do %>
      <% @engaged -> %>
        <span class={["text-xs", level_text(@engaged), @class]}>{breach_text(elem(@engaged, 2), @unit)}</span>
      <% @spec -> %>
        <span class={["text-xs text-content-faint", @class]}>{@prefix}{thresholds_text(@spec, @unit)}</span>
      <% true -> %>
        <span class={["text-xs text-content-faint", @class]}>No thresholds set</span>
    <% end %>
    """
  end

  # Beside a chart's current value: whether that reading is past a threshold
  # (judged on the reading alone, as the chart's band is), that the
  # thresholds sit above the chart's scale, or that a well-known metric has
  # none.
  attr(:key, :string, required: true)
  attr(:value, :any, required: true)
  attr(:spec, :map, default: nil)

  defp chart_status(assigns) do
    assigns = assign(assigns, :level, breach_level(assigns.value, assigns.spec))

    ~H"""
    <%= cond do %>
      <% @level -> %>
        <span class={["flex items-center gap-1.25 font-medium", if(@level == :alert, do: "text-alert-content", else: "text-warning-content")]}>
          <span class={["size-1.5 shrink-0 rounded-full", if(@level == :alert, do: "bg-alert", else: "bg-warning")]} aria-hidden="true"></span>
          {breach_label(@level, @spec)}
        </span>
      <% above_scale?(@key, @value, @spec) -> %>
        <span class="hidden text-content-faint sm:inline">
          Thresholds {Utils.format_number(@spec.warning)} and {Utils.format_number(@spec.alert)} are above this scale
        </span>
      <% !@spec && well_known?(@key) -> %>
        <span class="text-content-faint">No thresholds set</span>
      <% true -> %>
    <% end %>
    """
  end

  # How the device compares with the others on its firmware and memory size
  # over the last day (`Outliers.compare/3`), once each time the tab opens.
  # Not with outliers off for the product or the platform, or without
  # analytics (`Outliers.enabled?/1` covers all three). A member who only
  # sees some of the product's devices isn't shown it either: it is drawn
  # from all of them. Every peers part of the tab, and the bands, follow
  # `:peers`, so nil leaves none of them.
  defp load_peers(%{assigns: %{current_scope: scope, product: product, device: device}} = socket) do
    if Outliers.enabled?(product) and not Scope.devices_limited?(scope) do
      socket
      |> assign(:peers, AsyncResult.loading())
      |> assign(:peer_bands, %{})
      |> start_async("load_peers", fn -> Outliers.compare(product, device.id) end)
    else
      socket
      |> assign(:peers, nil)
      |> assign(:peer_bands, %{})
    end
  end

  # The peers' band behind each chart, over the time frame. The comparison
  # already holds the last day, hour by hour, so only a longer time frame
  # reads them again.
  #
  # One read at a time: a newer one doesn't stop ClickHouse running the one
  # before, and a week of the group's readings takes a while. A time frame
  # picked while one runs waits for it.
  defp load_peer_bands(
         %{assigns: %{peers: %AsyncResult{ok?: true, result: %{group: %{compared?: true}} = comparison}}} = socket
       ) do
    %{charts_from_timestamp: from, charts_until_timestamp: until} = socket.assigns

    cond do
      DateTime.diff(until, from, :hour) <= 24 ->
        put_peer_bands(socket, comparison.series)

      socket.assigns.peer_bands_reading ->
        socket

      true ->
        %{product: product, device: device} = socket.assigns
        group = {comparison.group.firmware_uuid, comparison.group.ram_mb}

        socket
        |> assign(:peer_bands_reading, socket.assigns.time_frame)
        |> start_async("load_peer_bands", fn -> Outliers.band(product, device.id, group, from, until) end)
    end
  end

  defp load_peer_bands(socket), do: socket

  # Each chart's band as the chart hook draws it: unix milliseconds at the
  # start of each hour, from the time frame's first hour on.
  defp put_peer_bands(socket, series) do
    from = socket.assigns.charts_from_timestamp |> DateTime.to_unix() |> div(3600) |> Kernel.*(3600)

    bands =
      Map.new(series, fn {key, hours} ->
        {key,
         for(
           hour <- hours,
           hour.at >= from,
           do: %{x: hour.at * 1000, typical: hour.typical, low: hour.low, high: hour.high}
         )}
      end)

    socket
    |> assign(:peer_bands, bands)
    |> push_event("peer-bands", %{bands: bands})
  end

  # The device's anomalies over the span the charts show, reaching back to a
  # zoom's start as the timeline does, in one query: the charts draw the
  # usual range of each, the callouts and the chip the open ones. The
  # detections table reads its own. Only while the product's mode lets the
  # viewer see them (`Anomalies.visible?/2`).
  defp load_anomalies(socket) do
    %{current_scope: scope, product: product, device: device} = socket.assigns

    if Anomalies.visible?(scope, product) do
      %{charts_from_timestamp: from, charts_until_timestamp: until} = socket.assigns

      from =
        case socket.assigns.zoom do
          {zoom_from, _zoom_until} -> earliest(zoom_from, from)
          nil -> from
        end

      anomalies = Anomalies.for_device(scope, device, from, until)
      open = anomalies |> Enum.filter(&is_nil(&1.ended_at)) |> Enum.sort_by(& &1.started_at, {:desc, DateTime})
      bands = anomaly_bands(anomalies, socket.assigns.latest_metrics, until)

      # Whether an update came before each one doesn't change while it's
      # open, so it's read once.
      updates =
        Map.new(open, fn anomaly ->
          {anomaly.id,
           Map.get_lazy(socket.assigns.anomaly_updates, anomaly.id, fn -> Anomalies.update_before(anomaly) end)}
        end)

      socket
      |> assign(:open_anomalies, open)
      |> assign(:anomaly_bands, bands)
      |> assign(:anomaly_updates, updates)
      |> assign(:anomalies_read_at, until)
      |> push_event("anomaly-bands", %{bands: bands})
    else
      socket
      |> assign(:open_anomalies, [])
      |> assign(:anomaly_bands, %{})
      |> assign(:anomaly_updates, %{})
      |> assign(:anomalies_read_at, nil)
    end
  end

  # Each chart's usual ranges as the chart hook draws them, in unix
  # milliseconds and the chart's own unit: the range from the week before the
  # anomaly began, which it was learned from, to when it ended (or now), and
  # when the metric left it. Memory is judged in megabytes, so its range is
  # turned into a share of the total for the percentage chart.
  defp anomaly_bands(anomalies, latest_metrics, now) do
    for key <- metrics_to_chart(latest_metrics), into: %{} do
      bands =
        for anomaly <- anomalies,
            scale = chart_scale(anomaly.key, key, latest_metrics) do
          %{
            learned: DateTime.to_unix(DateTime.add(anomaly.started_at, -7, :day), :millisecond),
            from: DateTime.to_unix(anomaly.started_at, :millisecond),
            until: DateTime.to_unix(anomaly.ended_at || now, :millisecond),
            low: anomaly.usual_low * scale,
            high: anomaly.usual_high * scale,
            open: is_nil(anomaly.ended_at)
          }
        end

      {key, bands}
    end
  end

  # What an anomaly's readings are multiplied by to read in a chart's or
  # tile's unit, or nil when they're different metrics.
  defp chart_scale(key, key, _metrics), do: 1

  defp chart_scale("mem_used_mb", "mem_used_percent", %{"mem_size_mb" => size}) when is_number(size) and size > 0,
    do: 100 / size

  defp chart_scale(_anomaly_key, _key, _metrics), do: nil

  defp anomaly_bands?(bands), do: Enum.any?(bands, fn {_key, ranges} -> ranges != [] end)

  defp anomaly_open?(bands, key), do: Enum.any?(Map.get(bands, key, []), & &1.open)

  # "Anomaly · Memory", or "Anomalies · Memory, CPU".
  defp anomaly_chip_text([anomaly]), do: "Anomaly · #{Anomalies.metric_name(anomaly.key)}"

  defp anomaly_chip_text(anomalies) do
    names = anomalies |> Enum.map(&Anomalies.metric_name(&1.key)) |> Enum.uniq() |> Enum.join(", ")
    "Anomalies · #{names}"
  end

  # "Usual 64–68%" under a reading with an open anomaly, in the tile's unit.
  # The load tile shows the 1 minute average largest, so another window says
  # which.
  defp tile_usual(tile, open_anomalies, metrics) do
    Enum.find_value(open_anomalies, &usual_text(tile, &1, metrics))
  end

  defp usual_text(%{kind: :load, keys: keys}, anomaly, _metrics) do
    if anomaly.key in keys do
      "Usual#{peer_window(anomaly.key)} #{Anomalies.format_range(anomaly.key, anomaly.usual_low, anomaly.usual_high)}"
    end
  end

  defp usual_text(tile, anomaly, metrics) do
    case chart_scale(anomaly.key, tile.key, metrics) do
      nil -> nil
      scale -> "Usual #{Anomalies.format_range(tile.key, anomaly.usual_low * scale, anomaly.usual_high * scale)}"
    end
  end

  @warning_horizon_days 14

  # When a rising metric reaches its Warning threshold at the rate it has
  # risen since the anomaly began: the threshold as the tile names it and the
  # time. Nil without a Warning threshold to rise to, when it isn't rising,
  # when it has run less than an hour (too short to say a rate), when it's
  # already past it, or when it's more than 14 days off.
  defp warning_eta(anomaly, specs, metrics) do
    with %{"start_mean" => start} when is_number(start) <- anomaly.metadata,
         {key, scale} <- warning_key(anomaly.key, specs, metrics),
         %{operator: :gte, warning: warning} when is_number(warning) <- specs[key],
         seconds when seconds >= 3600 <- DateTime.diff(anomaly.latest_at, anomaly.started_at),
         rate when rate > 0 <- (anomaly.latest - start) * scale / seconds,
         left when left > 0 <- warning - anomaly.latest * scale,
         eta when eta <= @warning_horizon_days * 86_400 <- round(left / rate) do
      %{
        label: "Warning #{with_unit(Utils.format_number(warning), value_unit(key))}",
        at: DateTime.add(anomaly.latest_at, eta)
      }
    else
      _no_eta -> nil
    end
  end

  # The metric whose Warning threshold an anomaly's metric would reach: its
  # own, or for memory judged in megabytes, the share used.
  defp warning_key(anomaly_key, specs, metrics) do
    Enum.find_value([anomaly_key, "mem_used_percent"], fn key ->
      scale = chart_scale(anomaly_key, key, metrics)
      if scale && specs[key], do: {key, scale}
    end)
  end

  # The group the device was compared in, once it has been.
  defp peer_group(%AsyncResult{ok?: true, result: %{group: group}}), do: group
  defp peer_group(_peers), do: nil

  # The metrics the device is unlike its peers on, one for each family, as
  # the devices list counts them.
  defp outlying(%AsyncResult{ok?: true, result: %{outlying: outlying}}), do: OutliersView.per_family(outlying)
  defp outlying(_peers), do: []

  # Every metric it's out on, not one per family: a device reporting the 15
  # minute load average only has that chart drawn, though the 1 minute one
  # names the family.
  defp outlying_key?(%AsyncResult{ok?: true, result: %{outlying: outlying}}, key),
    do: Enum.any?(outlying, &(&1.key == key))

  defp outlying_key?(_peers, _key), do: false

  defp peer_bands?(bands), do: Enum.any?(bands, fn {_key, hours} -> hours != [] end)

  # What a tile's peers read: the metric it's unlike them on, if any, else
  # the one it shows largest. Nothing for a group too small to compare.
  defp peer_for(tile, %AsyncResult{ok?: true, result: %{group: %{compared?: true}} = comparison}) do
    outlier = Enum.find(OutliersView.per_family(comparison.outlying), &(&1.key in tile.keys))
    key = if tile[:kind] == :load, do: "load_1min", else: tile.key

    cond do
      outlier -> %{key: outlier.key, typical: outlier.typical, outlier: outlier}
      typical = get_in(comparison.metrics, [key, :typical]) -> %{key: key, typical: typical, outlier: nil}
      true -> nil
    end
  end

  defp peer_for(_tile, _peers), do: nil

  # The load tile shows the 1 minute average largest; its peers' other
  # windows say which.
  defp peer_window("load_5min"), do: ", 5 min"
  defp peer_window("load_15min"), do: ", 15 min"
  defp peer_window(_key), do: ""

  # The Outliers tab of the product's Health signals page, open on this group.
  defp peers_path(org, product, group) do
    ~p"/org/#{org}/#{product}/health?#{[tab: "outliers", firmware: group.firmware_uuid, ram: group.ram_mb]}"
  end

  defp update_from_and_until_timestamps(socket) do
    {unit, unit_amount} = Map.get(socket.assigns, :time_frame, @default_time_frame)

    from = DateTime.add(DateTime.utc_now(), -unit_amount, String.to_existing_atom(unit))
    until = DateTime.utc_now()

    socket
    |> assign(:time_frame, {unit, unit_amount})
    |> assign(:charts_from_timestamp, from)
    |> assign(:charts_until_timestamp, until)
  end

  defp update_charts(socket) do
    %{device: device, time_frame: time_frame, latest_metrics: latest_metrics} = socket.assigns

    latest_metrics
    |> metrics_to_chart()
    |> Enum.reduce(socket, fn key, socket ->
      start_async(socket, "update_chart:#{key}", fn ->
        formatted_metrics(device, key, time_frame)
      end)
    end)
  end

  # What the History card draws over the time frame, read at the frame's end:
  # when the device was connected, its status, and its detections, with the
  # times it had no connection as `[[from, until]]` in unix milliseconds, for
  # the charts to shade.
  defp load_timeline(socket) do
    %{device: device, product: product, current_scope: scope, analytics_enabled: analytics?} = socket.assigns
    %{charts_from_timestamp: from, charts_until_timestamp: until} = socket.assigns

    # The time frame moves on each tick while a zoom stays put, so the
    # timeline reaches back to the zoom's start for the card to draw it whole.
    from =
      case socket.assigns.zoom do
        {zoom_from, _zoom_until} -> earliest(zoom_from, from)
        nil -> from
      end

    kinds = detection_kinds(scope, product)

    start_async(socket, "load_timeline", fn ->
      # The status band and the Connection row are read from ClickHouse, so
      # without analytics only the detections, from PostgreSQL, are shown.
      # Each is also left out when ClickHouse can't be read; the detections
      # still draw.
      {timeline, statuses} =
        if analytics? do
          statuses =
            case Timeline.statuses(device, device.latest_health, from, until) do
              {:ok, statuses} -> statuses
              {:error, _reason} -> nil
            end

          {load_connection(device, from, until), statuses}
        else
          {nil, nil}
        end

      {%{
         timeline: timeline,
         statuses: statuses,
         detections: Timeline.detections(scope, device, kinds, {from, until}),
         counting: Status.counting(product),
         read_at: until
       }, if(timeline, do: ConnectionTimeline.offline_periods(timeline, from, until), else: [])}
    end)
  end

  defp load_connection(device, from, until) do
    ConnectionTimeline.load(device, from, until)
  rescue
    _error in [Ch.Error, DBConnection.ConnectionError] -> nil
  end

  defp async_assign_charts(socket) do
    device = socket.assigns.device
    time_frame = socket.assigns.time_frame

    socket.assigns.latest_metrics
    |> metrics_to_chart()
    |> Enum.reduce(socket, fn key, socket ->
      socket
      |> put_chart_data(key, AsyncResult.loading())
      |> put_has_chart_data(key, false)
      |> start_async("load_chart:#{key}", fn -> formatted_metrics(device, key, time_frame) end)
    end)
  end

  # A new report: its readings, and the device's status, which it may have
  # changed.
  defp add_report(socket, latest_metrics) do
    charted = metrics_to_chart(socket.assigns.latest_metrics)

    socket =
      socket
      |> update_from_and_until_timestamps()
      |> assign(:latest_metrics, latest_metrics)
      |> assign_metadata()
      |> reload_health()

    bounds = time_frame_bounds(socket)

    # A report's keys can differ from those charted: a device has none before
    # its first report, a metric can come and go, and a report without the 15
    # minute load average brings back the 1 and 5 minute charts. A key not
    # charted gets its chart from this report. Its history would miss this
    # reading (the write is buffered), and leftover `:chart_data` lacks the
    # readings pushed since it was drawn. Its history shows once the time
    # frame changes.
    latest_metrics
    |> metrics_to_chart()
    |> Enum.reduce(socket, fn key, socket ->
      data = %{
        x: DateTime.to_unix(latest_metrics["timestamp"], :millisecond),
        y: latest_metrics[key]
      }

      socket =
        if key in charted do
          push_event(socket, "add-data-point", Map.merge(%{key: key, data: data}, bounds))
        else
          put_chart_data(socket, key, AsyncResult.ok([data]))
        end

      put_has_chart_data(socket, key, true)
    end)
    |> halt()
  end

  # The device's health status and the detections behind it, after a report
  # or a change to a detection.
  defp reload_health(%{assigns: %{device: device, current_scope: scope}} = socket) do
    socket
    |> assign(:device, %{device | latest_health: Health.latest(device.id)})
    |> assign(:open_detections, HealthDetections.open_on_device(scope, device))
  end

  defp assign_metadata(%{assigns: %{device: device}} = socket) do
    metadata =
      if device.latest_connection, do: device.latest_connection.metadata || %{}, else: %{}

    assign(socket, :metadata, Map.drop(metadata, standard_keys(device)))
  end

  # Moves the charts along to the time frame's current bounds.
  defp push_time_frame(socket), do: push_event(socket, "update-time-frame", time_frame_bounds(socket))

  # The bounds the charts are sent with each update, as unix milliseconds.
  # None while they're zoomed, so they stay where the user put them until they
  # reset the zoom.
  defp time_frame_bounds(%{assigns: %{zoom: {_from, _until}}}), do: %{}

  defp time_frame_bounds(socket) do
    %{charts_from_timestamp: from, charts_until_timestamp: until, time_frame: time_frame} = socket.assigns

    %{
      from: DateTime.to_unix(from, :millisecond),
      until: DateTime.to_unix(until, :millisecond),
      unit: get_time_unit(time_frame)
    }
  end

  defp standard_keys(%{firmware_metadata: nil}), do: []

  defp standard_keys(%{firmware_metadata: firmware_metadata}),
    do: firmware_metadata |> Map.keys() |> Enum.map(&to_string/1)

  defp formatted_metrics(device, key, time_frame) do
    device
    |> Metrics.get_device_metrics_by_key(key, time_frame)
    |> Enum.map(fn metric ->
      %{x: DateTime.to_unix(metric.timestamp, :millisecond), y: metric.value}
    end)
  end

  defp metrics_to_chart(latest_metrics) do
    keys = Map.keys(latest_metrics)

    keys
    |> Enum.reject(fn key ->
      key == "timestamp" or String.downcase(key) in @no_chart_metrics or
        Map.get(@superseded_charts, key) in keys
    end)
    |> Enum.sort_by(fn key -> {Enum.find_index(@chart_order, &(&1 == key)) || length(@chart_order), key} end)
  end

  defp suggested_max(key) do
    cond do
      key == "cpu_temp" -> 100
      String.starts_with?(key, "load_") -> 1
      String.ends_with?(key, "_percent") or String.ends_with?(key, "_percentage") -> 100
      true -> nil
    end
  end

  # `tab_params/3` runs from a `:handle_params` hook, so it fires again every
  # time the user navigates back onto this tab. A tick left over from an earlier
  # visit that lands while the tab is open re-arms itself alongside the new one,
  # and from then on both chains run for the life of the LiveView. Hold the ref
  # so a stale tick can be cancelled -- which is also why `:tick_timer` is not
  # in `cleanup/0`; dropping it would lose the only handle we have on it.
  defp schedule_tick(socket) do
    _ = if ref = socket.assigns[:tick_timer], do: Process.cancel_timer(ref)

    if connected?(socket) do
      assign(socket, :tick_timer, Process.send_after(self(), :tick, @tick_interval))
    else
      assign(socket, :tick_timer, nil)
    end
  end

  defp get_time_unit({"hour", _}), do: "minute"
  defp get_time_unit({"day", 1}), do: "hour"
  defp get_time_unit({"day", _}), do: "day"

  # The thresholds the device's resolved profile holds for each regular
  # metric. The Now card marks them on its bars and the chart hook draws them
  # across the charts, with the area past the warning threshold tinted.
  defp threshold_specs(nil), do: %{}

  defp threshold_specs(profile) do
    for metric <- profile.metrics, !metric.built_in, into: %{} do
      {metric.key, %{operator: metric.operator, warning: metric.warning_threshold, alert: metric.alert_threshold}}
    end
  end

  defp custom_metrics(metrics) do
    Enum.reject(metrics, &(elem(&1, 0) in @manual_metrics))
  end

  # The Now card's readings in the design's order, each only when the device
  # reports it, then any other metric the device reports.
  # On a phone, readings with a bar take a row each and the rest pair up. A
  # reading left without a partner takes the row, so no empty cell shows.
  defp phone_spans(tiles) do
    halves = Enum.count(tiles, &is_nil(&1[:percent]))

    {tiles, _index} =
      Enum.map_reduce(tiles, 0, fn tile, index ->
        if is_nil(tile[:percent]) do
          {Map.put(tile, :phone_full?, rem(halves, 2) == 1 and index == halves - 1), index + 1}
        else
          {Map.put(tile, :phone_full?, true), index}
        end
      end)

    tiles
  end

  defp phone_tile_class(tile) do
    ["max-sm:bg-surface-raised max-sm:px-4 max-sm:py-3", Map.get(tile, :phone_full?, true) && "max-sm:col-span-2"]
  end

  defp tiles(metrics, labels) do
    well_known =
      Enum.reject(
        [cpu_tile(metrics), memory_tile(metrics), disk_tile(metrics), temperature_tile(metrics), load_tile(metrics)],
        &is_nil/1
      )

    others =
      for {key, value} <- Enum.sort(custom_metrics(metrics)), is_number(value) do
        %{
          id: key,
          label: MetricLabels.label(key, labels),
          detail: nil,
          value: Utils.nice_round(value),
          unit: nil,
          percent: nil,
          key: key,
          keys: [key]
        }
      end

    well_known ++ others
  end

  defp cpu_tile(%{"cpu_usage_percent" => percent}) when is_number(percent) do
    %{
      id: "cpu",
      label: "CPU",
      detail: nil,
      value: round(percent),
      unit: "%",
      percent: percent,
      key: "cpu_usage_percent",
      keys: ["cpu_usage_percent"]
    }
  end

  defp cpu_tile(_metrics), do: nil

  defp memory_tile(%{"mem_used_percent" => percent} = metrics) when is_number(percent) do
    %{
      id: "memory",
      label: "Memory",
      detail: memory_detail(metrics),
      value: round(percent),
      unit: "%",
      percent: percent,
      key: "mem_used_percent",
      keys: ["mem_used_percent", "mem_used_mb"]
    }
  end

  defp memory_tile(%{"mem_used_mb" => used} = metrics) when is_number(used) do
    %{
      id: "memory",
      label: "Memory",
      detail: is_number(metrics["mem_size_mb"]) && "of #{megabytes(metrics["mem_size_mb"])} MB",
      value: megabytes(used),
      unit: "MB",
      percent: nil,
      key: "mem_used_mb",
      keys: ["mem_used_mb"]
    }
  end

  defp memory_tile(_metrics), do: nil

  defp memory_detail(%{"mem_used_mb" => used, "mem_size_mb" => size}) when is_number(used) and is_number(size) do
    "#{megabytes(used)} of #{megabytes(size)} MB"
  end

  defp memory_detail(_metrics), do: nil

  defp disk_tile(%{"disk_used_percentage" => percent} = metrics) when is_number(percent) do
    %{
      id: "disk",
      label: "Disk",
      detail: disk_detail(metrics),
      value: round(percent),
      unit: "%",
      percent: percent,
      key: "disk_used_percentage",
      keys: ["disk_used_percentage"]
    }
  end

  defp disk_tile(_metrics), do: nil

  defp disk_detail(%{"disk_total_kb" => total, "disk_available_kb" => available})
       when is_number(total) and is_number(available) do
    "#{gigabytes(total - available)} of #{gigabytes(total)} GB"
  end

  defp disk_detail(_metrics), do: nil

  defp temperature_tile(%{"cpu_temp" => temperature}) when is_number(temperature) do
    %{
      id: "cpu-temperature",
      label: "CPU temperature",
      detail: nil,
      value: round(temperature),
      unit: "°C",
      percent: nil,
      key: "cpu_temp",
      keys: ["cpu_temp"]
    }
  end

  defp temperature_tile(_metrics), do: nil

  defp load_tile(metrics) do
    values = Map.take(metrics, @load_keys)

    if Enum.any?(values, fn {_key, value} -> is_number(value) end) do
      %{id: "load", kind: :load, label: "Load average", values: values, key: "load_15min", keys: @load_keys}
    end
  end

  defp megabytes(value), do: number_to_delimited(value, precision: 0)

  # Devices report disk sizes in KiB, as `df` does.
  defp gigabytes(kilobytes), do: Utils.format_number(Float.round(kilobytes / 1_048_576, 1))

  defp load_value(value) when is_number(value), do: Utils.format_number(Float.round(value / 1, 2))
  defp load_value(_not_reported), do: "—"

  # A chart's current value: load averages to two places, as the Now card
  # shows them, anything else to one.
  defp reading("load_" <> _window, value), do: load_value(value)
  defp reading(_key, value), do: Utils.nice_round(value)

  defp clamp_percent(percent), do: percent |> max(0) |> min(100)

  # Where the thresholds fall along a percentage bar. One outside 0-100 has
  # nowhere to go.
  defp bar_ticks(nil), do: []

  defp bar_ticks(spec) do
    for {level, threshold} <- [warning: spec.warning, alert: spec.alert],
        is_number(threshold),
        threshold >= 0,
        threshold <= 100 do
      {level, threshold}
    end
  end

  defp level_text({"unhealthy", _key, _reason}), do: "text-alert-content"
  defp level_text(_warning), do: "text-warning-content"

  defp level_track(:alert), do: "bg-alert/22"
  defp level_track(:warning), do: "bg-warning/22"
  defp level_track(_within), do: "bg-line-default"

  defp level_fill(:alert), do: "bg-alert"
  defp level_fill(:warning), do: "bg-warning"
  defp level_fill(_within), do: "bg-content-faint"

  # Why a metric engaged, as the profile judged it: "≥ 85% for 62% of the
  # last hour" for a share of the window, "≥ 85% over the last hour" for the
  # median over it.
  defp breach_text(%{"aggregation" => "share"} = reason, unit) do
    "#{operator_symbol(reason["operator"])} #{with_unit(Utils.format_number(reason["threshold"]), unit)} for #{reason["value"]}% of #{last_period(reason["period_seconds"])}"
  end

  defp breach_text(%{"aggregation" => "count"} = reason, _unit) do
    "#{Utils.format_number(reason["value"])} in #{last_period(reason["period_seconds"])}, threshold #{Utils.format_number(reason["threshold"])}"
  end

  defp breach_text(%{"period_seconds" => seconds} = reason, unit) when is_integer(seconds) do
    "#{operator_symbol(reason["operator"])} #{with_unit(Utils.format_number(reason["threshold"]), unit)} over #{last_period(seconds)}"
  end

  defp breach_text(reason, unit) do
    "#{operator_symbol(reason["operator"])} #{with_unit(Utils.format_number(reason["threshold"]), unit)}"
  end

  defp operator_symbol(operator) when operator in [:lte, "lte"], do: "≤"
  defp operator_symbol(_gte), do: "≥"

  defp last_period(3600), do: "the last hour"
  defp last_period(86_400), do: "the last day"

  defp last_period(seconds) when is_integer(seconds) and rem(seconds, 3600) == 0,
    do: "the last #{div(seconds, 3600)} hours"

  defp last_period(seconds) when is_integer(seconds) and rem(seconds, 60) == 0,
    do: "the last #{div(seconds, 60)} minutes"

  defp last_period(seconds) when is_integer(seconds), do: "the last #{seconds} seconds"
  defp last_period(_unknown), do: "the period"

  defp thresholds_text(spec, unit) do
    operator = if spec.operator == :lte, do: "≤ ", else: ""

    "Warning #{operator}#{with_unit(Utils.format_number(spec.warning), unit)} · Alert #{operator}#{with_unit(Utils.format_number(spec.alert), unit)}"
  end

  # "88%", but "46 °C" and "1,612 MB".
  defp with_unit(value, nil), do: "#{value}"
  defp with_unit(value, "%"), do: "#{value}%"
  defp with_unit(value, unit), do: "#{value} #{unit}"

  defp breach_level(value, %{} = spec) when is_number(value) do
    breaches? = fn threshold ->
      is_number(threshold) and if(spec.operator == :lte, do: value <= threshold, else: value >= threshold)
    end

    cond do
      breaches?.(spec.alert) -> :alert
      breaches?.(spec.warning) -> :warning
      true -> nil
    end
  end

  defp breach_level(_value, _spec), do: nil

  defp breach_label(level, spec) do
    side = if spec.operator == :lte, do: "Below", else: "Above"
    "#{side} #{level}"
  end

  # A chart with a fixed scale, such as load average's 0 to 1, doesn't stretch
  # to thresholds far above it, so their lines aren't drawn. Said instead,
  # unless the readings have stretched the scale up to them.
  defp above_scale?(key, value, %{operator: :gte, warning: warning}) when is_number(value) and is_number(warning) do
    case suggested_max(key) do
      nil -> false
      max -> warning > max and value < max
    end
  end

  defp above_scale?(_key, _value, _spec), do: false

  defp chart_title(key, custom_labels) do
    case custom_labels do
      %{^key => label} -> label
      _no_custom_label -> chart_default_title(key) || MetricLabels.label(key, custom_labels)
    end
  end

  defp chart_default_title(key) do
    case Map.get(@chart_titles, key) do
      {title, _qualifier} -> title
      nil -> nil
    end
  end

  defp chart_qualifier(key) do
    case Map.get(@chart_titles, key) do
      {_title, qualifier} -> qualifier
      nil -> nil
    end
  end

  defp well_known?(key), do: Map.has_key?(@chart_titles, key)

  # A metric the device named itself shows its key beside the label it was
  # given, so the label can be matched back to what the device sends.
  defp show_key?(key, custom_labels), do: !well_known?(key) and chart_title(key, custom_labels) != key

  defp value_unit(key) do
    cond do
      key == "cpu_temp" -> "°C"
      String.ends_with?(key, "_percent") or String.ends_with?(key, "_percentage") -> "%"
      String.ends_with?(key, "_mb") -> "MB"
      true -> nil
    end
  end

  defp time_frame_label(unit, 1), do: "1 #{unit}"
  defp time_frame_label(unit, amount), do: "#{amount} #{unit}s"

  # "Nov 6, 11:15 AM – 2:15 PM", naming the day again only when the range
  # crosses one.
  defp time_range(from, until, time_zone) do
    until_format =
      if DateTimes.day_key(from, time_zone) == DateTimes.day_key(until, time_zone), do: :time, else: :short_datetime

    "#{DateTimes.to_local_string(from, time_zone, :short_datetime, false)} – #{DateTimes.to_local_string(until, time_zone, until_format, false)}"
  end

  # The profile's name as the health profiles page lists it.
  defp profile_name(%{platform: nil}), do: "Default profile"
  defp profile_name(%{platform: platform}), do: "#{platform} profile"

  defp health_docs(), do: "https://github.com/nerves-hub/nerves_hub_link?tab=readme-ov-file#configure-health"

  defp disconnected?(connection), do: is_nil(connection) || connection.status != :connected

  # Charts are keyed by metric name, and metric names come from the device --
  # `Extensions.Health` stores whatever keys a report carries. Deriving an
  # assign key per metric meant `String.to_atom/1` on device-controlled input,
  # and atoms are never reclaimed, so a fleet reporting novel keys made every
  # node that rendered this tab permanently heavier. A map keyed by the string
  # mints nothing.
  defp chart_data(socket, key), do: Map.get(socket.assigns.chart_data, key, AsyncResult.loading())

  defp put_chart_data(socket, key, result) do
    assign(socket, :chart_data, Map.put(socket.assigns.chart_data, key, result))
  end

  defp put_has_chart_data(socket, key, has_data?) do
    assign(socket, :has_chart_data, Map.put(socket.assigns.has_chart_data, key, has_data?))
  end

  # One of the time frames the History card offers, or the default for any
  # other: the amount sizes every chart query and the lane's labels.
  defp offered_time_frame(unit, amount) do
    Enum.find(@time_frame_opts, @default_time_frame, fn {offered_unit, offered_amount} ->
      offered_unit == unit and Integer.to_string(offered_amount) == amount
    end)
  end

  defp unix_ms_datetime(ms, fallback) do
    case DateTime.from_unix(round(ms), :millisecond) do
      {:ok, at} -> at
      {:error, _reason} -> fallback
    end
  end

  defp earliest(a, b), do: if(DateTime.before?(a, b), do: a, else: b)
  defp latest(a, b), do: if(DateTime.after?(a, b), do: a, else: b)
end
