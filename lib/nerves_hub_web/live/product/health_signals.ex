defmodule NervesHubWeb.Live.Product.HealthSignals do
  @moduledoc """
  A product's health, on four tabs: Overview, which it opens on, History,
  Detections and Settings.

  The Overview tab counts the devices at each status, then lists the
  devices Unhealthy or Warning longest and what drives them
  (`NervesHub.HealthDetections.Overview`, from PostgreSQL, through the
  member's scope), with the change since yesterday from ClickHouse in a task
  for a member who sees every device. Each driver opens the Detections tab
  on its kind and, for a metric or an alarm, on it (`detail=`), wherever
  that tab lists those detections for the member. The History
  tab is how it went over 7, 30 or 90 days
  (`NervesHub.HealthDetections.History`, in a task), for a member who sees
  every device where analytics is on. Both read anomalies and outliers only
  where the Detections tab lists them, so not the outliers the peers
  detector keeps where that tab lists the ones found instead. The Settings
  tab opens on what each kind of detection counts as toward a device's
  health status
  (`NervesHubWeb.Components.HealthStatusSection`), then each signal's
  settings. Thresholds lists the product's health profiles under it, and
  edits the one picked (`?profile=`) in
  `NervesHubWeb.Components.ThresholdSettings`, for a member who sees every
  device. The page adds a platform profile itself, and its links to other
  profiles ask first while the open one has unsaved changes. The product
  settings' old Device health address opens the Thresholds section.

  The Detections tab lists every detection the member may see, of each
  kind the product has on (`NervesHub.HealthDetections.DetectionList`, drawn
  by `NervesHubWeb.Components.Detections`): thresholds and alarms always,
  failing updates and flapping connections unless they're switched off
  (flapping connections only where analytics is on), anomalies where
  `NervesHub.Anomalies.visible?/2` allows, so in preview only to server
  admins, and outliers where `Outliers.enabled?/1` allows, for a member who
  sees every device, since a device's peers are drawn from all of them.
  Every read takes the member's scope.

  Open, the list is split by what each detection does to health
  (`health=` keeps one part), or by device (`group=device`); ended
  (`view=ended`), it's the last 30 days by the day each ended. Either is
  narrowed by metric, alarm, network or firmware sent (`detail=`), by the
  device's firmware (`firmware=`) and by identifier (`search=`). A member who
  may dismiss a detection does it from its row, in one dialog for every
  kind, and a member with `anomaly:feedback` says whether an ended anomaly
  was useful.

  A rail of kinds narrows the list to those picked (`kind=`, comma
  separated), each picked or unpicked with a click, and lists every kind
  while none is. One kind picked alone brings its own tools. Anomalies get each open one's last day from ClickHouse
  in a task, which shows a dash if it doesn't answer, and how far the
  usual ranges have got with the metrics watched now
  (`Anomalies.ranges_status/2`). Outliers get the strips of a group's
  devices over the list: outliers are found once as the page opens
  (`Outliers.find/3`, in a task), and the group picked (`peers_firmware=`
  and `peers_ram=`, else the one with the most) has its strips read
  (`Outliers.spread/5`) in a task, only while outliers are picked. Where
  the peers detector keeps no outliers, because the product's anomalies are
  off (`Anomalies.judged?/1`) or in preview for a member who isn't a
  server admin, outliers picked list the ones found instead,
  narrowed by `metric=` and `search=`, each with a line of
  its furthest metric over the group's band (`Outliers.lines/5`), read with
  the strips. They aren't detections, so they're picked alone: picking
  them unpicks the other kinds, and picking another kind unpicks them.
  Failing
  updates can be grouped by the firmware they can't take (`group=firmware`,
  narrowed by how each device last failed with `last=`), drawn by
  `NervesHubWeb.Components.FailingUpdates`, and alarms by name
  (`group=alarm`), drawn by `NervesHubWeb.Components.AlarmDetections`. The
  tabs each kind had before open here, on that kind.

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
  alias NervesHub.Firmwares
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.AlarmList
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.DetectionList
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
  alias NervesHubWeb.Components.DetectionDismissal
  alias NervesHubWeb.Components.Detections
  alias NervesHubWeb.Components.DevicePage.HealthTimeline
  alias NervesHubWeb.Components.EarlyRelease
  alias NervesHubWeb.Components.FailingUpdates, as: FailingView
  alias NervesHubWeb.Components.FlappingSettings
  alias NervesHubWeb.Components.HealthOverview
  alias NervesHubWeb.Components.HealthSignals, as: HealthSignalsView
  alias NervesHubWeb.Components.HealthStatusSection
  alias NervesHubWeb.Components.Outliers, as: OutliersView
  alias NervesHubWeb.Components.OutlierSettings
  alias NervesHubWeb.Components.ThresholdSettings
  alias NervesHubWeb.Components.UpdateFailureSettings
  alias Phoenix.LiveView.AsyncResult

  @tabs %{
    "overview" => :overview,
    "history" => :history,
    "detections" => :detections,
    "settings" => :settings
  }

  # The tabs each kind had before the Detections tab, and the kind and view
  # each was.
  @legacy_tabs %{
    "open" => {"anomaly", nil},
    "ended" => {"anomaly", "ended"},
    "outliers" => {"outlier", nil},
    "flapping" => {"flapping", nil},
    "flapping_ended" => {"flapping", "ended"},
    "failing" => {"update_failure", nil},
    "failing_ended" => {"update_failure", "ended"},
    "alarms" => {"alarm", nil},
    "alarms_ended" => {"alarm", "ended"}
  }

  # The longest alarm name, as `NervesHub.Devices.Alarms` stores them: no
  # metric or alarm the list narrows to is longer.
  @detail_max 255

  # The networks a flapping connection can be narrowed to.
  @interfaces ["wifi", "ethernet", "cellular"]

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
    params = params |> Map.drop(["org_name", "product_name"]) |> Map.put_new("tab", "open")
    query = legacy_query(params) || params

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
    |> assign(:outliers_live?, outliers_live?(scope))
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
    |> assign(:detection_view, :open)
    |> assign(:detection_group, :detection)
    |> assign(:detection_filters, nil)
    |> assign(:detection_expanded, [])
    |> assign(:detection_dismiss, nil)
    |> assign_no_selection()
    |> assign(:bulk_dismiss, nil)
    |> assign(:detections, nil)
    |> assign(:counting, Status.counting(scope.product))
    |> assign(:failing_last, nil)
    |> assign(:failing_show_all?, false)
    |> assign(:failing_firmware, nil)
    |> assign(:alarms_show_all, [])
    |> assign(:alarm_names, nil)
    |> assign(:ranges, nil)
    |> assign(:recently_updated, [])
    |> assign(:flapping_count, 0)
    |> assign(:update_failure_count, 0)
    |> assign(:last_day, %{})
    |> assign(:last_day_for, nil)
    |> assign(:found, nil)
    |> assign(:found_at, nil)
    |> assign(:outlier_metric, nil)
    |> assign(:outlier_rows, [])
    |> assign(:outlier_metric_options, [])
    |> assign(:outlier_devices, %{})
    |> assign(:outliers_period, Outliers.default_period())
    |> assign(:history_days, days_param(params))
    |> assign(:outlier_group, group_param(legacy_query(params) || params))
    |> assign(:group_reads, AsyncResult.loading())
    |> assign(:group_reading, nil)
    |> assign(:group_reads_for, nil)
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

  # Where the peers detector keeps no outliers, or keeps them for a product
  # in preview that this member doesn't see, they're listed as found.
  defp outliers_live?(scope) do
    %{product: product} = scope
    outliers_shown?(scope) and not (Anomalies.judged?(product) and Anomalies.visible?(scope, product))
  end

  # The Anomalies settings, with the switch that turns them on, are there
  # whenever the server has anomalies, except while the product is in
  # preview for a member who doesn't see it then.
  defp anomaly_settings_shown?(scope, product),
    do: Anomalies.enabled?() and (product.anomalies != :preview or Anomalies.visible?(scope, product))

  @impl Phoenix.LiveView
  @decorate requires_membership()
  def handle_params(params, _uri, socket) do
    # A link to a tab one kind had opens the Detections tab on that kind.
    params = legacy_query(params) || params
    tab = tab_param(params, socket.assigns)

    socket
    |> assign(:tab, tab)
    |> assign_detection_params(params, tab)
    |> assign(:settings_section, section_param(params, socket.assigns))
    |> assign_threshold_profile_id(params)
    |> assign(:history_days, if(tab == :history, do: days_param(params), else: socket.assigns.history_days))
    |> follow_outlier_params(params)
    |> load()
    |> noreply()
  end

  # The tab asked for, if the member has it, else the first they have.
  defp tab_param(params, assigns) do
    tab = Map.get(@tabs, params["tab"])
    if tab in available_tabs(assigns), do: tab, else: :overview
  end

  defp available_tabs(assigns) do
    Enum.concat([[:overview], if(assigns.history?, do: [:history], else: []), [:detections, :settings]])
  end

  # The Detections tab's view, grouping and filters, from its URL. A kind
  # the member doesn't get, or that's switched off, isn't picked, and a
  # grouping the kinds picked don't have is By detection. `kind` is the one
  # kind picked alone, whose tools the tab shows.
  defp assign_detection_params(%{assigns: assigns} = socket, params, tab) do
    picked = if tab == :detections, do: picked_param(params["kind"], assigns), else: []
    kind = only_kind(picked)
    live? = kind == :outlier and assigns.outliers_live?
    {view, group} = view_and_group(params, kind, live?)
    filters = detection_filters(params, assigns, {picked, kind}, view, group)

    socket
    |> reset_shown({view, group, filters})
    |> assign(:detection_view, view)
    |> assign(:detection_group, group)
    |> assign(:detection_filters, filters)
    |> assign(:failing_last, if(group == :firmware, do: last_param(params["last"])))
    |> assign(:outlier_metric, if(live? and params["metric"] in Outliers.families(), do: params["metric"]))
  end

  # Outliers listed as found have no Ended view and no grouping but their own.
  defp view_and_group(_params, _kind, true = _live?), do: {:open, :live}

  defp view_and_group(params, kind, false = _live?) do
    view = if params["view"] == "ended", do: :ended, else: :open
    {view, group_choice(params["group"], kind, view)}
  end

  # The filters a view takes from its URL: health only while it's open and
  # listed, firmware only while it's listed, and a search while it's listed
  # or outliers are listed as found.
  defp detection_filters(params, assigns, {picked, kind}, view, group) do
    listed? = group in [:detection, :device]

    %{
      kinds: detection_kinds(assigns),
      picked: picked,
      kind: kind,
      health: if(view == :open and listed?, do: atom_param(params["health"], DetectionList.sections())),
      detail: detail_param(params["detail"], kind),
      firmware: if(listed?, do: text_param(params["firmware"])),
      search: if(listed? or group == :live, do: text_param(params["search"]))
    }
  end

  # What's shown in full goes back to the first few whenever the view,
  # grouping or filters change.
  defp reset_shown(%{assigns: assigns} = socket, {view, group, filters}) do
    if {assigns.detection_view, assigns.detection_group, assigns.detection_filters} == {view, group, filters} do
      socket
    else
      socket
      |> assign(:detection_expanded, [])
      |> assign(:failing_show_all?, false)
      |> assign(:alarms_show_all, [])
      |> assign_no_selection()
    end
  end

  # By device for any kind, and a kind's own grouping while it's open.
  defp group_choice("device", _kind, _view), do: :device
  defp group_choice("firmware", :update_failure, :open), do: :firmware
  defp group_choice("alarm", :alarm, :open), do: :alarm
  defp group_choice(_group, _kind, _view), do: :detection

  # The kinds the Detections tab lists for the member, in the rail's order:
  # thresholds and alarms always, failing updates and flapping connections
  # unless they're switched off (flapping connections only where analytics
  # is on), anomalies where they're visible and outliers where they're
  # shown.
  defp detection_kinds(%{product: product} = assigns) do
    Enum.filter(DetectionList.kinds(), fn
      :update_failure -> HealthDetections.update_failures(product).enabled
      :flapping -> assigns.flapping? and product.flapping.enabled
      :anomaly -> assigns.anomalies?
      :outlier -> assigns.outliers?
      _always -> true
    end)
  end

  # The kinds picked in the URL, in the rail's order, of those the member
  # gets. Outliers listed as found aren't detections, so they're picked
  # alone.
  defp picked_param(value, assigns) when is_binary(value) do
    named = String.split(value, ",", trim: true)
    picked = Enum.filter(detection_kinds(assigns), &(Atom.to_string(&1) in named))
    if assigns.outliers_live? and :outlier in picked, do: [:outlier], else: picked
  end

  defp picked_param(_value, _assigns), do: []

  defp only_kind([kind]), do: kind
  defp only_kind(_picked), do: nil

  # The filters as the page lists them now: a save on the Settings tab may
  # have switched a kind off since they were read from the URL.
  defp current_filters(%{detection_filters: filters} = assigns) do
    kinds = detection_kinds(assigns)

    %{
      filters
      | kinds: kinds,
        picked: Enum.filter(filters.picked, &(&1 in kinds)),
        kind: if(filters.kind in kinds, do: filters.kind)
    }
  end

  # A link to one of the tabs each kind had, as the same list on the
  # Detections tab; nil for any other link.
  defp legacy_query(%{"tab" => tab} = params) when is_map_key(@legacy_tabs, tab) do
    {kind, view} = Map.fetch!(@legacy_tabs, tab)
    group = legacy_group(kind, view, params["group"])

    %{
      "tab" => "detections",
      "kind" => kind,
      "view" => view,
      "group" => group,
      "detail" => legacy_detail(kind, params),
      "last" => if(group == "firmware", do: params["last"]),
      "search" => params["search"]
    }
    |> Map.merge(legacy_firmware(kind, params))
    |> compact()
  end

  defp legacy_query(_params), do: nil

  # What each old tab narrowed its list to, now the Detections tab's detail.
  defp legacy_detail("flapping", params), do: params["interface"]
  defp legacy_detail("alarm", params), do: params["alarm"]
  defp legacy_detail("update_failure", params), do: params["firmware"]
  defp legacy_detail(_kind, _params), do: nil

  defp legacy_group("update_failure", nil, "firmware"), do: "firmware"
  defp legacy_group("alarm", nil, "alarm"), do: "alarm"
  defp legacy_group(_kind, _view, _group), do: nil

  # The firmware the Anomalies tab was narrowed to, or the Outliers tab's
  # group.
  defp legacy_firmware("anomaly", params), do: %{"firmware" => params["firmware"]}
  defp legacy_firmware("outlier", params), do: %{"peers_firmware" => params["firmware"], "peers_ram" => params["ram"]}
  defp legacy_firmware(_kind, _params), do: %{}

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

  # The Detections tab's filters, kept in the URL. The kind, the view and
  # the grouping are links.
  @decorate requires_membership()
  def handle_event("detections-filter", params, socket) do
    filters = socket.assigns.detection_filters

    socket
    |> patch_to(%{
      "health" => Map.get(params, "health", to_param(filters.health)),
      "detail" => Map.get(params, "detail", filters.detail),
      "firmware" => Map.get(params, "firmware", filters.firmware),
      "search" => Map.get(params, "search", filters.search),
      "last" => nil
    })
    |> noreply()
  end

  # Show N more under a part of the list: a section, a status, a day, or
  # every device that ended one.
  @decorate requires_membership()
  def handle_event("detections-expand", %{"part" => part}, socket) do
    case expand_part(part) do
      nil ->
        noreply(socket)

      part ->
        socket
        |> update(:detection_expanded, &Enum.uniq([part | &1]))
        |> load()
        |> noreply()
    end
  end

  # Dismiss, on a row of any kind, asks what it was. Who may depends on its
  # kind.
  @decorate authorizes_in_body(:detection_kind)
  def handle_event("detection-dismiss-open", %{"id" => id}, socket) do
    %{current_scope: scope, product: product} = socket.assigns

    with {id, ""} <- Integer.parse(to_string(id)),
         {:ok, detection} <- DetectionList.fetch_open(scope, product, detection_kinds(socket.assigns), id) do
      authorized!(HealthDetections.dismiss_permission(detection), scope)

      socket
      |> assign(:detection_dismiss, %{detection: detection, feedback: "expected", note: ""})
      |> noreply()
    else
      _ended_or_unseen -> noreply(socket)
    end
  end

  # Keeps the answer and the note as they change, so the minute's reload
  # doesn't put back the answer the dialog opened with.
  @decorate requires_membership()
  def handle_event("detection-dismiss-change", params, socket) do
    with %{detection: %{id: id}} = dismissing <- socket.assigns.detection_dismiss,
         true <- params["detection_id"] == Integer.to_string(id) do
      socket
      |> assign(:detection_dismiss, AnomalyDismissal.change(dismissing, params))
      |> noreply()
    else
      _closed_or_another -> noreply(socket)
    end
  end

  @decorate requires_membership()
  def handle_event("detection-dismiss-cancel", _params, socket) do
    socket
    |> assign(:detection_dismiss, nil)
    |> noreply()
  end

  @decorate authorizes_in_body(:detection_kind)
  def handle_event("detection-dismiss", %{"detection_id" => id, "feedback" => feedback} = params, socket) do
    %{current_scope: scope, product: product} = socket.assigns

    with {id, ""} <- Integer.parse(to_string(id)),
         {:ok, feedback} <- Anomalies.parse_feedback(feedback),
         {:ok, detection} <- DetectionList.fetch_open(scope, product, detection_kinds(socket.assigns), id),
         true <- authorized!(HealthDetections.dismiss_permission(detection), scope),
         {:ok, _dismissed} <- HealthDetections.dismiss_detection(scope, detection, feedback, params["note"]) do
      socket
      |> assign(:detection_dismiss, nil)
      |> put_flash(:info, dismissed_text(detection, socket.assigns.product_labels))
      |> load()
      |> noreply()
    else
      {:error, %Ecto.Changeset{}} ->
        socket
        |> put_flash(:error, "A note can be up to #{Detection.note_max_length()} characters.")
        |> noreply()

      _not_found ->
        socket
        |> assign(:detection_dismiss, nil)
        |> put_flash(:error, "That has already ended.")
        |> load()
        |> noreply()
    end
  end

  # Selecting open detections to dismiss together, By detection: a row's
  # checkbox (or on a phone, a card tapped while selecting), a section's,
  # the header's, and the bulk bar's Select all. Only those the member may
  # dismiss can be selected (`selectable`).
  @decorate requires_membership()
  def handle_event("detection-select", %{"id" => id}, socket) do
    socket = with_selectable(socket)

    with {id, ""} <- Integer.parse(to_string(id)),
         true <- Enum.any?(socket.assigns.selectable.ids, &(elem(&1, 0) == id)) do
      socket
      |> update(:selected, &if(MapSet.member?(&1, id), do: MapSet.delete(&1, id), else: MapSet.put(&1, id)))
      |> settle_selection()
      |> noreply()
    else
      _not_selectable -> socket |> settle_selection() |> noreply()
    end
  end

  @decorate requires_membership()
  def handle_event("detection-select-section", %{"section" => section}, socket) do
    socket = with_selectable(socket)

    case atom_param(section, DetectionList.sections()) do
      nil -> socket |> settle_selection() |> noreply()
      section -> socket |> toggle_selected(for({id, ^section} <- socket.assigns.selectable.ids, do: id)) |> noreply()
    end
  end

  @decorate requires_membership()
  def handle_event("detection-select-all", params, socket) do
    socket = with_selectable(socket)
    ids = Enum.map(socket.assigns.selectable.ids, &elem(&1, 0))

    if params["toggle"] == "true",
      do: socket |> toggle_selected(ids) |> noreply(),
      else: socket |> assign(:selected, MapSet.new(ids)) |> settle_selection() |> noreply()
  end

  @decorate requires_membership()
  def handle_event("detection-deselect-all", _params, socket) do
    socket
    |> assign_no_selection()
    |> read_selectable_when_capped()
    |> noreply()
  end

  # On a phone, Select beside the filters: tapping a card selects it until
  # Done.
  @decorate requires_membership()
  def handle_event("detection-start-selecting", _params, socket) do
    socket
    |> assign(:selecting?, true)
    |> with_selectable()
    |> noreply()
  end

  # The bulk bar's Dismiss asks what they were, for every one selected.
  # Who may depends on the kinds selected.
  @decorate authorizes_in_body(:detection_kind)
  def handle_event("detections-bulk-open", _params, socket) do
    open_bulk_dismiss(socket, MapSet.to_list(socket.assigns.selected))
  end

  # Dismiss all on an alarm's card, grouped by alarm: every open one it lists.
  @decorate authorizes_in_body(:detection_kind)
  def handle_event("alarm-dismiss-all", %{"name" => name}, socket) do
    ids =
      case socket.assigns.alarm_names do
        %{open: open} -> for %Detection{key: ^name, id: id} <- open, do: id
        nil -> []
      end

    open_bulk_dismiss(socket, ids)
  end

  # Dismiss all on a firmware's card, grouped by firmware: every open one it
  # lists, only those of the last failure picked when one is.
  @decorate authorizes_in_body(:detection_kind)
  def handle_event("failing-dismiss-all", params, socket) do
    open_bulk_dismiss(socket, failing_card_ids(socket.assigns, params["firmware"]))
  end

  # Keeps the answer and the note as they change, as the single dialog does.
  @decorate requires_membership()
  def handle_event("detections-bulk-dismiss-change", params, socket) do
    case socket.assigns.bulk_dismiss do
      nil -> noreply(socket)
      dismissing -> socket |> assign(:bulk_dismiss, AnomalyDismissal.change(dismissing, params)) |> noreply()
    end
  end

  @decorate requires_membership()
  def handle_event("detections-bulk-dismiss-cancel", _params, socket) do
    socket
    |> assign(:bulk_dismiss, nil)
    |> noreply()
  end

  # Dismisses what the dialog was opened on, each read again through the
  # scope: one that ended meanwhile is left as it ended, and one of a kind
  # the member may no longer dismiss refuses them all.
  @decorate authorizes_in_body(:detection_kind)
  def handle_event("detections-bulk-dismiss", %{"feedback" => feedback} = params, socket) do
    %{current_scope: scope, product: product} = socket.assigns

    with %{ids: ids} <- socket.assigns.bulk_dismiss,
         {:ok, feedback} <- Anomalies.parse_feedback(feedback) do
      detections = DetectionList.fetch_open_all(scope, product, detection_kinds(socket.assigns), ids)
      :ok = authorize_kinds!(detections, scope)

      case HealthDetections.dismiss_all(scope, Enum.map(detections, & &1.id), feedback, params["note"]) do
        {:ok, dismissed} ->
          socket
          |> assign(:bulk_dismiss, nil)
          |> assign_no_selection()
          |> put_flash(:info, bulk_dismissed_text(dismissed, length(ids)))
          |> load()
          |> noreply()

        {:error, %Ecto.Changeset{}} ->
          socket
          |> put_flash(:error, "A note can be up to #{Detection.note_max_length()} characters.")
          |> noreply()
      end
    else
      _closed_or_unknown -> noreply(socket)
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

  # A firmware card's last-failure chip narrows it to those devices; picking
  # it again shows them all.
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

  # Show N more in one name's card, grouped by alarm.
  @decorate requires_membership()
  def handle_event("alarm-show-all", %{"stage" => stage} = params, socket) when stage in ["confirmed", "suspected"] do
    stage = String.to_existing_atom(stage)

    shown =
      case params do
        %{"name" => name} -> with(name when is_binary(name) <- detail_param(name, :alarm), do: {name, stage})
        _ -> stage
      end

    socket
    |> update(:alarms_show_all, &if(shown, do: Enum.uniq([shown | &1]), else: &1))
    |> noreply()
  end

  defp expand_part("all"), do: :all

  defp expand_part(part) do
    with nil <- atom_param(part, DetectionList.sections() ++ DetectionList.statuses()) do
      case Date.from_iso8601(to_string(part)) do
        {:ok, date} -> date
        {:error, _reason} -> nil
      end
    end
  end

  defp dismissed_text(%Detection{kind: :alarm} = detection, labels),
    do: "#{HealthTimeline.name(detection, labels)} dismissed. It isn't cleared on the device."

  defp dismissed_text(detection, labels), do: "#{HealthTimeline.name(detection, labels)} dismissed."

  defp bulk_dismissed_text([], _asked), do: "Those had already ended, so they’re left as they ended."

  defp bulk_dismissed_text(dismissed, asked) do
    ended = asked - length(dismissed)

    [
      "Dismissed #{delimited(length(dismissed))}.",
      if(ended > 0, do: "#{delimited(ended)} had already ended, so they’re left as they ended."),
      if(Enum.any?(dismissed, &match?(%Detection{kind: :alarm}, &1)), do: "The alarms aren’t cleared on the devices.")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  # Nothing selected, and not choosing on a phone.
  defp assign_no_selection(socket) do
    socket
    |> assign(:selected, MapSet.new())
    |> assign(:selectable, nil)
    |> assign(:selecting?, false)
  end

  # The open detections the member may select under the list's filters,
  # read while any are selected or a phone is selecting. Only the open list
  # By detection has a selection.
  defp with_selectable(%{assigns: %{selectable: %{}}} = socket), do: socket

  defp with_selectable(%{assigns: assigns} = socket) do
    if selection?(assigns) do
      %{current_scope: scope, product: product} = assigns
      filters = %{current_filters(assigns) | kinds: dismissible_kinds(assigns)}
      {ids, more?} = DetectionList.selectable(scope, product, filters)
      assign(socket, :selectable, %{ids: ids, more?: more?})
    else
      assign(socket, :selectable, %{ids: [], more?: false})
    end
  end

  defp selection?(%{tab: :detections, detection_view: :open, detection_group: :detection}), do: true
  defp selection?(_assigns), do: false

  # The kinds listed that the member may dismiss.
  defp dismissible_kinds(%{current_scope: scope} = assigns) do
    Enum.filter(
      detection_kinds(assigns),
      &authorized?(HealthDetections.dismiss_permission(%Detection{kind: &1}), scope)
    )
  end

  # Selects every one of `ids`, unless they all are, when it unselects them.
  defp toggle_selected(socket, ids) do
    selected = socket.assigns.selected

    selected =
      if ids != [] and Enum.all?(ids, &MapSet.member?(selected, &1)),
        do: MapSet.difference(selected, MapSet.new(ids)),
        else: MapSet.union(selected, MapSet.new(ids))

    socket
    |> assign(:selected, selected)
    |> settle_selection()
  end

  # Keeps the selectable ones only while there's a selection to check them
  # against, or more are listed than a selection takes.
  defp settle_selection(%{assigns: assigns} = socket) do
    if assigns.selecting? or MapSet.size(assigns.selected) > 0 or match?(%{more?: true}, assigns.selectable),
      do: socket,
      else: assign(socket, :selectable, nil)
  end

  # Where more are listed than a selection takes, which it takes is read
  # with the list, so the rows past them show no checkbox rather than one
  # that does nothing.
  defp read_selectable_when_capped(%{assigns: %{selectable: nil, detections: %{list: {:sections, sections}}}} = socket) do
    listed = sections |> Map.values() |> Enum.map(& &1.count) |> Enum.sum()

    if listed > DetectionList.most(:open) and selection?(socket.assigns),
      do: with_selectable(socket),
      else: socket
  end

  defp read_selectable_when_capped(socket), do: socket

  # After each reload: what's selected that can't be any more (it ended,
  # or a filter hides it) is dropped.
  defp refresh_selection(%{assigns: %{selectable: nil}} = socket), do: socket

  defp refresh_selection(socket) do
    socket = socket |> assign(:selectable, nil) |> with_selectable()
    selectable = MapSet.new(socket.assigns.selectable.ids, &elem(&1, 0))

    socket
    |> update(:selected, &MapSet.intersection(&1, selectable))
    |> settle_selection()
  end

  # Opens the dialog on the open ones among `ids` the member sees, once
  # they may dismiss each kind among them.
  defp open_bulk_dismiss(socket, ids) do
    %{current_scope: scope, product: product} = socket.assigns

    case DetectionList.fetch_open_all(scope, product, detection_kinds(socket.assigns), ids) do
      [] ->
        socket
        |> put_flash(:error, "Those have already ended.")
        |> load()
        |> noreply()

      detections ->
        :ok = authorize_kinds!(detections, scope)

        socket
        |> assign(:bulk_dismiss, %{
          ids: Enum.map(detections, & &1.id),
          detections: detections,
          feedback: "expected",
          note: ""
        })
        |> noreply()
    end
  end

  # The open failing updates a firmware's card lists: those failing to
  # reach `uuid` (none for firmware the detections don't name), only those
  # of the card's last failure picked when one is.
  defp failing_card_ids(%{failing_firmware: %{firmware_groups: groups}} = assigns, uuid) do
    last =
      case assigns.failing_last do
        {^uuid, key} -> key
        _other -> nil
      end

    for %{target: target, detections: detections} <- groups,
        target_uuid(target) == uuid,
        detection <- detections,
        is_nil(last) or FailingView.last_key(detection) == last,
        do: detection.id
  end

  defp failing_card_ids(_assigns, _uuid), do: []

  defp target_uuid(%{uuid: uuid}), do: uuid
  defp target_uuid(_none), do: nil

  # Raises unless the member may dismiss every kind among `detections`.
  defp authorize_kinds!(detections, scope) do
    detections
    |> Enum.map(&HealthDetections.dismiss_permission/1)
    |> Enum.uniq()
    |> Enum.each(&authorized!(&1, scope))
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
    |> assign(:outliers_live?, outliers_live?(scope))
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

  # A search cancelled because outliers were turned off has nowhere to land.
  def handle_async(:outliers, _result, %{assigns: %{found: nil}} = socket), do: noreply(socket)

  def handle_async(:outliers, {:ok, found}, %{assigns: assigns} = socket) do
    devices =
      if assigns.outliers_live?,
        do: HealthSignals.devices(assigns.current_scope, assigns.product, Enum.map(found.devices, & &1.id)),
        else: %{}

    socket
    |> assign(:found, AsyncResult.ok(assigns.found, found))
    |> assign(:found_at, DateTime.utc_now())
    |> assign(:outlier_devices, devices)
    |> settle_group()
    |> load_group_reads()
    |> assign_outlier_list()
    |> recount_live_outliers()
    |> noreply()
  end

  # Outliers that couldn't be found leave the last ones up, or say so if
  # there were none.
  def handle_async(:outliers, {:exit, reason}, %{assigns: %{found: found}} = socket) do
    socket
    |> assign(:found, AsyncResult.failed(found, {:exit, reason}))
    |> noreply()
  end

  # The strips are for the group, period and metrics `group_reading` names.
  # Those for a group since left are dropped, and what's wanted now is read
  # in their place.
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

  # The Overview tab: the devices by status, the ones Unhealthy or Warning longest
  # and what drives them, all through the member's scope.
  defp load(%{assigns: %{tab: :overview} = assigns} = socket) do
    %{current_scope: scope, product: product} = assigns
    now = DateTime.truncate(DateTime.utc_now(), :second)
    kinds = overview_kinds(assigns)

    socket
    |> assign(:now, now)
    |> assign_signals()
    |> assign(:drivers, Overview.drivers(scope, product, kinds))
    |> assign(:longest, Overview.longest(scope, product, kinds))
    |> start_changes(now)
    |> start_last_day(now)
  end

  defp load(%{assigns: %{tab: :history}} = socket) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    socket
    |> assign(:now, now)
    |> assign_signals()
    |> start_history(now)
    |> start_last_day(now)
  end

  # The Detections tab: the open ones by what they do to health or by
  # device, or the ones that ended by day or by device, with the rail's
  # counts, the summary and the filters' choices, and what the kind picked
  # brings.
  defp load(%{assigns: %{tab: :detections} = assigns} = socket) do
    %{current_scope: scope, product: product, detection_group: group, detection_expanded: expanded} = assigns
    now = DateTime.truncate(DateTime.utc_now(), :second)
    filters = current_filters(assigns)

    data =
      if assigns.detection_view == :open do
        %{
          rail: DetectionList.rail(scope, product, filters),
          summary: DetectionList.summary(scope, product, filters),
          facets: DetectionList.facets(scope, product, :open, filters, now),
          list:
            case group do
              :device -> {:devices, DetectionList.by_device(scope, product, filters, expanded)}
              :detection -> {:sections, DetectionList.by_section(scope, product, filters, expanded)}
              _own -> nil
            end
        }
        |> count_live_outliers(assigns)
      else
        %{
          rail: DetectionList.ended_rail(scope, product, filters, now),
          summary: DetectionList.ended_summary(scope, product, filters, now),
          facets: DetectionList.facets(scope, product, :ended, filters, now),
          list:
            if(group == :device,
              do: {:ended_devices, DetectionList.ended_by_device(scope, product, filters, now, :all in expanded)},
              else: {:days, DetectionList.by_day(scope, product, filters, assigns.time_zone, now, expanded)}
            )
        }
      end

    socket
    |> assign(:now, now)
    |> assign(:detection_filters, filters)
    |> assign(:detections, Map.put(data, :totals, DetectionList.totals(scope, product, filters, now)))
    |> assign(:counting, Status.counting(product))
    |> assign_signals()
    |> assign_kind_tools(filters, now)
    |> assign_outlier_list()
    |> refresh_selection()
    |> read_selectable_when_capped()
    |> start_last_day(now)
  end

  # The Settings tab, with how many flapping connections and failing
  # updates are open for their sections.
  defp load(%{assigns: %{tab: :settings} = assigns} = socket) do
    %{current_scope: scope, product: product} = assigns
    now = DateTime.truncate(DateTime.utc_now(), :second)

    # A device has at most one open, so the count is the set's size.
    flapping_count =
      if assigns.flapping?,
        do: MapSet.size(HealthDetections.open_device_ids(scope, product)),
        else: 0

    socket
    |> assign(:now, now)
    |> assign_signals()
    |> assign(:flapping_count, flapping_count)
    |> assign(:update_failure_count, UpdateFailures.open_count(scope, product))
    |> assign(:ranges, if(assigns.anomalies?, do: Anomalies.ranges_status(product, now)))
    |> assign_thresholds()
    |> start_last_day(now)
  end

  # The devices by status, for the summary over every tab, and the open
  # detections, counted on the Detections tab.
  defp assign_signals(%{assigns: %{current_scope: scope, product: product} = assigns} = socket) do
    socket
    |> assign(:status_counts, Overview.counts(scope, product, overview_kinds(assigns)))
    |> assign(:detection_count, DetectionList.open_count(scope, product, detection_kinds(assigns)))
  end

  # What the kind picked brings: failing updates grouped by firmware, alarms
  # grouped by name, and for anomalies how far the usual ranges have got and
  # the devices not judged yet after an update.
  defp assign_kind_tools(%{assigns: assigns} = socket, filters, now) do
    %{current_scope: scope, product: product, detection_group: group} = assigns
    anomalies? = filters.kind == :anomaly

    recently_updated =
      if anomalies? and assigns.detection_view == :open and BasicDetector.raises_in?(product.anomalies),
        do: Anomalies.recently_updated(scope, product, now),
        else: []

    socket
    |> assign(:failing_firmware, if(group == :firmware, do: failing_by_firmware(scope, product, filters.detail)))
    |> assign(:alarm_names, if(group == :alarm, do: alarms_by_name(scope, product, filters.detail, now)))
    |> assign(:ranges, if(anomalies?, do: Anomalies.ranges_status(product, now)))
    |> assign(:recently_updated, recently_updated)
  end

  # The open failing updates split by the firmware they can't take, with
  # each firmware's release stats for a member who sees every device.
  defp failing_by_firmware(scope, product, target) do
    open = UpdateFailures.list_open(scope, product, target)
    firmware_groups = FailingView.by_firmware(open)

    stats =
      if Scope.devices_limited?(scope) do
        %{}
      else
        pairs = for %{target: %{uuid: uuid}, deployment_id: id} <- firmware_groups, is_integer(id), do: {uuid, id}
        UpdateFailures.release_stats(product, pairs)
      end

    %{
      open: open,
      firmware_groups: firmware_groups,
      stats: stats,
      groups: UpdateFailures.deployment_groups(product, open)
    }
  end

  # The open alarms, for a card per name.
  defp alarms_by_name(scope, product, name, now) do
    settings = HealthDetections.alarm_settings(product)

    %{
      open: AlarmList.list_open(scope, product, name, settings),
      counts: AlarmList.counts(scope, product, name, settings, now),
      settings: settings
    }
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
  # where they're looked for, anomalies where they're visible, and outliers
  # where the Detections tab lists the ones the peers detector keeps. Where
  # it lists the ones found instead, the ones kept are in preview for a
  # member who isn't a server admin, or ended when anomalies went off.
  defp overview_kinds(assigns) do
    Enum.concat([
      [:threshold],
      if(assigns.flapping?, do: [:flapping], else: []),
      [:update_failure],
      if(assigns.anomalies?, do: [:anomaly], else: []),
      if(assigns.outliers? and not assigns.outliers_live?, do: [:outlier], else: []),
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

  # The group whose strips the outliers banner shows, from the URL, while
  # outliers are picked on the Detections tab.
  defp follow_outlier_params(socket, params) do
    if banner?(socket.assigns) do
      socket =
        case group_param(params) do
          nil -> socket
          group -> pick_group(socket, group)
        end

      read_group_if_unread(socket)
    else
      socket
    end
  end

  # Only the Detections tab with outliers picked draws the strips, so
  # nothing else reads them: ClickHouse would spend seconds on reads nobody
  # sees.
  defp banner?(%{outliers?: true, tab: :detections, detection_filters: %{kind: :outlier}}), do: true
  defp banner?(_assigns), do: false

  # Outliers found while another kind or tab was open had their group's
  # strips left unread, so picking outliers reads them, unless they're
  # already read for the group, period and metrics it shows.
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

  defp load_group_reads(%{assigns: assigns} = socket) do
    cond do
      not banner?(assigns) ->
        socket

      # One read at a time: a newer one doesn't stop ClickHouse running the
      # one before. A group picked while one runs waits for it, and then
      # whichever group is picked by then is read.
      not is_nil(assigns.group_reading) ->
        update(socket, :group_reads, &AsyncResult.loading/1)

      true ->
        read_group(socket, group_wanted(assigns))
    end
  end

  defp read_group(socket, nil), do: socket

  defp read_group(socket, {group, period, keys, pairs} = wanted) do
    product = socket.assigns.product

    socket
    |> assign(:group_reading, wanted)
    |> update(:group_reads, &AsyncResult.loading/1)
    |> start_async(:group_reads, fn ->
      %{
        period: period,
        spread: Outliers.spread(product, group, period, keys),
        lines: if(pairs == [], do: %{}, else: Outliers.lines(product, group, pairs, period))
      }
    end)
  end

  # The group, period and metrics the strips draw, and where outliers are
  # listed as found, each of the group's with the metric its row draws: its
  # furthest. Nil until outliers have been found.
  defp group_wanted(%{found: %AsyncResult{result: %{} = found}, outlier_group: group} = assigns)
       when not is_nil(group) do
    pairs =
      if assigns.outliers_live?,
        do: for(device <- HealthSignalsView.group_outliers(found, group), do: {device.id, hd(device.metrics).key}),
        else: []

    {group, found.period, OutliersView.strip_keys(found, group), pairs}
  end

  defp group_wanted(_assigns), do: nil

  # Outliers listed as found count in the rail beside the kinds kept as
  # detections, as not counting toward health: being unlike its peers
  # doesn't change a device's status until the peers detector keeps it.
  defp count_live_outliers(data, %{outliers_live?: true, found: found}) do
    count = live_outlier_count(found) || 0
    put_in(data, [:rail, :outlier], %{unhealthy: 0, warning: 0, none: count, suspected: 0, total: count})
  end

  defp count_live_outliers(data, _assigns), do: data

  # The rail's count of them once they're found, without reading the rest
  # of the tab again.
  defp recount_live_outliers(%{assigns: %{tab: :detections, detection_view: :open, detections: %{} = data}} = socket),
    do: assign(socket, :detections, count_live_outliers(data, socket.assigns))

  defp recount_live_outliers(socket), do: socket

  # The live list's rows (the group's outliers, narrowed by metric and
  # search) and its metric control's choices (All, then each family, with
  # how many of the group's outliers are out on it), worked out whenever
  # the outliers found, the group or the filters change, rather than on
  # every render.
  defp assign_outlier_list(%{assigns: %{detection_group: :live} = assigns} = socket) do
    outliers = assigns.found |> found_result() |> HealthSignalsView.group_outliers(assigns.outlier_group)
    counts = HealthSignalsView.family_counts(outliers)

    options =
      [{"all", "All", length(outliers)}] ++
        for family <- Outliers.families(),
            family != "other" or Map.has_key?(counts, family),
            do: {family, OutliersView.family_label(family), Map.get(counts, family, 0)}

    filters = %{metric: assigns.outlier_metric, search: assigns.detection_filters.search || ""}

    socket
    |> assign(:outlier_rows, HealthSignalsView.filter_outliers(outliers, filters))
    |> assign(:outlier_metric_options, options)
  end

  defp assign_outlier_list(socket), do: socket |> assign(:outlier_rows, []) |> assign(:outlier_metric_options, [])

  defp found_result(%AsyncResult{result: result}), do: result
  defp found_result(_found), do: nil

  defp live_outlier_count(%AsyncResult{result: %{devices: devices}}), do: length(devices)
  defp live_outlier_count(_found), do: nil

  # Each open anomaly's last day, while the Detections tab lists anomalies.
  defp start_last_day(%{assigns: %{tab: :detections, detection_view: :open} = assigns} = socket, now) do
    case listed_anomalies(assigns) do
      [] ->
        clear_last_day(socket)

      anomalies ->
        ids = Enum.map(anomalies, & &1.id)

        if fresh_last_day?(assigns, ids, now) do
          socket
        else
          product = assigns.product

          socket
          |> assign(:last_day, if(assigns.last_day_for == ids, do: assigns.last_day, else: :loading))
          |> assign(:last_day_for, ids)
          |> assign(:last_day_at, now)
          |> start_async(:last_day, fn -> {ids, Anomalies.last_day(product, anomalies, now)} end)
        end
    end
  end

  defp start_last_day(socket, _now), do: clear_last_day(socket)

  defp clear_last_day(socket) do
    socket
    |> assign(:last_day, %{})
    |> assign(:last_day_for, nil)
  end

  # The anomalies listed with anomalies picked: only then are their last
  # days drawn.
  defp listed_anomalies(%{detection_filters: %{kind: :anomaly}, detections: %{list: {:sections, sections}}}) do
    for {_section, %{rows: rows}} <- sections, %{detection: %{kind: :anomaly} = detection} <- rows, do: detection
  end

  defp listed_anomalies(_assigns), do: []

  defp fresh_last_day?(%{last_day_for: ids, last_day: last_day} = assigns, ids, now) when is_map(last_day) do
    DateTime.diff(now, assigns.last_day_at) < @last_day_fresh_for
  end

  defp fresh_last_day?(_assigns, _ids, _now), do: false

  defp days_param(params) do
    case Integer.parse(to_string(params["days"])) do
      {days, ""} -> if(days in History.periods(), do: days, else: History.default_period())
      _ -> History.default_period()
    end
  end

  # A device's Health tab links to its own group, as `peers_firmware` and
  # `peers_ram`.
  defp group_param(%{"peers_firmware" => firmware_uuid, "peers_ram" => ram})
       when is_binary(firmware_uuid) and is_binary(ram) do
    case Integer.parse(ram) do
      {ram_mb, ""} -> {firmware_uuid, ram_mb}
      _ -> nil
    end
  end

  defp group_param(_params), do: nil

  # What a kind is narrowed to: the firmware failing updates can't take, a
  # flapping connection's network, or any other kind's metric or alarm
  # name, whose length is counted in code points, as
  # `NervesHub.Devices.Alarms` counts it.
  defp detail_param(value, :update_failure), do: uuid_param(value)
  defp detail_param(value, :flapping), do: if(value in @interfaces, do: value)

  defp detail_param(value, _kind) do
    with text when is_binary(text) <- text_param(value) do
      if length(String.to_charlist(text)) <= @detail_max, do: text
    end
  end

  defp text_param(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> if String.valid?(text), do: text
    end
  end

  defp text_param(_value), do: nil

  defp atom_param(value, allowed), do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp patch_to(%{assigns: assigns} = socket, overrides), do: push_patch(socket, to: path_with(assigns, overrides))

  # The URL of the page as it is, with `overrides`.
  defp path_with(assigns, overrides) do
    params = Map.merge(current_params(assigns), overrides)

    # The group and metric belong to outliers, so another kind drops them.
    params =
      if params["kind"] == "outlier",
        do: params,
        else: Map.drop(params, ["peers_firmware", "peers_ram", "metric"])

    list_path(assigns, params)
  end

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
      flapping: kind_path(assigns, :flapping),
      update_failure: kind_path(assigns, :update_failure),
      anomaly: kind_path(assigns, :anomaly),
      outlier: kind_path(assigns, :outlier),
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
  # The Detections tab as it is, with `overrides`, for its links.
  def detections_path(assigns, overrides), do: path_with(assigns, overrides)

  @doc false
  # The Detections tab open on one kind.
  def kind_path(assigns, kind), do: list_path(assigns, %{"tab" => "detections", "kind" => Atom.to_string(kind)})

  @doc false
  # An Overview driver's detections on the Detections tab: its kind, and
  # its metric or alarm when it has one. Flapping connections and failing
  # updates are a row each, and the alarms that don't count are one row of
  # several names, so those open on the whole kind. Nil for a kind the tab
  # doesn't list for the member, and for outliers it lists as found, which
  # aren't the detections the row counts.
  def driver_path(assigns, %{kind: kind, key: key}) do
    cond do
      kind not in detection_kinds(assigns) ->
        nil

      kind == :outlier and assigns.outliers_live? ->
        nil

      true ->
        detail = if kind in [:threshold, :anomaly, :outlier, :alarm], do: key
        list_path(assigns, %{"tab" => "detections", "kind" => Atom.to_string(kind), "detail" => detail})
    end
  end

  @doc false
  def list_path(assigns, params) do
    scope = assigns.current_scope
    ~p"/org/#{scope.org}/#{scope.product}/health?#{compact(params)}"
  end

  # A tab's URL: its own filters don't carry over, but the History tab
  # keeps its period, so coming back to it doesn't read it again.
  defp tab_path(assigns, :overview), do: list_path(assigns, %{"tab" => "overview"})

  defp tab_path(assigns, :history),
    do: list_path(assigns, %{"tab" => "history", "days" => Integer.to_string(assigns.history_days)})

  defp tab_path(assigns, tab), do: list_path(assigns, %{"tab" => Atom.to_string(tab)})

  defp current_params(%{tab: :overview}), do: %{"tab" => "overview"}

  defp current_params(%{tab: :history} = assigns),
    do: %{"tab" => "history", "days" => Integer.to_string(assigns.history_days)}

  defp current_params(%{tab: :settings} = assigns) do
    %{"tab" => "settings", "section" => to_param(assigns.settings_section), "profile" => assigns.threshold_profile_id}
  end

  defp current_params(%{tab: :detections, detection_filters: filters} = assigns) do
    {firmware_uuid, ram_mb} = if filters.kind == :outlier, do: assigns.outlier_group || {nil, nil}, else: {nil, nil}

    %{
      "tab" => "detections",
      "kind" => kinds_param(filters.picked),
      "view" => if(assigns.detection_view == :ended, do: "ended"),
      "group" => if(assigns.detection_group not in [:detection, :live], do: to_param(assigns.detection_group)),
      "health" => to_param(filters.health),
      "detail" => filters.detail,
      "firmware" => filters.firmware,
      "search" => filters.search,
      "last" => with({uuid, key} <- assigns.failing_last, do: "#{uuid}:#{key}"),
      "metric" => assigns.outlier_metric,
      "peers_firmware" => firmware_uuid,
      "peers_ram" => ram_mb && Integer.to_string(ram_mb)
    }
  end

  defp to_param(nil), do: nil
  defp to_param(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp to_param(value), do: to_string(value)

  defp kinds_param([]), do: nil
  defp kinds_param(picked), do: Enum.map_join(picked, ",", &Atom.to_string/1)

  defp compact(params) do
    params
    |> Enum.reject(fn {key, value} ->
      value in [nil, ""] or
        {key, value} in [{"tab", "overview"}, {"days", Integer.to_string(History.default_period())}]
    end)
    |> Map.new()
  end

  ## What the template shows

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
  # The outliers listed with `group`'s strips over them.
  def group_path(assigns, group) do
    path_with(assigns, %{"peers_firmware" => group.firmware_uuid, "peers_ram" => Integer.to_string(group.ram_mb)})
  end

  @doc false
  # How many rules ignore alarms in the product, built-ins included.
  def ignored_alarm_rules(product),
    do: product |> HealthDetections.alarm_settings() |> HealthDetections.AlarmSettings.ignore_patterns() |> length()

  @doc false
  def outlier_health_path(scope, identifier), do: ~p"/org/#{scope.org}/#{scope.product}/devices/#{identifier}/health"

  @doc false
  # An outlier's line in the live list: its hours once the group's reads
  # for the period shown are in, else loading, or failed.
  def outlier_line(%AsyncResult{ok?: true, result: %{period: period, lines: lines}}, period, outlier),
    do: Map.get(lines, {outlier.id, hd(outlier.metrics).key}, [])

  def outlier_line(%AsyncResult{failed: failed, loading: nil}, _period, _outlier) when not is_nil(failed), do: :failed
  def outlier_line(_reads, _period, _outlier), do: :loading

  @doc false
  # What the header says over outliers listed as found.
  def live_outliers_summary(%AsyncResult{result: %{devices: devices, period: period}}) do
    window = if period == "7d", do: "over the last week", else: "over the last day"

    "#{count_noun(length(devices), "device", "devices")} unlike #{if length(devices) == 1, do: "its", else: "their"} peers #{window}"
  end

  def live_outliers_summary(%AsyncResult{failed: failed}) when not is_nil(failed),
    do: "The devices couldn’t be compared just now"

  def live_outliers_summary(_found), do: "Comparing each device with its peers…"

  @doc false
  def not_judged_text([{version, count} | rest]) do
    others = Enum.map_join(rest, fn {version, count} -> " and #{delimited(count)} to #{version}" end)
    "#{count_noun(count, "device", "devices")} updated to #{version}#{others} in the last day."
  end
end
