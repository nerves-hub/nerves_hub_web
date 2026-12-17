defmodule NervesHubWeb.Live.Product.HealthSignals do
  @moduledoc """
  A product's health, each part on its own tab: Overview, which it opens
  on, History, Anomalies, Outliers, Flapping connections, Failing updates
  and Settings.

  The Overview tab counts the devices at each status, what drives them and
  the devices unhealthy longest (`NervesHub.HealthDetections.Overview`, from
  PostgreSQL, through the member's scope), with the change since yesterday
  from ClickHouse in a task for a member who sees every device. The History
  tab is how it went over 7, 30 or 90 days
  (`NervesHub.HealthDetections.History`, in a task), for a member who sees
  every device where analytics is on. The Settings tab opens on what each
  kind of detection counts as toward a device's health status
  (`NervesHubWeb.Components.HealthStatusSection`), then each signal's
  settings. Thresholds lists the product's health profiles under it, and
  edits the one picked (`?profile=`) in
  `NervesHubWeb.Components.ThresholdSettings`, for a member who sees every
  device. The page adds a platform profile itself, and its links to other
  profiles ask first while the open one has unsaved changes. The product
  settings' old Device health address opens the Thresholds section.

  The Anomalies tab lists the open and ended anomalies (a device unlike its
  own usual range), where a member says whether an ended one was useful, and
  the Settings tab the metrics watched
  (`NervesHubWeb.Components.AnomalySettings`). Both show only where
  `NervesHub.Anomalies.visible?/2` allows, so in preview only to server
  admins. Every read of anomalies takes the member's scope, so a member who
  sees only some devices sees only theirs, and the peers detector's episodes
  are left out, since the devices list shows them. Rows come from PostgreSQL;
  each open one's last day comes from ClickHouse in a task, and a sparkline
  shows a dash if it doesn't answer. Beside the tabs is how far the usual
  ranges have got with the metrics watched now (`Anomalies.ranges_status/2`).

  The Outliers tab, the devices unlike the others on their firmware and
  memory size, shows only where `Outliers.enabled?/1` allows, and only to a
  member who sees every device, since a device's peers are drawn from all
  of them. Outliers are found once as the page opens (`Outliers.find/3`, in a
  task), for the tab's count and the rows' "Also an outlier", and again
  only when the tab's period changes. The tab opens on the group with the
  most outliers: strips of its devices (`Outliers.spread/5`) over a list of
  its outliers, each with its furthest metric over the period
  (`Outliers.lines/5`), both read in one task as the tab opens and when its
  group or period changes. Another tab reads neither.

  The Flapping connections tab shows devices that keep dropping their
  connection and coming back (`NervesHub.HealthDetections`), wherever
  analytics is on: the open ones and the ones that ended in the last day,
  or every one that ended in the last 30 days, drawn by
  `NervesHubWeb.Components.FlappingConnections`. Its settings are a section
  of the Settings tab (`NervesHubWeb.Components.FlappingSettings`), beside
  the anomalies'.

  The Failing updates tab shows devices that keep failing to take the
  firmware they're sent (`NervesHub.HealthDetections.UpdateFailures`), for
  every product: the open ones and the ones that ended in the last day, or
  every one that ended in the last 30 days, narrowed to one firmware
  (`firmware=`) or grouped by it (`group=firmware`, narrowed by how each
  device's last failure ended with `last=`), drawn by
  `NervesHubWeb.Components.FailingUpdates`. Its settings are a section of
  the Settings tab (`NervesHubWeb.Components.UpdateFailureSettings`).

  Every product has the page, since every device has a status. Filters
  live in the URL, and what's listed, the status and the product are read
  again every minute.
  """

  use NervesHubWeb, :live_view

  import NervesHubWeb.Components.Fleet, only: [count_noun: 3, delimited: 1]

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.Accounts.User.DisplayPreferences
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Anomalies.BasicDetector
  alias NervesHub.Devices.Device
  alias NervesHub.Firmwares
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.AlarmList
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.History
  alias NervesHub.HealthDetections.Overview
  alias NervesHub.HealthDetections.Status
  alias NervesHub.HealthDetections.UpdateFailures
  alias NervesHub.HealthSignals
  alias NervesHub.Insights.Outliers
  alias NervesHub.Products
  alias NervesHub.Products.HealthProfiles
  alias NervesHubWeb.Components.AlarmDetections, as: AlarmView
  alias NervesHubWeb.Components.AlarmSettings
  alias NervesHubWeb.Components.AnomalyDismissal
  alias NervesHubWeb.Components.AnomalySettings
  alias NervesHubWeb.Components.DeviceSleep
  alias NervesHubWeb.Components.Dialog
  alias NervesHubWeb.Components.EarlyRelease
  alias NervesHubWeb.Components.FailingUpdates, as: FailingView
  alias NervesHubWeb.Components.FlappingConnections, as: FlappingView
  alias NervesHubWeb.Components.FlappingSettings
  alias NervesHubWeb.Components.HealthOverview
  alias NervesHubWeb.Components.HealthSignals, as: HealthSignalsView
  alias NervesHubWeb.Components.HealthStatusSection
  alias NervesHubWeb.Components.Outliers, as: OutliersView
  alias NervesHubWeb.Components.OutlierSettings
  alias NervesHubWeb.Components.ProductList
  alias NervesHubWeb.Components.ThresholdSettings
  alias NervesHubWeb.Components.UpdateFailureSettings
  alias Phoenix.LiveView.AsyncResult

  @page_sizes [25, 50, 100]
  @tabs %{
    "overview" => :overview,
    "history" => :history,
    "open" => :open,
    "ended" => :ended,
    "outliers" => :outliers,
    "flapping" => :flapping,
    "flapping_ended" => :flapping_ended,
    "failing" => :failing,
    "failing_ended" => :failing_ended,
    "alarms" => :alarms,
    "alarms_ended" => :alarms_ended,
    "settings" => :settings
  }

  @flapping_tabs [:flapping, :flapping_ended]
  @failing_tabs [:failing, :failing_ended]
  @alarm_tabs [:alarms, :alarms_ended]

  # The longest alarm name, as `NervesHub.Devices.Alarms` stores them.
  @alarm_name_max 255

  # The most of the alarms that ended in the last day the Alarms tab lists.
  @recent_alarms 100

  # The networks a flapping connection can be narrowed to.
  @interfaces ["wifi", "ethernet", "cellular"]

  # "Ended" counts the anomalies that ended in this many days.
  @recent_days 7

  @refresh_every to_timeout(minute: 1)

  # The sparklines are 15-minute means, so they're read again only when the
  # rows change or a new quarter-hour may have come in.
  @last_day_fresh_for 15 * 60

  # The change since yesterday and the History tab read a product's whole
  # health history from ClickHouse, so they're read again at most this often.
  @history_fresh_for 5 * 60

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def mount(params, _session, %{assigns: %{current_scope: scope, live_action: :redirect}} = socket) do
    # The old address was the anomalies' own page.
    query = params |> Map.drop(["org_name", "product_name"]) |> Map.put_new("tab", "open")

    socket
    |> push_navigate(to: ~p"/org/#{scope.org}/#{scope.product}/health?#{query}")
    |> ok()
  end

  @decorate requires_membership()
  def mount(params, _session, %{assigns: %{current_scope: scope, live_action: :thresholds}} = socket) do
    # The old Device health address; its links land on Thresholds.
    query = compact(%{"tab" => "settings", "section" => "thresholds", "profile" => params["profile"]})

    socket
    |> push_navigate(to: ~p"/org/#{scope.org}/#{scope.product}/health?#{query}")
    |> ok()
  end

  @decorate requires_membership()
  def mount(params, _session, %{assigns: %{current_scope: scope}} = socket) do
    if connected?(socket), do: schedule_refresh()

    socket
    |> assign(:product, scope.product)
    |> assign(:page_title, "#{scope.product.name} Health signals")
    |> assign(:anomalies?, Anomalies.visible?(scope, scope.product))
    |> assign(:anomaly_settings?, anomaly_settings_shown?(scope, scope.product))
    |> assign(:outliers?, outliers_shown?(scope))
    |> assign(:flapping?, HealthDetections.available?())
    |> assign(:history?, HealthDetections.available?() and not Scope.devices_limited?(scope))
    |> assign(:thresholds?, not Scope.devices_limited?(scope))
    |> assign(:outlier_settings?, not Scope.devices_limited?(scope))
    |> assign(:threshold_profiles, [])
    |> assign(:threshold_device_counts, %{})
    |> assign(:threshold_platforms, [])
    |> assign(:threshold_profile_id, nil)
    |> assign(:threshold_profile, nil)
    |> assign(:threshold_unsaved, 0)
    |> assign(:threshold_select_resets, 0)
    |> assign(:product_labels, Products.custom_health_metrics_labels(scope.product))
    |> assign(:recent_days, @recent_days)
    |> assign(:dismissing, nil)
    |> assign(:flapping, nil)
    |> assign(:flapping_dismissing, nil)
    |> assign(:flapping_show_all?, false)
    |> assign(:failing, nil)
    |> assign(:failing_dismissing, nil)
    |> assign(:failing_show_all?, false)
    |> assign(:alarms, nil)
    |> assign(:alarm_dismissing, nil)
    |> assign(:alarms_show_all, [])
    |> assign(:alarm_count, 0)
    |> assign(:last_day, %{})
    |> assign(:last_day_for, nil)
    |> assign(:found, nil)
    |> assign(:searching_period, nil)
    |> assign(:found_at, nil)
    |> assign(:outlier_ids, MapSet.new())
    |> assign(:outliers_period, period_param(params))
    |> assign(:history_days, days_param(params))
    |> assign(:outlier_group, group_param(params))
    |> assign(:group_reads, AsyncResult.loading())
    |> assign(:group_reading, nil)
    |> assign(:group_reads_for, nil)
    |> assign(:outlier_devices, %{})
    |> assign(:peer_strips, DisplayPreferences.peer_strips(scope.user.display_preferences))
    |> assign(:changes, nil)
    |> assign(:changes_at, nil)
    |> assign(:history, nil)
    |> assign(:history_for, nil)
    |> assign(:history_at, nil)
    |> sidebar_tab(:health_signals)
    |> find_outliers()
    |> ok()
  end

  # A device's peers are drawn from all of the product's devices, so a
  # member who sees only some of them sees none of this.
  defp outliers_shown?(scope), do: Outliers.enabled?(scope.product) and not Scope.devices_limited?(scope)

  # The Anomalies settings, with the switch that turns them on, are there
  # whenever the server has anomalies, except while the product is in
  # preview for a member who doesn't see it then.
  defp anomaly_settings_shown?(scope, product),
    do: Anomalies.enabled?() and (product.anomalies != :preview or Anomalies.visible?(scope, product))

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def handle_params(params, _uri, socket) do
    tab = tab_param(params, socket.assigns)

    socket
    |> assign(:tab, tab)
    |> assign(:filters, parse_filters(params, tab))
    |> assign(:outlier_filters, parse_outlier_filters(params, tab))
    |> assign(:interface, if(tab in @flapping_tabs, do: one_of(params["interface"], @interfaces)))
    |> assign_failing_params(params, tab)
    |> assign(:alarm_name, if(tab in @alarm_tabs, do: alarm_name_param(params["alarm"])))
    |> assign(:alarm_grouped?, tab == :alarms and params["group"] == "alarm")
    |> assign(:settings_section, section_param(params, socket.assigns))
    |> assign_threshold_profile_id(params)
    |> assign(:history_days, if(tab == :history, do: days_param(params), else: socket.assigns.history_days))
    |> assign(:page_number, integer_param(params, "page", 1))
    |> assign(:page_size, page_size_param(params))
    |> follow_outlier_params(params, tab)
    |> assign_outlier_list()
    |> load()
    |> noreply()
  end

  # The tab asked for, if the member has it, else the first they have.
  defp tab_param(params, assigns) do
    tab = Map.get(@tabs, params["tab"])
    if tab in available_tabs(assigns), do: tab, else: :overview
  end

  defp available_tabs(%{anomalies?: anomalies?, outliers?: outliers?, flapping?: flapping?} = assigns) do
    Enum.concat([
      [:overview],
      if(assigns.history?, do: [:history], else: []),
      if(anomalies?, do: [:open, :ended], else: []),
      if(outliers?, do: [:outliers], else: []),
      if(flapping?, do: @flapping_tabs, else: []),
      @failing_tabs,
      @alarm_tabs,
      [:settings]
    ])
  end

  # Which settings the Settings tab shows: health status first, then
  # thresholds, flapping connections, failing updates, anomalies and
  # outliers, of those the member gets, then alarms.
  defp section_param(params, assigns) do
    sections = settings_sections(assigns)
    Enum.find(sections, List.first(sections), &(Atom.to_string(&1) == params["section"]))
  end

  defp section_name(:health_status), do: "Health status"
  defp section_name(:flapping), do: "Flapping connections"
  defp section_name(:update_failures), do: "Failing updates"
  defp section_name(:anomalies), do: "Anomalies"
  defp section_name(:outliers), do: "Outliers"
  defp section_name(:alarms), do: "Alarms"

  @doc false
  # Outliers are kept to a member who sees every device, since every group
  # is drawn from all of them, and stay listed when they're off so they can
  # be turned back on.
  def settings_sections(assigns) do
    %{anomaly_settings?: anomalies?, flapping?: flapping?, thresholds?: thresholds?, outlier_settings?: outliers?} =
      assigns

    Enum.concat([
      [:health_status],
      if(thresholds?, do: [:thresholds], else: []),
      if(flapping?, do: [:flapping], else: []),
      [:update_failures],
      if(anomalies?, do: [:anomalies], else: []),
      if(outliers?, do: [:outliers], else: []),
      [:alarms]
    ])
  end

  @doc false
  # What a section's link says beside its name.
  def section_count(:flapping, product), do: if(product.flapping.enabled, do: "On", else: "Off")

  def section_count(:update_failures, product),
    do: if(HealthDetections.update_failures(product).enabled, do: "On", else: "Off")

  def section_count(:anomalies, product) do
    if product.anomalies == :off,
      do: "Off",
      else: count_noun(length(Anomalies.metrics(product)), "metric", "metrics")
  end

  def section_count(:outliers, product) do
    if Outliers.enabled?(product),
      do: count_noun(length(Outliers.rows(Outliers.metrics(product))), "metric", "metrics"),
      else: "Off"
  end

  def section_count(:alarms, product),
    do: count_noun(length(HealthDetections.alarm_settings(product).rules), "rule", "rules")

  # The profile Thresholds shows, from the URL. Leaving Thresholds leaves
  # its draft behind, so no link asks about it any more.
  defp assign_threshold_profile_id(%{assigns: %{tab: :settings, settings_section: :thresholds}} = socket, params),
    do: assign(socket, :threshold_profile_id, params["profile"])

  defp assign_threshold_profile_id(socket, _params) do
    socket
    |> assign(:threshold_profile_id, nil)
    |> assign(:threshold_unsaved, 0)
  end

  # The product's health profiles, with the devices each applies to and the
  # platforms that could have one, for the Settings tab. Read again with
  # every visit and refresh, so a profile added or deleted elsewhere shows.
  defp assign_thresholds(%{assigns: %{tab: :settings, thresholds?: true} = assigns} = socket) do
    %{product: product, current_scope: scope} = assigns
    profiles = HealthProfiles.all_for_product(product)
    taken = profiles |> Enum.map(& &1.platform) |> Enum.reject(&is_nil/1)

    platforms =
      product
      |> Firmwares.get_unique_platforms()
      |> Enum.reject(&(is_nil(&1) or &1 in taken))
      |> Enum.sort()

    socket
    |> assign(:threshold_profiles, profiles)
    |> assign(:threshold_device_counts, HealthProfiles.device_counts(product, scope.user, profiles))
    |> assign(:threshold_platforms, platforms)
    |> assign(:threshold_profile, threshold_profile(profiles, assigns.threshold_profile_id))
    |> leave_deleted_profile(assigns.threshold_profile)
  end

  defp assign_thresholds(socket), do: socket

  # The profile open was deleted elsewhere, and a refresh has found it gone:
  # say so rather than swap Default in under its draft.
  defp leave_deleted_profile(%{assigns: %{threshold_profile: %{id: id}}} = socket, %{id: id}), do: socket

  defp leave_deleted_profile(socket, %{id: id, platform: platform}) do
    if socket.assigns.threshold_profile_id == to_string(id) do
      socket
      |> assign(:threshold_unsaved, 0)
      |> put_flash(:error, "The #{platform} profile was deleted by someone else. Its devices use Default again.")
      |> push_patch(to: threshold_path(socket.assigns, nil))
    else
      socket
    end
  end

  defp leave_deleted_profile(socket, nil), do: socket

  # The profile Thresholds shows: the one asked for, else Default.
  defp threshold_profile(profiles, id) do
    Enum.find(profiles, &(to_string(&1.id) == id)) || Enum.find(profiles, &is_nil(&1.platform)) || List.first(profiles)
  end

  defp create_platform_profile(socket, platform) when platform in [nil, ""], do: socket

  # Creating a profile opens it, which would drop the draft, so with unsaved
  # changes it doesn't, and its select is put back as the profile select is.
  defp create_platform_profile(%{assigns: %{threshold_unsaved: unsaved}} = socket, _platform) when unsaved > 0 do
    socket
    |> update(:threshold_select_resets, &(&1 + 1))
    |> put_flash(:error, "Save or discard your changes before adding a profile.")
  end

  defp create_platform_profile(socket, platform) do
    case HealthProfiles.create_platform_profile(socket.assigns.product, platform) do
      {:ok, profile} ->
        socket
        |> put_flash(:info, "A health profile for #{profile.platform} was created, starting as a copy of Default.")
        |> push_patch(to: threshold_path(socket.assigns, profile.id))

      {:error, changeset} ->
        message = changeset |> ThresholdSettings.error_messages() |> Enum.join(" ")

        socket
        |> update(:threshold_select_resets, &(&1 + 1))
        |> put_flash(:error, "The profile wasn't created: #{message}")
    end
  end

  # Where the page is too narrow for the Settings list's profiles, they're a
  # select. A select can't ask first as the links do, so with unsaved changes
  # it doesn't switch, and is put back by giving it a new id.
  @impl Phoenix.LiveView
  @decorate requires_membership()
  def handle_event("select-profile", %{"profile" => profile_id}, socket) do
    if socket.assigns.threshold_unsaved > 0 and profile_id != to_string(socket.assigns.threshold_profile.id) do
      socket
      |> update(:threshold_select_resets, &(&1 + 1))
      |> put_flash(:error, "Save or discard your changes before switching profiles.")
      |> noreply()
    else
      socket
      |> push_patch(to: threshold_path(socket.assigns, profile_id))
      |> noreply()
    end
  end

  # A member who sees only some devices can't hold `product:update` (see
  # `OrgRole`), so whoever gets here sees every device a profile would judge.
  @decorate requires_permission(:"product:update")
  def handle_event("create-platform-profile", params, socket) do
    socket
    |> create_platform_profile(params["platform"])
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("filter", params, socket) do
    filters = socket.assigns.filters

    socket
    |> patch_to(%{
      "stage" => Map.get(params, "stage", to_param(filters.stage)),
      "ending" => Map.get(params, "ending", to_param(filters.ending)),
      "firmware" => Map.get(params, "firmware", filters.firmware),
      "search" => Map.get(params, "search", filters.search),
      "page" => "1"
    })
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("paginate", %{"page" => page}, socket) do
    socket
    |> patch_to(%{"page" => page})
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("set-paginate-opts", %{"page-size" => page_size}, socket) do
    socket
    |> patch_to(%{"page_size" => page_size, "page" => "1"})
    |> noreply()
  end

  # Expected change and Not a problem, from an open one's menu, ask "What
  # was it?" with that answer picked.
  @decorate requires_permission(:"anomaly:dismiss")
  def handle_event("dismiss-open", %{"id" => id, "feedback" => feedback}, socket) do
    anomaly = Enum.find(socket.assigns.anomalies, &(Integer.to_string(&1.id) == to_string(id) and is_nil(&1.ended_at)))

    if anomaly && match?({:ok, _}, Anomalies.parse_feedback(feedback)) do
      socket
      |> assign(:dismissing, %{anomaly: anomaly, feedback: feedback, note: ""})
      |> noreply()
    else
      noreply(socket)
    end
  end

  # Keeps the answer and the note as they change, so the minute's reload
  # doesn't put back what the menu picked.
  @decorate requires_permission(:"anomaly:dismiss")
  def handle_event("dismiss-change", params, socket) do
    with %{anomaly: %Anomaly{id: id}} = dismissing <- socket.assigns.dismissing,
         true <- params["anomaly_id"] == Integer.to_string(id) do
      socket
      |> assign(:dismissing, AnomalyDismissal.change(dismissing, params))
      |> noreply()
    else
      _closed_or_another -> noreply(socket)
    end
  end

  @decorate requires_membership()
  def handle_event("dismiss-cancel", _params, socket) do
    socket
    |> assign(:dismissing, nil)
    |> noreply()
  end

  @decorate requires_permission(:"anomaly:dismiss")
  def handle_event("dismiss", %{"anomaly_id" => id, "feedback" => feedback} = params, socket) do
    with {id, ""} <- Integer.parse(to_string(id)),
         {:ok, feedback} <- Anomalies.parse_feedback(feedback),
         {:ok, _anomaly} <- Anomalies.dismiss(socket.assigns.current_scope, id, feedback, params["note"]) do
      socket
      |> assign(:dismissing, nil)
      |> put_flash(:info, "Anomaly dismissed.")
      |> load()
      |> noreply()
    else
      {:error, %Ecto.Changeset{}} ->
        socket
        |> put_flash(:error, "A note can be up to #{Anomaly.note_max_length()} characters.")
        |> noreply()

      _not_found ->
        socket
        |> assign(:dismissing, nil)
        |> put_flash(:error, "That anomaly has already ended.")
        |> load()
        |> noreply()
    end
  end

  @decorate requires_permission(:"anomaly:feedback")
  def handle_event("rate", %{"id" => id, "rating" => rating}, socket) do
    with {id, ""} <- Integer.parse(to_string(id)),
         rating when not is_nil(rating) <- atom_param(rating, Anomaly.ratings()),
         {:ok, _anomaly} <- Anomalies.rate(socket.assigns.current_scope, id, rating) do
      socket
      |> load()
      |> noreply()
    else
      {:error, :already_rated} ->
        socket
        |> put_flash(:info, "Someone has already said whether that one was useful.")
        |> load()
        |> noreply()

      _not_found ->
        socket
        |> load()
        |> noreply()
    end
  end

  # The History tab's period, kept in the URL.
  @decorate requires_membership()
  def handle_event("history-days", %{"days" => days}, socket) do
    socket
    |> patch_to(%{"days" => days})
    |> noreply()
  end

  # The Outliers tab's period and search, kept in the URL. The metric and
  # the group are links.
  @decorate requires_membership()
  def handle_event("outlier-filter", params, socket) do
    socket
    |> patch_to(%{
      "period" => Map.get(params, "period", socket.assigns.outliers_period),
      "search" => Map.get(params, "search", socket.assigns.outlier_filters.search)
    })
    |> noreply()
  end

  # Whether the strips of the group's devices are open, kept for the user.
  @decorate requires_membership()
  def handle_event("toggle-peer-strips", _params, %{assigns: %{current_scope: scope}} = socket) do
    shown = if socket.assigns.peer_strips == :shown, do: :hidden, else: :shown
    socket = assign(socket, :peer_strips, shown)

    case Accounts.update_user_peer_strips(scope.user, shown) do
      {:ok, user} -> socket |> assign(:current_scope, %{scope | user: user}) |> noreply()
      {:error, _changeset} -> noreply(socket)
    end
  end

  # The Flapping connections tab's network, kept in the URL.
  @decorate requires_membership()
  def handle_event("flapping-filter", params, socket) do
    socket
    |> patch_to(%{"interface" => one_of(params["interface"], @interfaces), "page" => "1"})
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("flapping-show-all", _params, socket) do
    socket
    |> assign(:flapping_show_all?, true)
    |> noreply()
  end

  # The Failing updates tab's firmware, kept in the URL. Picking another
  # drops a card's last-failure choice.
  @decorate requires_membership()
  def handle_event("failing-filter", params, socket) do
    socket
    |> patch_to(%{"firmware" => uuid_param(params["firmware"]), "last" => nil, "page" => "1"})
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("failing-group", _params, socket) do
    socket
    |> patch_to(%{"group" => if(!socket.assigns.failing_grouped?, do: "firmware"), "last" => nil})
    |> noreply()
  end

  # A card's last-failure chip narrows it to those devices; picking it again
  # shows them all.
  @decorate requires_membership()
  def handle_event("failing-last", %{"last" => key} = params, socket) do
    picked = {params["firmware"], key}
    last = if socket.assigns.failing_last != picked, do: "#{params["firmware"]}:#{key}"

    socket
    |> patch_to(%{"last" => last})
    |> noreply()
  end

  @decorate requires_membership()
  def handle_event("failing-show-all", _params, socket) do
    socket
    |> assign(:failing_show_all?, true)
    |> noreply()
  end

  # Dismiss, on an open one's row, asks what it was.
  @decorate requires_permission(:"health_detection:dismiss")
  def handle_event("failing-dismiss-open", %{"id" => id}, socket) do
    open = if socket.assigns.failing, do: socket.assigns.failing.open, else: []

    case Enum.find(open, &(Integer.to_string(&1.id) == to_string(id))) do
      nil ->
        noreply(socket)

      detection ->
        socket
        |> assign(:failing_dismissing, %{detection: detection, feedback: "expected", note: ""})
        |> noreply()
    end
  end

  @decorate requires_permission(:"health_detection:dismiss")
  def handle_event("failing-dismiss-change", params, socket) do
    with %{detection: %{id: id}} = dismissing <- socket.assigns.failing_dismissing,
         true <- params["detection_id"] == Integer.to_string(id) do
      socket
      |> assign(:failing_dismissing, AnomalyDismissal.change(dismissing, params))
      |> noreply()
    else
      _closed_or_another -> noreply(socket)
    end
  end

  @decorate requires_membership()
  def handle_event("failing-dismiss-cancel", _params, socket) do
    socket
    |> assign(:failing_dismissing, nil)
    |> noreply()
  end

  @decorate requires_permission(:"health_detection:dismiss")
  def handle_event("failing-dismiss", %{"detection_id" => id, "feedback" => feedback} = params, socket) do
    with {id, ""} <- Integer.parse(to_string(id)),
         {:ok, feedback} <- Anomalies.parse_feedback(feedback),
         {:ok, _detection} <- HealthDetections.dismiss(socket.assigns.current_scope, id, feedback, params["note"]) do
      socket
      |> assign(:failing_dismissing, nil)
      |> put_flash(:info, "Failing updates dismissed.")
      |> load()
      |> noreply()
    else
      {:error, %Ecto.Changeset{}} ->
        socket
        |> put_flash(:error, "A note can be up to #{Detection.note_max_length()} characters.")
        |> noreply()

      _not_found ->
        socket
        |> assign(:failing_dismissing, nil)
        |> put_flash(:error, "Those failing updates have already ended.")
        |> load()
        |> noreply()
    end
  end

  # Dismiss, on an open one's row, asks what it was.
  @decorate requires_permission(:"health_detection:dismiss")
  def handle_event("flapping-dismiss-open", %{"id" => id}, socket) do
    open = if socket.assigns.flapping, do: socket.assigns.flapping.open, else: []

    case Enum.find(open, &(Integer.to_string(&1.id) == to_string(id))) do
      nil ->
        noreply(socket)

      detection ->
        socket
        |> assign(:flapping_dismissing, %{detection: detection, feedback: "expected", note: ""})
        |> noreply()
    end
  end

  @decorate requires_permission(:"health_detection:dismiss")
  def handle_event("flapping-dismiss-change", params, socket) do
    with %{detection: %{id: id}} = dismissing <- socket.assigns.flapping_dismissing,
         true <- params["detection_id"] == Integer.to_string(id) do
      socket
      |> assign(:flapping_dismissing, AnomalyDismissal.change(dismissing, params))
      |> noreply()
    else
      _closed_or_another -> noreply(socket)
    end
  end

  @decorate requires_membership()
  def handle_event("flapping-dismiss-cancel", _params, socket) do
    socket
    |> assign(:flapping_dismissing, nil)
    |> noreply()
  end

  @decorate requires_permission(:"health_detection:dismiss")
  def handle_event("flapping-dismiss", %{"detection_id" => id, "feedback" => feedback} = params, socket) do
    with {id, ""} <- Integer.parse(to_string(id)),
         {:ok, feedback} <- Anomalies.parse_feedback(feedback),
         {:ok, _detection} <- HealthDetections.dismiss(socket.assigns.current_scope, id, feedback, params["note"]) do
      socket
      |> assign(:flapping_dismissing, nil)
      |> put_flash(:info, "Flapping connection dismissed.")
      |> load()
      |> noreply()
    else
      {:error, %Ecto.Changeset{}} ->
        socket
        |> put_flash(:error, "A note can be up to #{Detection.note_max_length()} characters.")
        |> noreply()

      _not_found ->
        socket
        |> assign(:flapping_dismissing, nil)
        |> put_flash(:error, "That flapping connection has already ended.")
        |> load()
        |> noreply()
    end
  end

  # The Alarms tab's alarm name, kept in the URL.
  @decorate requires_membership()
  def handle_event("alarm-filter", params, socket) do
    socket
    |> patch_to(%{"alarm" => alarm_name_param(params["alarm"]), "page" => "1"})
    |> noreply()
  end

  # Grouping the open ones by alarm name, kept in the URL.
  @decorate requires_membership()
  def handle_event("alarm-group", _params, socket) do
    socket
    |> patch_to(%{"group" => if(!socket.assigns.alarm_grouped?, do: "alarm")})
    |> noreply()
  end

  # Show N more, in the list or in one name's card when grouped.
  @decorate requires_membership()
  def handle_event("alarm-show-all", %{"stage" => stage} = params, socket) when stage in ["confirmed", "suspected"] do
    stage = String.to_existing_atom(stage)

    shown =
      case params do
        %{"name" => name} -> with(name when is_binary(name) <- alarm_name_param(name), do: {name, stage})
        _ -> stage
      end

    socket
    |> update(:alarms_show_all, &if(shown, do: Enum.uniq([shown | &1]), else: &1))
    |> noreply()
  end

  # Dismiss, on an open one's row, asks what it was.
  @decorate requires_permission(:"health_detection:dismiss")
  def handle_event("alarm-dismiss-open", %{"id" => id}, socket) do
    open = if socket.assigns.alarms, do: socket.assigns.alarms.open, else: []

    case Enum.find(open, &(Integer.to_string(&1.id) == to_string(id))) do
      nil ->
        noreply(socket)

      detection ->
        socket
        |> assign(:alarm_dismissing, %{detection: detection, feedback: "expected", note: ""})
        |> noreply()
    end
  end

  @decorate requires_permission(:"health_detection:dismiss")
  def handle_event("alarm-dismiss-change", params, socket) do
    with %{detection: %{id: id}} = dismissing <- socket.assigns.alarm_dismissing,
         true <- params["detection_id"] == Integer.to_string(id) do
      socket
      |> assign(:alarm_dismissing, AnomalyDismissal.change(dismissing, params))
      |> noreply()
    else
      _closed_or_another -> noreply(socket)
    end
  end

  @decorate requires_membership()
  def handle_event("alarm-dismiss-cancel", _params, socket) do
    socket
    |> assign(:alarm_dismissing, nil)
    |> noreply()
  end

  @decorate requires_permission(:"health_detection:dismiss")
  def handle_event("alarm-dismiss", %{"detection_id" => id, "feedback" => feedback} = params, socket) do
    with {id, ""} <- Integer.parse(to_string(id)),
         {:ok, feedback} <- Anomalies.parse_feedback(feedback),
         {:ok, _detection} <- HealthDetections.dismiss(socket.assigns.current_scope, id, feedback, params["note"]) do
      socket
      |> assign(:alarm_dismissing, nil)
      |> put_flash(:info, "Alarm dismissed. It isn't cleared on the device.")
      |> load()
      |> noreply()
    else
      {:error, %Ecto.Changeset{}} ->
        socket
        |> put_flash(:error, "A note can be up to #{Detection.note_max_length()} characters.")
        |> noreply()

      _not_found ->
        socket
        |> assign(:alarm_dismissing, nil)
        |> put_flash(:error, "That alarm has already ended.")
        |> load()
        |> noreply()
    end
  end

  @impl Phoenix.LiveView
  def handle_info(:refresh, socket) do
    schedule_refresh()

    socket
    |> reload_product()
    |> load()
    |> noreply()
  end

  def handle_info({AnomalySettings, :saved, product, message}, socket) do
    socket
    |> assign_switched(product)
    |> put_flash(:info, message)
    |> load()
    |> noreply()
  end

  # Someone saved the list since the Settings tab's draft began. The tab keeps
  # the draft, and its Discard starts again from the product reloaded here.
  def handle_info({AnomalySettings, :stale}, socket) do
    socket
    |> reload_switched()
    |> put_flash(:error, "Someone else saved changes to this list. Discard yours to see theirs.")
    |> load()
    |> noreply()
  end

  # The Settings tab saved the list, then the switch was refused. Reloading
  # the product hands the tab the list it saved.
  def handle_info({AnomalySettings, :switch_refused, message}, socket) do
    socket
    |> reload_switched()
    |> put_flash(:error, message)
    |> load()
    |> noreply()
  end

  def handle_info({AnomalySettings, :flash, kind, message}, socket) do
    socket
    |> put_flash(kind, message)
    |> noreply()
  end

  def handle_info({HealthStatusSection, :saved, product}, socket) do
    socket
    |> assign(:product, product)
    |> put_flash(:info, "Saved. Each device's status is being worked out again.")
    |> noreply()
  end

  def handle_info({HealthStatusSection, :flash, kind, message}, socket) do
    socket
    |> put_flash(kind, message)
    |> noreply()
  end

  def handle_info({ThresholdSettings, :unsaved, count}, socket) do
    socket
    |> assign(:threshold_unsaved, count)
    |> noreply()
  end

  def handle_info({ThresholdSettings, :saved, message}, socket) do
    socket
    |> put_flash(:info, message)
    |> assign_thresholds()
    |> noreply()
  end

  # The profile shown is gone: deleted here, or by someone else under an
  # edit. Default takes its place.
  def handle_info({ThresholdSettings, :deleted, kind, message}, socket) do
    socket
    |> assign(:threshold_unsaved, 0)
    |> put_flash(kind, message)
    |> push_patch(to: threshold_path(socket.assigns, nil))
    |> noreply()
  end

  def handle_info({ThresholdSettings, :flash, kind, message}, socket) do
    socket
    |> put_flash(kind, message)
    |> noreply()
  end

  def handle_info({FlappingSettings, :saved, product}, socket) do
    message =
      if product.flapping.enabled,
        do: "Saved. Devices are judged with the new numbers from the next check.",
        else: "Saved. Flapping connections are off for this product."

    socket
    |> assign(:product, product)
    |> put_flash(:info, message)
    |> load()
    |> noreply()
  end

  def handle_info({FlappingSettings, :flash, kind, message}, socket) do
    socket
    |> put_flash(kind, message)
    |> noreply()
  end

  def handle_info({UpdateFailureSettings, :saved, product}, socket) do
    message =
      if HealthDetections.update_failures(product).enabled,
        do: "Saved. Devices are judged with the new number from their next update.",
        else: "Saved. Failing updates are off for this product."

    socket
    |> assign(:product, product)
    |> put_flash(:info, message)
    |> load()
    |> noreply()
  end

  def handle_info({AlarmSettings, :saved, product}, socket) do
    socket
    |> assign(:product, product)
    |> put_flash(:info, "Saved. Each device's alarms count as these rules say from now on.")
    |> load()
    |> noreply()
  end

  def handle_info({UpdateFailureSettings, :flash, kind, message}, socket) do
    socket
    |> put_flash(kind, message)
    |> noreply()
  end

  def handle_info({AlarmSettings, :flash, kind, message}, socket) do
    socket
    |> put_flash(kind, message)
    |> noreply()
  end

  # The outliers found were compared on the metrics saved before, so they're
  # found again.
  def handle_info({OutlierSettings, :saved, product}, socket) do
    message =
      if product.outliers_enabled,
        do: "Saved. Devices are compared on these metrics from now on.",
        else: "Saved. Outliers are off for this product."

    socket
    |> assign_switched(product)
    |> find_outliers_again()
    |> put_flash(:info, message)
    |> load()
    |> noreply()
  end

  # Someone else changed the switch or the metrics since the draft began,
  # so the outliers found were compared on what they replaced too.
  def handle_info({OutlierSettings, :stale}, socket) do
    socket
    |> reload_switched()
    |> find_outliers_again()
    |> put_flash(:error, "Someone else saved changes to these settings. Discard yours to see theirs.")
    |> load()
    |> noreply()
  end

  def handle_info({OutlierSettings, :flash, kind, message}, socket) do
    socket
    |> put_flash(kind, message)
    |> noreply()
  end

  # A product saved from the Settings tab may have turned anomalies or
  # outliers on or off, which brings their tabs and counts with it.
  defp assign_switched(%{assigns: %{current_scope: scope}} = socket, product) do
    scope = %{scope | product: product}

    socket
    |> assign(:product, product)
    |> assign(:anomalies?, Anomalies.visible?(scope, product))
    |> assign(:anomaly_settings?, anomaly_settings_shown?(scope, product))
    |> assign(:outliers?, outliers_shown?(scope))
  end

  # The product as saved now, with the tabs its switches bring.
  defp reload_switched(socket), do: socket |> reload_product() |> then(&assign_switched(&1, &1.assigns.product))

  # A search under way was for what the save replaced, so it stops.
  defp find_outliers_again(socket) do
    socket
    |> cancel_async(:outliers)
    |> assign(:found, nil)
    |> assign(:found_at, nil)
    |> assign(:outlier_ids, MapSet.new())
    |> find_outliers()
  end

  # So a save made elsewhere reaches the Settings tab and the status line. A
  # product deleted meanwhile keeps the one the page has.
  defp reload_product(%{assigns: %{product: product}} = socket) do
    case Products.get_product(product.id) do
      {:ok, fresh} -> assign(socket, :product, fresh)
      _gone -> socket
    end
  end

  defp schedule_refresh() do
    _ = Process.send_after(self(), :refresh, @refresh_every)
    :ok
  end

  @impl Phoenix.LiveView
  def handle_async(:changes, {:ok, {:ok, changes}}, socket) do
    socket
    |> assign(:changes, AsyncResult.ok(socket.assigns.changes, changes))
    |> noreply()
  end

  # No change is shown rather than a wrong one.
  def handle_async(:changes, {:ok, {:error, error}}, socket) do
    socket
    |> assign(:changes, AsyncResult.failed(socket.assigns.changes, error))
    |> noreply()
  end

  def handle_async(:changes, {:exit, reason}, socket) do
    socket
    |> assign(:changes, AsyncResult.failed(socket.assigns.changes, {:exit, reason}))
    |> noreply()
  end

  # A period since left is dropped, and the one wanted now is read, if the
  # History tab is still open.
  def handle_async(:history, {:ok, {read_for, result}}, %{assigns: assigns} = socket) do
    if read_for == {assigns.history_days, assigns.time_zone} do
      history =
        case result do
          {:ok, history} -> AsyncResult.ok(assigns.history, history)
          {:error, error} -> AsyncResult.failed(assigns.history, error)
        end

      socket
      |> assign(:history, history)
      |> noreply()
    else
      socket = assign(socket, history: nil, history_for: nil)

      if assigns.tab == :history,
        do: socket |> start_history(DateTime.truncate(DateTime.utc_now(), :second)) |> noreply(),
        else: noreply(socket)
    end
  end

  def handle_async(:history, {:exit, reason}, socket) do
    socket
    |> assign(:history, AsyncResult.failed(socket.assigns.history, {:exit, reason}))
    |> noreply()
  end

  def handle_async(:last_day, {:ok, {ids, {:ok, points}}}, socket) do
    # A result for rows that are no longer on screen is dropped.
    if ids == socket.assigns.last_day_for do
      socket
      |> assign(:last_day, points)
      |> noreply()
    else
      noreply(socket)
    end
  end

  # Not drawn as a flat line: no readings and "ClickHouse didn't answer" are
  # different facts.
  def handle_async(:last_day, {:ok, {ids, {:error, _error}}}, socket) do
    if ids == socket.assigns.last_day_for do
      socket
      |> assign(:last_day, :failed)
      |> assign(:last_day_for, nil)
      |> noreply()
    else
      noreply(socket)
    end
  end

  def handle_async(:last_day, {:exit, _reason}, socket) do
    socket
    |> assign(:last_day, :failed)
    |> assign(:last_day_for, nil)
    |> noreply()
  end

  # Outliers found for a period since left are kept up, dimmed, while the
  # period wanted now is found: one search at a time, since ClickHouse keeps
  # running a search nobody waits for, and a week of a product's readings
  # takes seconds.
  # A search cancelled because outliers were turned off has nowhere to land.
  def handle_async(:outliers, _result, %{assigns: %{found: nil}} = socket), do: noreply(socket)

  def handle_async(:outliers, {:ok, found}, %{assigns: assigns} = socket) do
    socket =
      socket
      |> assign(:found, AsyncResult.ok(assigns.found, found))
      |> assign(:found_at, DateTime.utc_now())
      |> assign(:outlier_ids, MapSet.new(found.devices, & &1.id))
      |> assign(
        :outlier_devices,
        HealthSignals.devices(assigns.current_scope, assigns.product, Enum.map(found.devices, & &1.id))
      )

    socket =
      if found.period == assigns.outliers_period do
        socket |> settle_group() |> load_group_reads()
      else
        find_outliers(socket)
      end

    socket
    |> assign_outlier_list()
    |> noreply()
  end

  # Outliers that couldn't be found leave the last ones up, or say so if
  # there were none. A period picked while the search ran is searched now.
  # Otherwise last ones found over another period put the period back to
  # theirs, in the select and the URL, and say the one picked couldn't be
  # searched, so they're never shown under a period they weren't found over.
  def handle_async(:outliers, {:exit, reason}, %{assigns: %{found: found} = assigns} = socket) do
    socket = assign(socket, :found, AsyncResult.failed(found, {:exit, reason}))
    shown = found.result && found.result.period

    cond do
      shown == assigns.outliers_period ->
        noreply(socket)

      assigns.searching_period != assigns.outliers_period ->
        socket |> find_outliers() |> noreply()

      shown ->
        picked = assigns.outliers_period |> HealthSignalsView.period_label() |> String.downcase()

        socket
        |> assign(:outliers_period, shown)
        |> put_flash(
          :error,
          "The devices couldn't be compared over the #{picked} just now. Pick it again to try once more."
        )
        |> patch_period()
        |> noreply()

      true ->
        noreply(socket)
    end
  end

  # The strips and lines are for the group, period and metrics
  # `group_reading` names. Those for a group or period since left are
  # dropped, and what's wanted now is read in their place.
  def handle_async(:group_reads, result, %{assigns: assigns} = socket) do
    socket = assign(socket, :group_reading, nil)

    if assigns.group_reading == group_wanted(assigns) do
      reads =
        case result do
          {:ok, reads} -> AsyncResult.ok(assigns.group_reads, reads)
          {:exit, reason} -> AsyncResult.failed(assigns.group_reads, {:exit, reason})
        end

      socket
      |> assign(:group_reads, reads)
      |> assign(:group_reads_for, assigns.group_reading)
      |> noreply()
    else
      socket
      |> load_group_reads()
      |> noreply()
    end
  end

  # The Overview tab: the devices by status, what drives them and the ones
  # unhealthy longest, all through the member's scope.
  defp load(%{assigns: %{tab: :overview} = assigns} = socket) do
    %{current_scope: scope, product: product} = assigns
    now = DateTime.truncate(DateTime.utc_now(), :second)
    kinds = overview_kinds(assigns)

    socket
    |> assign(:now, now)
    |> assign(:anomalies, [])
    |> assign(:total, 0)
    |> assign_signals()
    |> assign(:drivers, Overview.drivers(scope, product, kinds))
    |> assign(:longest, Overview.longest(scope, product, kinds))
    |> assign(:ranges, nil)
    |> assign(:recently_updated, [])
    |> start_changes(now)
    |> start_last_day(now)
  end

  defp load(%{assigns: %{tab: :history}} = socket) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    socket
    |> assign(:now, now)
    |> assign(:anomalies, [])
    |> assign(:total, 0)
    |> assign_signals()
    |> assign(:ranges, nil)
    |> assign(:recently_updated, [])
    |> start_history(now)
    |> start_last_day(now)
  end

  # The Flapping connections tab: the open ones and the ones that ended in
  # the last day, or a page of the ones that ended in the last 30 days.
  defp load(%{assigns: %{tab: tab} = assigns} = socket) when tab in @flapping_tabs do
    %{current_scope: scope, product: product, interface: interface} = assigns
    now = DateTime.truncate(DateTime.utc_now(), :second)

    flapping = %{
      counts: HealthDetections.counts(scope, product, interface, now),
      interfaces: HealthDetections.open_interfaces(scope, product)
    }

    flapping =
      if tab == :flapping do
        open = HealthDetections.list_open(scope, product, interface)
        recent = HealthDetections.list_ended(scope, product, interface, DateTime.add(now, -1, :day), 1, 100)

        Map.merge(flapping, %{open: open, recent: recent})
      else
        page =
          HealthDetections.list_ended(
            scope,
            product,
            interface,
            DateTime.add(now, -30, :day),
            assigns.page_number,
            assigns.page_size
          )

        Map.merge(flapping, %{open: [], recent: page})
      end

    socket
    |> assign(:now, now)
    |> assign(:anomalies, [])
    |> assign(:total, if(tab == :flapping_ended, do: flapping.counts.ended_month, else: 0))
    |> assign(:flapping, flapping)
    |> assign_signals()
    |> assign(:ranges, nil)
    |> assign(:recently_updated, [])
    |> start_last_day(now)
  end

  # The Failing updates tab: the open ones and the ones that ended in the
  # last day, or a page of the ones that ended in the last 30 days. Grouped
  # by firmware, each firmware's release stats too, for a member who sees
  # every device.
  defp load(%{assigns: %{tab: tab} = assigns} = socket) when tab in @failing_tabs do
    %{current_scope: scope, product: product, failing_target: target} = assigns
    now = DateTime.truncate(DateTime.utc_now(), :second)

    failing = %{
      counts: UpdateFailures.counts(scope, product, target, now),
      targets: UpdateFailures.open_targets(scope, product),
      firmware_groups: [],
      stats: %{}
    }

    failing =
      if tab == :failing do
        open = UpdateFailures.list_open(scope, product, target)
        recent = UpdateFailures.list_ended(scope, product, target, DateTime.add(now, -1, :day), 1, 100)
        Map.merge(failing, Map.merge(%{open: open, recent: recent}, by_firmware(assigns, open)))
      else
        page =
          UpdateFailures.list_ended(
            scope,
            product,
            target,
            DateTime.add(now, -30, :day),
            assigns.page_number,
            assigns.page_size
          )

        Map.merge(failing, %{open: [], recent: page})
      end

    socket
    |> assign(:now, now)
    |> assign(:anomalies, [])
    |> assign(:total, if(tab == :failing_ended, do: failing.counts.ended_month, else: 0))
    |> assign(
      :failing,
      Map.put(failing, :groups, UpdateFailures.deployment_groups(product, failing.open ++ failing.recent))
    )
    |> assign_signals()
    |> assign(:ranges, nil)
    |> assign(:recently_updated, [])
    |> start_last_day(now)
  end

  # The Alarms tab: the open ones and the ones that ended in the last day,
  # or a page of the ones that ended in the last 30 days.
  defp load(%{assigns: %{tab: tab} = assigns} = socket) when tab in @alarm_tabs do
    %{current_scope: scope, product: product, alarm_name: name} = assigns
    now = DateTime.truncate(DateTime.utc_now(), :second)
    month = DateTime.add(now, -30, :day)
    settings = HealthDetections.alarm_settings(product)

    alarms = %{
      settings: settings,
      counts: AlarmList.counts(scope, product, name, settings, now),
      names: AlarmList.names(scope, product, month),
      ignored: length(HealthDetections.AlarmSettings.ignore_patterns(settings))
    }

    alarms =
      if tab == :alarms do
        open = AlarmList.list_open(scope, product, name, settings)
        recent = AlarmList.list_ended(scope, product, name, DateTime.add(now, -1, :day), 1, @recent_alarms)

        Map.merge(alarms, %{open: open, recent: recent, ended: []})
      else
        page = AlarmList.list_ended(scope, product, name, month, assigns.page_number, assigns.page_size)
        Map.merge(alarms, %{open: [], recent: [], ended: page})
      end

    socket
    |> assign(:now, now)
    |> assign(:anomalies, [])
    |> assign(:total, if(tab == :alarms_ended, do: alarms.counts.ended_month, else: 0))
    |> assign(:alarms, alarms)
    |> assign_signals()
    |> assign(:ranges, nil)
    |> assign(:recently_updated, [])
    |> start_last_day(now)
  end

  # The Settings and Outliers tabs list no anomalies, but their tabs still
  # count them.
  defp load(%{assigns: %{tab: tab} = assigns} = socket) when tab in [:settings, :outliers] do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    socket
    |> assign(:now, now)
    |> assign(:anomalies, [])
    |> assign(:total, 0)
    |> assign_signals()
    |> assign(:ranges, if(assigns.anomalies?, do: Anomalies.ranges_status(assigns.product, now)))
    |> assign(:recently_updated, [])
    |> assign_thresholds()
    |> start_last_day(now)
  end

  defp load(%{assigns: assigns} = socket) do
    %{current_scope: scope, product: product, tab: tab, filters: filters} = assigns
    now = DateTime.truncate(DateTime.utc_now(), :second)

    page = Anomalies.page(scope, product, tab, query_filters(filters), assigns.page_number, assigns.page_size)
    last_page = max(ceil(page.total / assigns.page_size), 1)

    if page.entries == [] and assigns.page_number > last_page do
      # Past the last page, which dismissing the only row on it leaves you:
      # show the last page there is.
      socket
      |> assign(:page_number, last_page)
      |> load()
    else
      judging? = BasicDetector.raises_in?(product.anomalies)

      socket
      |> assign(:now, now)
      |> assign(:anomalies, page.entries)
      |> assign(:total, page.total)
      |> assign_signals()
      |> assign(:facets, Anomalies.facets(scope, product, tab, query_filters(filters)))
      |> assign(:versions, Anomalies.firmware_versions(product, page.entries))
      |> assign(:reset_versions, Anomalies.reset_versions(page.entries))
      |> assign(:ranges, Anomalies.ranges_status(product, now))
      |> assign(
        :recently_updated,
        if(judging? and tab == :open, do: Anomalies.recently_updated(scope, product, now), else: [])
      )
      |> start_last_day(now)
    end
  end

  # The devices by status, for the summary over every tab, the anomalies,
  # flapping connections and failing updates counted on the tabs and
  # settings, and which devices have an anomaly open, which the Outliers tab
  # marks.
  defp assign_signals(%{assigns: %{current_scope: scope, product: product}} = socket) do
    since = DateTime.add(DateTime.truncate(DateTime.utc_now(), :second), -@recent_days, :day)

    # A device has at most one open, so the count is the set's size.
    flapping_count =
      if socket.assigns.flapping?,
        do: MapSet.size(HealthDetections.open_device_ids(scope, product)),
        else: 0

    socket
    |> assign(:status_counts, Overview.counts(scope, product, overview_kinds(socket.assigns)))
    |> assign(:counts, Anomalies.page_counts(scope, product, since))
    |> assign(:anomaly_since, Anomalies.open_since_by_device(scope, product))
    |> assign(:flapping_count, flapping_count)
    |> assign(:update_failure_count, UpdateFailures.open_count(scope, product))
    |> assign(:alarm_count, AlarmList.open_count(scope, product))
  end

  # The open ones split by firmware, when the tab is grouped, with each
  # firmware's release stats for a member who sees every device.
  defp by_firmware(%{failing_grouped?: true, current_scope: scope, product: product}, open) do
    firmware_groups = FailingView.by_firmware(open)

    stats =
      if Scope.devices_limited?(scope) do
        %{}
      else
        pairs = for %{target: %{uuid: uuid}, deployment_id: id} <- firmware_groups, is_integer(id), do: {uuid, id}
        UpdateFailures.release_stats(product, pairs)
      end

    %{firmware_groups: firmware_groups, stats: stats}
  end

  defp by_firmware(_assigns, _open), do: %{}

  # The Failing updates tab's firmware, whether it's grouped by firmware,
  # and a card's last-failure choice, from the URL.
  defp assign_failing_params(socket, params, tab) do
    failing? = tab in @failing_tabs

    socket
    |> assign(:failing_target, if(failing?, do: uuid_param(params["firmware"])))
    |> assign(:failing_grouped?, failing? and params["group"] == "firmware")
    |> assign(:failing_last, if(failing? and params["group"] == "firmware", do: last_param(params["last"])))
  end

  defp uuid_param(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp uuid_param(_value), do: nil

  # "<firmware uuid>:<last_key>", a card's last-failure chip.
  defp last_param(value) when is_binary(value) do
    with [uuid, key] when key != "" <- String.split(value, ":", parts: 2),
         uuid when is_binary(uuid) <- uuid_param(uuid) do
      {uuid, key}
    else
      _other -> nil
    end
  end

  defp last_param(_value), do: nil

  # The kinds of detection the member may see on the Overview tab:
  # thresholds, failing updates and alarms always, flapping connections
  # where they're looked for, anomalies where they're visible and outliers
  # where they're shown.
  defp overview_kinds(assigns) do
    Enum.concat([
      [:threshold],
      if(assigns.flapping?, do: [:flapping], else: []),
      [:update_failure],
      if(assigns.anomalies?, do: [:anomaly], else: []),
      if(assigns.outliers?, do: [:outlier], else: []),
      [:alarm]
    ])
  end

  # The History tab has a card for each detector but alarms, which the
  # device raises itself.
  defp history_kinds(assigns), do: overview_kinds(assigns) -- [:alarm]

  ## Overview and History

  # The change since yesterday, for a member who sees every device. Its
  # last answer stays up while the next is read.
  defp start_changes(%{assigns: %{history?: true} = assigns} = socket, now) do
    if connected?(socket) and not fresh?(assigns.changes_at, now) and not loading?(assigns.changes) do
      product = assigns.product

      socket
      |> assign(:changes, loading(assigns.changes))
      |> assign(:changes_at, now)
      |> start_async(:changes, fn -> History.changes(product, DateTime.add(now, -1, :day), now) end)
    else
      socket
    end
  end

  defp start_changes(socket, _now), do: socket

  # The History tab's figures for its period, read in one task. A period
  # picked while one is read is read once that one ends, and until then the
  # tab shows it loading rather than the other period's figures.
  defp start_history(%{assigns: assigns} = socket, now) do
    wanted = {assigns.history_days, assigns.time_zone}

    cond do
      not connected?(socket) ->
        assign(socket, :history, AsyncResult.loading())

      loading?(assigns.history) ->
        if assigns.history_for == wanted, do: socket, else: assign(socket, :history, AsyncResult.loading())

      assigns.history_for == wanted and fresh?(assigns.history_at, now) ->
        socket

      true ->
        %{product: product, history_days: days, time_zone: time_zone} = assigns
        kinds = history_kinds(assigns)

        socket
        |> assign(
          :history,
          if(assigns.history_for == wanted, do: loading(assigns.history), else: AsyncResult.loading())
        )
        |> assign(:history_for, wanted)
        |> assign(:history_at, now)
        |> start_async(:history, fn -> {wanted, read_history(product, kinds, days, time_zone, now)} end)
    end
  end

  defp read_history(product, kinds, days, time_zone, now) do
    with {:ok, statuses} <- History.statuses(product, days, time_zone, now) do
      {_dates, since} = History.days(days, time_zone, now)

      {:ok,
       %{
         statuses: statuses,
         detections: History.detections(product, kinds, days, time_zone, now),
         release: History.release(product, since)
       }}
    end
  end

  defp loading(%AsyncResult{} = result), do: AsyncResult.loading(result)
  defp loading(_none), do: AsyncResult.loading()

  defp loading?(%AsyncResult{loading: loading}), do: not is_nil(loading)
  defp loading?(_none), do: false

  defp fresh?(nil, _now), do: false
  defp fresh?(at, now), do: DateTime.diff(now, at) < @history_fresh_for

  ## Outliers

  defp find_outliers(%{assigns: %{outliers?: false}} = socket), do: socket

  # The dead render shows where they'll go.
  defp find_outliers(socket) do
    found = socket.assigns.found

    cond do
      not connected?(socket) ->
        assign(socket, :found, AsyncResult.loading())

      searching?(found) ->
        socket

      true ->
        product = socket.assigns.product
        period = socket.assigns.outliers_period

        socket
        |> assign(:found, if(found, do: AsyncResult.loading(found), else: AsyncResult.loading()))
        |> assign(:searching_period, period)
        |> start_async(:outliers, fn -> Outliers.find(product, period) end)
    end
  end

  defp searching?(%AsyncResult{loading: loading}), do: not is_nil(loading)
  defp searching?(_found), do: false

  # The Outliers tab's period and group, from its URL. A search under way
  # finds the period wanted once it ends.
  defp follow_outlier_params(%{assigns: %{outliers?: true}} = socket, params, :outliers) do
    socket = assign(socket, :outliers_period, period_param(params))

    socket =
      case socket.assigns.found do
        %AsyncResult{result: %{period: period}} when period == socket.assigns.outliers_period -> socket
        _other -> find_outliers(socket)
      end

    socket =
      case group_param(params) do
        nil -> socket
        group -> pick_group(socket, group)
      end

    read_group_if_unread(socket)
  end

  defp follow_outlier_params(socket, _params, _tab), do: socket

  # Outliers found while another tab was open had their group's strips and
  # lines left unread, so entering the Outliers tab reads them, unless
  # they're already read for the group, period and metrics it shows.
  defp read_group_if_unread(%{assigns: assigns} = socket) do
    case group_wanted(assigns) do
      nil -> socket
      wanted when wanted == assigns.group_reads_for -> socket
      _wanted -> load_group_reads(socket)
    end
  end

  # Only a group that was compared can be picked, so its strips have
  # something to show. Before the outliers are found any can be asked for,
  # and one that wasn't compared is passed over once they are.
  defp pick_group(%{assigns: %{outlier_group: group}} = socket, group), do: socket

  defp pick_group(%{assigns: %{found: %AsyncResult{result: %{} = found}}} = socket, group) do
    if OutliersView.compared?(found, group) do
      socket
      |> assign(:outlier_group, group)
      |> assign(:group_reads, AsyncResult.loading())
      |> load_group_reads()
    else
      socket
    end
  end

  defp pick_group(socket, group), do: assign(socket, :outlier_group, group)

  # The group asked for if it was compared, else the one with the most
  # outliers. A different group's strips start empty, rather than show the
  # last group's devices under it until its own arrive.
  defp settle_group(%{assigns: %{found: %AsyncResult{result: found}, outlier_group: group}} = socket) do
    settled = if OutliersView.compared?(found, group), do: group, else: OutliersView.default_group(found)

    if settled == group do
      socket
    else
      socket
      |> assign(:outlier_group, settled)
      |> assign(:group_reads, AsyncResult.loading())
    end
  end

  # Only the Outliers tab draws the strips and lines, so no other tab reads
  # them: ClickHouse would spend seconds on reads nobody sees.
  defp load_group_reads(%{assigns: %{tab: tab}} = socket) when tab != :outliers, do: socket

  # One read at a time: a newer one doesn't stop ClickHouse running the one
  # before. A group picked while one runs waits for it, and then whichever
  # group is picked by then is read.
  defp load_group_reads(%{assigns: %{group_reading: {_group, _period, _keys, _pairs}}} = socket),
    do: update(socket, :group_reads, &AsyncResult.loading/1)

  defp load_group_reads(socket) do
    case group_wanted(socket.assigns) do
      nil ->
        socket

      {group, period, keys, pairs} = wanted ->
        product = socket.assigns.product

        socket
        |> assign(:group_reading, wanted)
        |> update(:group_reads, &AsyncResult.loading/1)
        |> start_async(:group_reads, fn ->
          %{
            period: period,
            spread: Outliers.spread(product, group, period, keys),
            lines: Outliers.lines(product, group, pairs, period)
          }
        end)
    end
  end

  # The group, period and metrics the strips draw, and each of the group's
  # outliers with the metric its row draws: its furthest. Nil until outliers
  # have been found.
  defp group_wanted(%{found: %AsyncResult{result: %{} = found}, outlier_group: group}) when not is_nil(group) do
    pairs = for device <- HealthSignalsView.group_outliers(found, group), do: {device.id, hd(device.metrics).key}

    {group, found.period, OutliersView.strip_keys(found, group), pairs}
  end

  defp group_wanted(_assigns), do: nil

  # The Outliers tab's rows (the group's outliers, filtered) and its metric
  # control's choices (All, then each family, with how many of the group's
  # outliers are out on it), worked out once whenever the outliers found,
  # the group or the filters change, rather than on every render.
  defp assign_outlier_list(%{assigns: assigns} = socket) do
    outliers = assigns.found |> found_result() |> HealthSignalsView.group_outliers(assigns.outlier_group)
    counts = HealthSignalsView.family_counts(outliers)

    options =
      [{"all", "All", length(outliers)}] ++
        for family <- Outliers.families(),
            family != "other" or Map.has_key?(counts, family),
            do: {family, OutliersView.family_label(family), Map.get(counts, family, 0)}

    socket
    |> assign(:outlier_rows, HealthSignalsView.filter_outliers(outliers, assigns.outlier_filters))
    |> assign(:outlier_metric_options, options)
  end

  defp found_result(%AsyncResult{result: result}), do: result
  defp found_result(_found), do: nil

  defp start_last_day(%{assigns: %{tab: :open, anomalies: [_ | _] = anomalies}} = socket, now) do
    ids = Enum.map(anomalies, & &1.id)

    if fresh_last_day?(socket.assigns, ids, now) do
      socket
    else
      product = socket.assigns.product

      socket
      |> assign(:last_day, if(socket.assigns.last_day_for == ids, do: socket.assigns.last_day, else: :loading))
      |> assign(:last_day_for, ids)
      |> assign(:last_day_at, now)
      |> start_async(:last_day, fn -> {ids, Anomalies.last_day(product, anomalies, now)} end)
    end
  end

  defp start_last_day(socket, _now) do
    socket
    |> assign(:last_day, %{})
    |> assign(:last_day_for, nil)
  end

  defp fresh_last_day?(%{last_day_for: ids, last_day: last_day} = assigns, ids, now) when is_map(last_day) do
    DateTime.diff(now, assigns.last_day_at) < @last_day_fresh_for
  end

  defp fresh_last_day?(_assigns, _ids, _now), do: false

  # The Anomalies tab's filters, empty on the others.
  defp parse_filters(_params, tab) when tab not in [:open, :ended],
    do: %{metric: nil, stage: nil, ending: nil, firmware: "", search: ""}

  defp parse_filters(params, tab) do
    %{
      metric: one_of(params["metric"], Enum.map(Anomalies.metric_families(), &elem(&1, 0)) ++ ["other"]),
      stage: if(tab == :open, do: atom_param(params["stage"], Anomaly.stages())),
      ending: if(tab == :ended, do: atom_param(params["ending"], Anomaly.end_reasons())),
      firmware: params |> Map.get("firmware", "") |> to_string() |> String.trim(),
      search: params |> Map.get("search", "") |> to_string() |> String.trim()
    }
  end

  defp parse_outlier_filters(params, :outliers) do
    %{
      metric: one_of(params["metric"], Outliers.families()),
      search: params |> Map.get("search", "") |> to_string() |> String.trim()
    }
  end

  defp parse_outlier_filters(_params, _tab), do: %{metric: nil, search: ""}

  defp days_param(params) do
    case Integer.parse(to_string(params["days"])) do
      {days, ""} -> if(days in History.periods(), do: days, else: History.default_period())
      _ -> History.default_period()
    end
  end

  defp period_param(params) do
    if params["period"] in Outliers.periods(), do: params["period"], else: Outliers.default_period()
  end

  # A device's Health tab links to its own group, as `firmware` and `ram`.
  defp group_param(%{"firmware" => firmware_uuid, "ram" => ram}) when is_binary(firmware_uuid) and is_binary(ram) do
    case Integer.parse(ram) do
      {ram_mb, ""} -> {firmware_uuid, ram_mb}
      _ -> nil
    end
  end

  defp group_param(_params), do: nil

  defp query_filters(filters), do: filters |> Enum.reject(fn {_key, value} -> value in [nil, ""] end) |> Map.new()

  defp one_of(value, allowed), do: if(value in allowed, do: value)

  # An alarm name to narrow the Alarms tab to, or nil for every one. Its
  # length is counted in code points, as `NervesHub.Devices.Alarms` counts it.
  defp alarm_name_param(name) when is_binary(name) and name != "" do
    if String.valid?(name) and length(String.to_charlist(name)) <= @alarm_name_max, do: name
  end

  defp alarm_name_param(_name), do: nil

  defp atom_param(value, allowed), do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp integer_param(params, key, default) do
    case Integer.parse(to_string(Map.get(params, key, ""))) do
      {value, ""} when value > 0 -> value
      _ -> default
    end
  end

  defp page_size_param(params) do
    size = integer_param(params, "page_size", 25)
    if size in @page_sizes, do: size, else: 25
  end

  defp filtering?(filters), do: Enum.any?(filters, fn {_key, value} -> value not in [nil, ""] end)

  defp patch_to(%{assigns: assigns} = socket, overrides) do
    push_patch(socket, to: list_path(assigns, Map.merge(current_params(assigns), overrides)))
  end

  # The URL of the Outliers tab, with the period it shows, when it's open.
  defp patch_period(%{assigns: %{tab: :outliers}} = socket), do: patch_to(socket, %{})
  defp patch_period(socket), do: socket

  @doc false
  def devices_path(assigns, filters) do
    scope = assigns.current_scope
    ~p"/org/#{scope.org}/#{scope.product}/devices?#{filters}"
  end

  @doc false
  # Each History card's link, and Settings'.
  def history_paths(assigns) do
    %{
      threshold: devices_path(assigns, %{"health_status" => "unhealthy,warning"}),
      flapping: tab_path(assigns, :flapping),
      update_failure: tab_path(assigns, :failing),
      anomaly: tab_path(assigns, :open),
      outlier: tab_path(assigns, :outliers),
      settings: settings_path(assigns, :health_status)
    }
  end

  @doc false
  def settings_path(assigns, section),
    do: list_path(assigns, %{"tab" => "settings", "section" => Atom.to_string(section)})

  @doc false
  # A health profile under Thresholds; nil for Default.
  def threshold_path(assigns, profile_id),
    do: list_path(assigns, %{"tab" => "settings", "section" => "thresholds", "profile" => to_param(profile_id)})

  @doc false
  def list_path(assigns, params) do
    scope = assigns.current_scope
    ~p"/org/#{scope.org}/#{scope.product}/health?#{compact(params)}"
  end

  # The URL of the page as it is, with `overrides`, back on its first page.
  defp path_with(assigns, overrides) do
    list_path(assigns, assigns |> current_params() |> Map.put("page", "1") |> Map.merge(overrides))
  end

  # A tab's URL: its own filters don't carry over, but the Outliers and
  # History tabs keep their period, so coming back to one doesn't read it
  # again.
  defp tab_path(assigns, :settings), do: list_path(assigns, %{"tab" => "settings"})
  defp tab_path(assigns, :overview), do: list_path(assigns, %{"tab" => "overview"})

  defp tab_path(assigns, :history),
    do: list_path(assigns, %{"tab" => "history", "days" => Integer.to_string(assigns.history_days)})

  defp tab_path(assigns, tab) when tab in @flapping_tabs do
    list_path(assigns, %{
      "tab" => Atom.to_string(tab),
      "interface" => assigns[:interface],
      "page_size" => to_string(assigns.page_size)
    })
  end

  defp tab_path(assigns, tab) when tab in @failing_tabs do
    list_path(assigns, %{
      "tab" => Atom.to_string(tab),
      "firmware" => assigns[:failing_target],
      "group" => if(tab == :failing and assigns[:failing_grouped?], do: "firmware"),
      "page_size" => to_string(assigns.page_size)
    })
  end

  defp tab_path(assigns, tab) when tab in @alarm_tabs do
    list_path(assigns, %{
      "tab" => Atom.to_string(tab),
      "alarm" => assigns[:alarm_name],
      "group" => if(tab == :alarms and assigns[:alarm_grouped?], do: "alarm"),
      "page_size" => to_string(assigns.page_size)
    })
  end

  defp tab_path(assigns, :outliers), do: list_path(assigns, %{"tab" => "outliers", "period" => assigns.outliers_period})

  defp tab_path(assigns, tab) do
    list_path(assigns, %{"tab" => Atom.to_string(tab), "page_size" => to_string(assigns.page_size)})
  end

  defp current_params(%{tab: :outliers, outlier_filters: filters} = assigns) do
    {firmware_uuid, ram_mb} = assigns.outlier_group || {nil, nil}

    %{
      "tab" => "outliers",
      "metric" => filters.metric,
      "period" => assigns.outliers_period,
      "firmware" => firmware_uuid,
      "ram" => ram_mb && Integer.to_string(ram_mb),
      "search" => filters.search
    }
  end

  defp current_params(%{tab: :overview}), do: %{"tab" => "overview"}

  defp current_params(%{tab: :history} = assigns),
    do: %{"tab" => "history", "days" => Integer.to_string(assigns.history_days)}

  defp current_params(%{tab: :settings} = assigns) do
    %{"tab" => "settings", "section" => to_param(assigns.settings_section), "profile" => assigns.threshold_profile_id}
  end

  defp current_params(%{tab: tab} = assigns) when tab in @flapping_tabs do
    %{
      "tab" => Atom.to_string(tab),
      "interface" => assigns.interface,
      "page" => to_string(assigns.page_number),
      "page_size" => to_string(assigns.page_size)
    }
  end

  defp current_params(%{tab: tab} = assigns) when tab in @failing_tabs do
    %{
      "tab" => Atom.to_string(tab),
      "firmware" => assigns.failing_target,
      "group" => if(assigns.failing_grouped?, do: "firmware"),
      "last" => with({uuid, key} <- assigns.failing_last, do: "#{uuid}:#{key}"),
      "page" => to_string(assigns.page_number),
      "page_size" => to_string(assigns.page_size)
    }
  end

  defp current_params(%{tab: tab} = assigns) when tab in @alarm_tabs do
    %{
      "tab" => Atom.to_string(tab),
      "alarm" => assigns.alarm_name,
      "group" => if(assigns.alarm_grouped?, do: "alarm"),
      "page" => to_string(assigns.page_number),
      "page_size" => to_string(assigns.page_size)
    }
  end

  defp current_params(%{filters: filters} = assigns) do
    %{
      "tab" => Atom.to_string(assigns.tab),
      "metric" => filters.metric,
      "stage" => to_param(filters.stage),
      "ending" => to_param(filters.ending),
      "firmware" => filters.firmware,
      "search" => filters.search,
      "page" => to_string(assigns.page_number),
      "page_size" => to_string(assigns.page_size)
    }
  end

  defp to_param(nil), do: nil
  defp to_param(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp to_param(value), do: to_string(value)

  defp compact(params) do
    params
    |> Enum.reject(fn {key, value} ->
      value in [nil, ""] or
        {key, value} in [
          {"tab", "overview"},
          {"page", "1"},
          {"page_size", "25"},
          {"period", Outliers.default_period()},
          {"days", Integer.to_string(History.default_period())}
        ]
    end)
    |> Map.new()
  end

  ## What the template shows

  @doc false
  def pager(assigns) do
    %{
      current_page: assigns.page_number,
      page_size: assigns.page_size,
      total_count: assigns.total,
      total_pages: ceil(assigns.total / assigns.page_size)
    }
  end

  @doc false
  def metric_options(facets) do
    families = [{"all", "All metrics"} | Anomalies.metric_families()]
    other = Map.get(facets.metrics, "other", 0)

    families
    |> Enum.map(fn {family, label} -> {family, label, Map.get(facets.metrics, family, 0)} end)
    |> then(&if(other > 0, do: &1 ++ [{"other", "Other", other}], else: &1))
  end

  @doc false
  def stage_options(), do: [{"Any stage", ""}, {"Confirmed", "confirmed"}, {"Suspected", "suspected"}]

  @doc false
  def ending_options() do
    [
      {"Any ending", ""},
      {"Back in range", "recovered"},
      {"Reset by an update", "reset"},
      {"Went offline", "offline"},
      {"Dismissed", "dismissed"},
      {"Switched off", "switched_off"},
      {"Moved", "moved"}
    ]
  end

  @doc false
  def firmware_options(versions, selected) do
    versions = if selected != "" and selected not in versions, do: [selected | versions], else: versions
    [{"Any firmware", ""} | Enum.map(versions, &{&1, &1})]
  end

  attr(:id, :string, required: true)
  attr(:look, :atom, required: true, values: [:link, :button])
  attr(:platforms, :list, required: true)
  attr(:profile_count, :integer, required: true)
  attr(:resets, :integer, required: true)

  # A health profile is for a platform the product's firmware reports, picked
  # from those without one. With none left it stays, disabled, saying why.
  # A link under Thresholds in the Settings list, a button over the editor
  # where the list is too narrow for profiles.
  defp add_platform_profile(assigns) do
    ~H"""
    <form id={@id} phx-change="create-platform-profile">
      <%= if @platforms != [] do %>
        <label class={[
          "relative flex cursor-pointer items-center",
          if(@look == :link,
            do: "gap-1.5 py-1.5 pr-2.5 pl-6.5 text-xs/4 font-medium text-primary hover:text-primary-hover",
            else: "h-9 justify-center gap-2 rounded border border-line-control bg-surface-raised text-ui font-medium text-content-strong hover:bg-surface-muted"
          )
        ]}>
          <span class={["lucide-plus", if(@look == :link, do: "size-3", else: "size-3.5")]} aria-hidden="true"></span>
          Add a platform profile <%!-- A new id puts the select back when the server refuses a pick. --%>
          <select
            id={"#{@id}-platform-#{@resets}"}
            name="platform"
            aria-label="Add a platform profile"
            class="absolute inset-0 cursor-pointer opacity-0"
          >
            <option value="">Choose a platform</option>
            {Phoenix.HTML.Form.options_for_select(@platforms, nil)}
          </select>
        </label>
      <% else %>
        <span
          title={
            if @profile_count > 1,
              do: "Every platform in this product's firmware has a profile.",
              else: "No firmware uploaded to this product reports a platform yet."
          }
          class={[
            "flex cursor-not-allowed items-center text-content-faint",
            if(@look == :link,
              do: "gap-1.5 py-1.5 pr-2.5 pl-6.5 text-xs/4 font-medium",
              else: "h-9 justify-center gap-2 rounded border border-line-default text-ui font-medium"
            )
          ]}
        >
          <span class={["lucide-plus", if(@look == :link, do: "size-3", else: "size-3.5")]} aria-hidden="true"></span> Add a platform profile
        </span>
      <% end %>
    </form>
    """
  end

  attr(:id, :string, required: true)
  attr(:ranges, :any, required: true, doc: "from `Anomalies.ranges_status/2`")
  attr(:time_zone, :string, required: true)
  attr(:class, :any, default: nil)

  @doc false
  # How far the usual ranges have got with the metrics watched now.
  def ranges_line(%{ranges: :working} = assigns) do
    ~H"""
    <p id={@id} class={["flex items-center gap-2 text-xs text-content-body", @class]}>
      <span class="size-3 shrink-0 animate-spin rounded-full border-2 border-line-default border-t-primary" aria-hidden="true"></span> Working out usual ranges with the new settings
    </p>
    """
  end

  def ranges_line(%{ranges: :not_yet} = assigns) do
    ~H"""
    <p id={@id} class={["truncate text-xs text-content-muted", @class]}>Usual ranges not worked out yet</p>
    """
  end

  def ranges_line(%{ranges: {:updated, at}} = assigns) do
    assigns = assign(assigns, :at, at)

    ~H"""
    <p id={@id} class={["truncate text-xs text-content-muted", @class]}>Usual ranges updated {at_text(@at, @time_zone)} with these settings</p>
    """
  end

  def ranges_line(assigns) do
    ~H"""
    """
  end

  defp at_text(at, time_zone) do
    time = to_local_string(at, time_zone, :time, false)

    case day_label(at, time_zone) do
      "Today" -> "today at #{time}"
      "Yesterday" -> "yesterday at #{time}"
      day -> "#{day} at #{time}"
    end
  end

  @doc false
  # How many devices are outliers, once they've been found.
  def outlier_count(%AsyncResult{result: %{devices: devices}}), do: length(devices)
  def outlier_count(_found), do: nil

  @doc false
  # A row's line: its hours once read over the period its row shows, else
  # whether they're on the way. Lines read over another period would be
  # stretched across this one, so the row waits for its own.
  def outlier_line(%AsyncResult{ok?: true, result: %{period: period, lines: lines}}, period, outlier) do
    Map.get(lines, {outlier.id, hd(outlier.metrics).key}, [])
  end

  def outlier_line(%AsyncResult{failed: failed, loading: nil}, _period, _outlier) when not is_nil(failed), do: :failed
  def outlier_line(_reads, _period, _outlier), do: :loading

  @doc false
  # The Outliers tab with `group` picked, its other filters kept.
  def group_path(assigns, group) do
    list_path(
      assigns,
      Map.merge(current_params(assigns), %{"firmware" => group.firmware_uuid, "ram" => Integer.to_string(group.ram_mb)})
    )
  end

  @doc false
  def outlier_health_path(scope, identifier), do: ~p"/org/#{scope.org}/#{scope.product}/devices/#{identifier}/health"

  @doc false
  def not_judged_text([{version, count} | rest]) do
    others = Enum.map_join(rest, fn {version, count} -> " and #{delimited(count)} to #{version}" end)
    "#{count_noun(count, "device", "devices")} updated to #{version}#{others} in the last day."
  end

  ## Rows

  attr(:anomaly, Anomaly, required: true)
  attr(:versions, :map, required: true)
  attr(:last_day, :any, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)
  attr(:outlier, :boolean, default: false, doc: "whether the device is unlike its peers too")

  def open_row(assigns) do
    ~H"""
    <div
      id={"anomaly-#{@anomaly.id}"}
      role="row"
      class={[
        "group/row relative flex h-14 items-center gap-4 border-b border-line-subtle px-6 hover:bg-surface-muted",
        "@max-4xl:mx-4 @max-4xl:mb-2 @max-4xl:h-auto @max-4xl:flex-wrap @max-4xl:gap-x-3 @max-4xl:gap-y-2 @max-4xl:rounded-card @max-4xl:border @max-4xl:border-line-default @max-4xl:bg-surface-raised @max-4xl:p-3"
      ]}
    >
      <.device_cell device={@anomaly.device} now={@now} current_scope={@current_scope} />

      <div role="cell" class="flex min-w-0 flex-1 flex-col gap-0.75 @max-4xl:order-1 @max-4xl:basis-full">
        <span class="flex items-center gap-2">
          <span class="text-ui/4 font-medium text-content-strong">{Anomalies.metric_name(@anomaly.key)}</span>
          <HealthSignalsView.also_chip :if={@outlier} signal={:outlier} />
        </span>
        <span class="truncate text-xs text-content-body">{now_text(@anomaly)}, usually {usual(@anomaly)}</span>
      </div>

      <div role="cell" class="flex w-23 shrink-0 @max-4xl:w-auto">
        <.stage_pill stage={@anomaly.stage} />
      </div>

      <div role="cell" class="flex w-32 shrink-0 flex-col gap-0.75 text-xs @max-4xl:order-2 @max-4xl:w-auto @max-4xl:flex-row @max-4xl:gap-1">
        <span class="text-content-body">{started(@anomaly.started_at, @time_zone)}</span>
        <span class="text-content-muted"><span class="@4xl:hidden">· </span>{Anomalies.format_duration(DateTime.diff(@now, @anomaly.started_at))}</span>
      </div>

      <div
        role="cell"
        class={[
          "w-18 shrink-0 truncate font-mono text-xs text-content-body @max-4xl:order-2 @max-4xl:w-auto",
          !Map.has_key?(@versions, @anomaly.firmware_uuid) && "@max-4xl:hidden"
        ]}
      >
        <span class="font-sans text-content-muted @4xl:hidden">on </span>{Map.get(@versions, @anomaly.firmware_uuid, "—")}
      </div>

      <div role="cell" class="w-33 shrink-0 @max-5xl:hidden">
        <%= case @last_day do %>
          <% :loading -> %>
            <span class="block h-1.5 w-32 animate-pulse rounded-full bg-line-subtle" aria-label="Loading"></span>
          <% :failed -> %>
            <span class="text-content-faint" title="Couldn’t load this right now">—</span>
          <% points -> %>
            <.sparkline anomaly={@anomaly} points={Map.get(points, {@anomaly.device_id, @anomaly.key}, [])} now={@now} />
        <% end %>
      </div>

      <div role="cell" class="relative z-10 w-7 shrink-0 @max-4xl:-my-1 @max-4xl:-mr-1">
        <button
          type="button"
          id={"anomaly-#{@anomaly.id}-menu-toggle"}
          phx-click={toggle_menu(@anomaly.id)}
          aria-haspopup="menu"
          aria-label={"Actions for the #{Anomalies.metric_name(@anomaly.key)} anomaly on #{@anomaly.device.identifier}"}
          aria-expanded="false"
          class="flex size-7 items-center justify-center rounded text-content-muted hover:cursor-pointer hover:bg-surface-muted hover:text-content-strong aria-expanded:bg-surface-muted aria-expanded:text-content-strong"
        >
          <span class="lucide-ellipsis size-4" aria-hidden="true"></span>
        </button>
        <div id={"anomaly-#{@anomaly.id}-menu"} class="hidden" phx-click-away={hide_menu(@anomaly.id)} phx-window-keydown={hide_menu(@anomaly.id)} phx-key="escape">
          <div role="menu" class="absolute top-8 right-0 z-30 flex w-56 flex-col rounded-md border border-line-default bg-surface-overlay p-1 shadow-overlay">
            <.link
              role="menuitem"
              navigate={health_path(@current_scope, @anomaly.device)}
              class="flex h-8 items-center gap-2 rounded px-2 text-ui/4 text-content-body hover:bg-surface-muted"
            >
              <span class="lucide-activity size-3.5 text-content-muted" aria-hidden="true"></span> Open the device’s health
            </.link>
            <%= if authorized?(:"anomaly:dismiss", @current_scope) do %>
              <button
                :for={{feedback, label, icon} <- [{"expected", "Expected change", "lucide-check"}, {"not_a_problem", "Not a problem", "lucide-x"}]}
                type="button"
                role="menuitem"
                phx-click={hide_menu(@anomaly.id) |> JS.push("dismiss-open", value: %{id: @anomaly.id, feedback: feedback})}
                class="flex h-8 items-center gap-2 rounded px-2 text-left text-ui/4 text-content-body hover:cursor-pointer hover:bg-surface-muted"
              >
                <span class={[icon, "size-3.5 text-content-muted"]} aria-hidden="true"></span> {label}…
              </button>
            <% end %>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # The column headers over `ended_row/1`, whose cells' widths they share.
  def ended_header(assigns) do
    ~H"""
    <div
      role="row"
      class="flex h-9 shrink-0 items-center gap-4 border-b border-line-default bg-surface-muted px-6 text-label text-content-muted uppercase @max-4xl:hidden"
    >
      <span role="columnheader" class="w-49 shrink-0">Device</span>
      <span role="columnheader" class="min-w-0 flex-1">Change</span>
      <span role="columnheader" class="w-70 shrink-0 @max-6xl:w-56">How it ended</span>
      <span role="columnheader" class="w-36 shrink-0 @max-6xl:hidden">Lasted</span>
      <span role="columnheader" class="w-50 shrink-0">Feedback</span>
    </div>
    """
  end

  attr(:anomaly, Anomaly, required: true)
  attr(:reset_versions, :map, required: true)
  attr(:now, DateTime, required: true)
  attr(:time_zone, :string, required: true)
  attr(:current_scope, :any, required: true)

  def ended_row(assigns) do
    ~H"""
    <div
      id={"anomaly-#{@anomaly.id}"}
      role="row"
      class={[
        "flex h-14 items-center gap-4 border-b border-line-subtle px-6",
        "@max-4xl:mx-4 @max-4xl:mb-2 @max-4xl:h-auto @max-4xl:flex-wrap @max-4xl:gap-x-3 @max-4xl:gap-y-2 @max-4xl:rounded-card @max-4xl:border @max-4xl:border-line-default @max-4xl:bg-surface-raised @max-4xl:p-3"
      ]}
    >
      <.device_cell device={@anomaly.device} now={@now} current_scope={@current_scope} />

      <div role="cell" class="flex min-w-0 flex-1 flex-col gap-0.75 @max-4xl:basis-full">
        <span class="text-ui/4 font-medium text-content-strong">{Anomalies.metric_name(@anomaly.key)}</span>
        <span class="truncate text-xs text-content-body">
          {Anomalies.format_value(@anomaly.key, @anomaly.peak)} at its {if @anomaly.direction == :down, do: "lowest", else: "peak"}, usually {usual(@anomaly)}
        </span>
      </div>

      <div role="cell" class="flex w-70 shrink-0 items-start gap-2 @max-6xl:w-56 @max-4xl:w-auto @max-4xl:basis-full">
        <% {icon, color, title, detail} = ending(@anomaly, @reset_versions) %>
        <span class="flex pt-px"><span class={[icon, "size-3.75", color]} aria-hidden="true"></span></span>
        <span class="flex min-w-0 flex-col gap-0.75">
          <span class="text-xs font-medium text-content-strong">{title}</span>
          <span :if={detail} class="truncate text-xs text-content-muted" title={detail}>{detail}</span>
        </span>
      </div>

      <div role="cell" class="flex w-36 shrink-0 flex-col gap-0.75 text-xs whitespace-nowrap @max-6xl:hidden @max-4xl:flex @max-4xl:w-auto @max-4xl:flex-row @max-4xl:gap-1">
        <span class="text-content-body">{Anomalies.format_duration(DateTime.diff(@anomaly.ended_at, @anomaly.started_at))}</span>
        <span class="text-content-muted">
          <span class="@4xl:hidden">· </span>ended {to_local_string(@anomaly.ended_at, @time_zone, :short_datetime, false)}
        </span>
      </div>

      <div role="cell" class="flex w-50 shrink-0 items-center gap-1.5 @max-4xl:w-auto @max-4xl:basis-full">
        <.feedback anomaly={@anomaly} current_scope={@current_scope} />
      </div>
    </div>
    """
  end

  attr(:device, Device, required: true)
  attr(:now, DateTime, required: true)
  attr(:current_scope, :any, required: true)

  defp device_cell(assigns) do
    ~H"""
    <div role="cell" class="flex w-49 shrink-0 items-center gap-1.25 @max-4xl:w-auto @max-4xl:min-w-0 @max-4xl:flex-1">
      <DeviceSleep.status_mark status={DeviceSleep.list_status(@device.latest_connection, @now)} connection={@device.latest_connection} />
      <.link navigate={health_path(@current_scope, @device)} class="min-w-0 truncate font-mono text-ui/4 text-content-strong hover:underline">
        {@device.identifier}
      </.link>
    </div>
    """
  end

  attr(:stage, :atom, required: true)

  defp stage_pill(%{stage: :confirmed} = assigns) do
    ~H"""
    <span class="flex h-5 shrink-0 items-center rounded-full bg-anomaly-strong px-1.75 text-xs font-medium text-white">Confirmed</span>
    """
  end

  defp stage_pill(assigns) do
    ~H"""
    <span class="flex h-5 shrink-0 items-center rounded-full border border-anomaly-line bg-surface-raised px-1.75 text-xs font-medium text-anomaly-content">
      Suspected
    </span>
    """
  end

  attr(:anomaly, Anomaly, required: true)
  attr(:current_scope, :any, required: true)

  # What a person said of it: the answer they gave when dismissing it, or
  # whether it was useful, and who said so. With nothing said yet, the two
  # buttons that say it, for a member who may.
  defp feedback(%{anomaly: %Anomaly{end_reason: :dismissed}} = assigns) do
    ~H"""
    <.feedback_chip
      icon={if @anomaly.feedback == :expected, do: "lucide-check", else: "lucide-x"}
      label={if @anomaly.feedback == :expected, do: "Expected", else: "Not a problem"}
      by={@anomaly.feedback_by}
    />
    """
  end

  defp feedback(%{anomaly: %Anomaly{rating: rating}} = assigns) when not is_nil(rating) do
    ~H"""
    <.feedback_chip
      icon={if @anomaly.rating == :useful, do: "lucide-thumbs-up", else: "lucide-thumbs-down"}
      label={if @anomaly.rating == :useful, do: "Useful", else: "Not useful"}
      by={@anomaly.rated_by}
    />
    """
  end

  defp feedback(assigns) do
    ~H"""
    <%= if authorized?(:"anomaly:feedback", @current_scope) do %>
      <button
        :for={{rating, label, icon} <- [{"useful", "Useful", "lucide-thumbs-up"}, {"not_useful", "Not useful", "lucide-thumbs-down"}]}
        type="button"
        phx-click="rate"
        phx-value-id={@anomaly.id}
        phx-value-rating={rating}
        class="flex h-6 items-center gap-1.25 rounded border border-line-control bg-surface-raised px-2 text-xs text-content-body hover:cursor-pointer hover:border-line-strong hover:text-content-strong"
      >
        <span class={[icon, "pointer-events-none size-3.25 text-content-muted"]} aria-hidden="true"></span> {label}
      </button>
    <% else %>
      <span class="text-xs text-content-faint">—</span>
    <% end %>
    """
  end

  attr(:icon, :string, required: true)
  attr(:label, :string, required: true)
  attr(:by, :any, required: true)

  defp feedback_chip(assigns) do
    ~H"""
    <span class="flex h-5.5 max-w-full min-w-0 items-center gap-1.25 rounded bg-surface-muted px-1.75 text-xs text-content-body">
      <span class={[@icon, "size-3.25 shrink-0 text-content-muted"]} aria-hidden="true"></span>
      <span class="truncate">{@label}<span :if={@by}> · {short_name(@by)}</span></span>
    </span>
    """
  end

  attr(:anomaly, Anomaly, required: true)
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
    %{anomaly: anomaly, points: points, now: now} = assigns
    from = DateTime.add(now, -1, :day)
    values = Enum.map(points, &elem(&1, 1))
    low = Enum.min([anomaly.usual_low | values])
    high = Enum.max([anomaly.usual_high | values])
    span = max(high - low, 1.0e-9)

    x = fn at -> Float.round(min(max(DateTime.diff(at, from) / 86_400, 0.0), 1.0) * 128, 1) end
    y = fn value -> Float.round(24 - (value - low) / span * 20, 1) end

    path =
      points
      |> Enum.with_index()
      |> Enum.map_join(" ", fn {{at, value}, index} -> "#{if index == 0, do: "M", else: "L"}#{x.(at)} #{y.(value)}" end)

    {last_at, last_value} = List.last(points)
    band_top = y.(anomaly.usual_high)

    assigns =
      assign(assigns,
        path: path,
        window: x.(anomaly.started_at),
        band_top: band_top,
        band_height: max(Float.round(y.(anomaly.usual_low) - band_top, 1), 1.0),
        end_x: x.(last_at),
        end_y: y.(last_value)
      )

    ~H"""
    <svg viewBox="0 0 132 28" width="132" height="28" aria-hidden="true" class="block">
      <rect x={@window} y="0" width={128 - @window} height="28" class="fill-anomaly/8" />
      <rect x="0" y={@band_top} width="128" height={@band_height} class="fill-anomaly/18" />
      <path d={@path} fill="none" stroke-width="1.5" stroke-linejoin="round" class="stroke-(--color-chart-1)" />
      <circle cx={@end_x} cy={@end_y} r="2" class="fill-(--color-chart-1)" />
    </svg>
    """
  end

  defp toggle_menu(id) do
    [
      to: "#anomaly-#{id}-menu",
      in: {"ease-out duration-150", "opacity-0", "opacity-100"},
      out: {"ease-out duration-150", "opacity-100", "opacity-0"}
    ]
    |> JS.toggle()
    |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "#anomaly-#{id}-menu-toggle")
  end

  defp hide_menu(js \\ %JS{}, id) do
    js
    |> JS.hide(to: "#anomaly-#{id}-menu", transition: {"ease-out duration-150", "opacity-100", "opacity-0"})
    |> JS.set_attribute({"aria-expanded", "false"}, to: "#anomaly-#{id}-menu-toggle")
  end

  defp health_path(scope, %Device{} = device), do: ~p"/org/#{scope.org}/#{device.product}/devices/#{device}/health"

  # "1,288 MB now", or for a share of something used, "26% used".
  defp now_text(%Anomaly{key: key, latest: latest}) when key in ["disk_used_percentage", "mem_used_percent"],
    do: "#{Anomalies.format_value(key, latest)} used"

  defp now_text(%Anomaly{key: key, latest: latest}), do: "#{Anomalies.format_value(key, latest)} now"

  defp usual(%Anomaly{key: key, usual_low: low, usual_high: high}), do: Anomalies.format_range(key, low, high)

  # Today's start is a time; any other day's, its date and time.
  defp started(at, time_zone) do
    if day_label(at, time_zone) == "Today",
      do: to_local_string(at, time_zone, :time, false),
      else: to_local_string(at, time_zone, :short_datetime, false)
  end

  # How it ended: an icon, its colour, what happened, and a detail.
  defp ending(%Anomaly{end_reason: :recovered} = anomaly, _reset_versions) do
    {"lucide-circle-check", "text-success", "Back in its usual range",
     "at #{Anomalies.format_value(anomaly.key, anomaly.latest)} when it came back"}
  end

  defp ending(%Anomaly{end_reason: :reset} = anomaly, reset_versions) do
    detail =
      case Map.get(reset_versions, anomaly.id) do
        nil -> "judged again after a day on the new firmware"
        version -> "to #{version}; judged again after a day on it"
      end

    {"lucide-download", "text-content-muted", "Reset by an update", detail}
  end

  defp ending(%Anomaly{end_reason: :dismissed} = anomaly, _reset_versions) do
    title = if anomaly.feedback == :expected, do: "Marked as an expected change", else: "Marked as not a problem"
    {"lucide-circle-minus", "text-content-muted", title, anomaly.note && "“#{anomaly.note}”"}
  end

  defp ending(%Anomaly{end_reason: :offline} = anomaly, _reset_versions) do
    detail =
      if DeviceSleep.list_status(anomaly.device.latest_connection) == "online",
        do: "back online now",
        else: "still offline"

    {"lucide-wifi-off", "text-content-muted", "Device went offline", detail}
  end

  defp ending(%Anomaly{end_reason: :switched_off}, _reset_versions) do
    {"lucide-power-off", "text-content-muted", "Anomalies switched off", "for this product"}
  end

  defp ending(%Anomaly{end_reason: :moved}, _reset_versions) do
    {"lucide-arrow-right-left", "text-content-muted", "Moved to another product", "judged there from its own readings"}
  end

  # "Sam R." for Sam Rivera.
  defp short_name(%{name: name}) when is_binary(name) do
    case String.split(name) do
      [first, _ | _] = words -> "#{first} #{words |> List.last() |> String.first()}."
      _one -> name
    end
  end

  defp short_name(_user), do: nil

  @doc false
  def dialog(assigns) do
    ~H"""
    <Dialog.confirm id="anomaly-dismiss" title="What was it?" on_cancel={JS.push("dismiss-cancel")}>
      <:subtitle>
        {Anomalies.metric_name(@dismissing.anomaly.key)} on <span class="font-mono">{@dismissing.anomaly.device.identifier}</span>
      </:subtitle>
      <form id="anomaly-dismiss-form" phx-change="dismiss-change" phx-submit="dismiss" class="flex flex-col gap-3">
        <input type="hidden" name="anomaly_id" value={@dismissing.anomaly.id} />
        <div role="radiogroup" aria-label="What was it?" class="flex flex-col gap-1">
          <label :for={{value, title, detail} <- AnomalyDismissal.options()} class="flex cursor-pointer items-start gap-2.5 py-1.5">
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
          maxlength={Anomaly.note_max_length()}
          aria-label="Note"
          placeholder="Add a note (optional)"
          class="h-16 w-full resize-none rounded border border-line-control border-b-line-strong bg-surface-raised px-2.5 py-2 text-ui/4.5 text-content-strong placeholder:text-content-faint focus:border-primary focus:ring-3 focus:ring-primary/20 focus:outline-none max-sm:text-base"
        >{@dismissing.note}</textarea>
      </form>
      <:actions>
        <.button style="primary" type="submit" form="anomaly-dismiss-form">Dismiss</.button>
      </:actions>
    </Dialog.confirm>
    """
  end
end
