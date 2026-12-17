defmodule NervesHubWeb.Live.Product.HealthSignalsTest do
  use NervesHubWeb.ConnCase.Browser, async: true
  use Mimic

  import Ecto.Query, only: [where: 2]

  alias NervesHub.Accounts
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Anomalies.Metric
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.Devices.DeviceFirmware
  alias NervesHub.Firmwares.FirmwareMetadata
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  defp set_mode(product, mode), do: product |> Product.anomalies_changeset(mode) |> Repo.update!()

  defp anomaly(product, device, overrides \\ %{}) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    {:ok, anomaly} =
      Anomalies.suspect(
        product.id,
        Map.merge(
          %{
            device_id: device.id,
            key: "mem_used_mb",
            detector: "basic",
            detector_version: "1",
            started_at: DateTime.add(now, -2, :hour),
            detected_at: now,
            usual_low: 1150.0,
            typical: 1180.0,
            usual_high: 1210.0,
            latest: 1288.0,
            latest_at: now,
            peak: 1302.0,
            last_outside_at: now,
            firmware_uuid: nil
          },
          overrides
        )
      )

    anomaly
  end

  defp ended(product, device, reason, overrides \\ %{}) do
    %{id: id} = anomaly(product, device, overrides)
    {:ok, anomaly} = Anomalies.finish(id, reason, %{ended_at: DateTime.add(DateTime.utc_now(), -1, :hour)})
    anomaly
  end

  defp page_path(org, product), do: "/org/#{org.name}/#{product.name}/health"
  defp anomalies_path(org, product), do: page_path(org, product) <> "?tab=detections&kind=anomaly"
  defp ended_path(org, product), do: anomalies_path(org, product) <> "&view=ended"

  defp member(org, attrs) do
    user = Fixtures.user_fixture()
    {:ok, _} = Accounts.add_org_user(org, user, attrs)
    user
  end

  # Flapping connections are looked for wherever analytics is on, as it is in
  # tests, so a test of the page without them turns them off.
  defp without_flapping(_context) do
    stub(HealthDetections, :available?, fn -> false end)
    :ok
  end

  describe "where anomalies are off" do
    setup :without_flapping

    test "the page and its link hold health status alone while outliers are off too", context do
      %{conn: conn, org: org, product: product} = context
      product = product |> Ecto.Changeset.change(outliers_enabled: false) |> Repo.update!()

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices")
      |> assert_has("#nav-health-signals", text: "Health signals")
      |> visit(page_path(org, product))
      |> assert_has("#signal-tab-overview[aria-current=page]")
      |> assert_has("#health-figures")
      |> refute_has("#signal-tab-history")
      |> click_link("#signal-tab-detections", "Detections")
      |> assert_has("#detection-kind-threshold")
      |> refute_has("#detection-kind-anomaly")
      |> refute_has("#detection-kind-outlier")
      |> refute_has("#detection-kind-flapping")
    end

    test "the page holds the outliers beside health status", %{conn: conn, org: org, product: product} do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices")
      |> assert_has("#nav-health-signals", text: "Health signals")
      |> refute_has("#nav-health-signals", text: "open")
      |> visit(page_path(org, product))
      |> assert_has("h1", text: "Health signals")
      |> assert_has("#signal-tab-overview[aria-current=page]")
      |> refute_has("#health-signals-early-release")
      |> click_link("#signal-tab-detections", "Detections")
      |> assert_has("#detection-kind-outlier")
      |> refute_has("#detection-kind-anomaly")
    end

    test "its Settings tab offers to turn them on, and leaves them out of health status", context do
      %{conn: conn, org: org, product: product} = context

      conn
      |> visit(page_path(org, product) <> "?tab=settings&section=anomalies")
      |> assert_has("#settings-section-anomalies[aria-current=page]")
      |> assert_has("#settings-section-anomalies-count", text: "Off")
      |> assert_has("#anomalies-switch-form", text: "Watch for anomalies")
      |> refute_has("#anomalies-on[checked]")
      |> visit(page_path(org, product) <> "?tab=settings&section=health_status")
      |> assert_has("#health-status-settings", text: "An outlier, once confirmed,")
      |> refute_has("#health-status-settings", text: "An anomaly")
    end
  end

  test "the old Anomalies address leads here, keeping its query", %{conn: conn, org: org, product: product} do
    set_mode(product, :on)

    conn
    |> visit("/org/#{org.name}/#{product.name}/anomalies?tab=ended")
    |> assert_path(page_path(org, product), query_params: %{tab: "detections", kind: "anomaly", view: "ended"})
    |> assert_has("#detection-kind-anomaly[aria-pressed=true]")
    |> assert_has("#detections-ended[aria-current]")
  end

  describe "in preview" do
    setup %{product: product, device: device} do
      product = set_mode(product, :preview)
      anomaly(product, device)
      %{product: product}
    end

    test "members don't see it", %{conn: conn, org: org, product: product} do
      without_flapping(%{})

      conn
      |> visit(anomalies_path(org, product))
      |> assert_has("#signal-tab-detections[aria-current=page]")
      |> refute_has("#detection-kind-anomaly")
      |> assert_has("#detections-none-open")
      |> refute_has("#anomalies-preview")
      |> refute_has("#nav-health-signals", text: "open")
    end

    test "a server admin does, marked as a preview", %{conn: conn, user: user, org: org, product: product} do
      user |> Ecto.Changeset.change(server_role: :admin) |> Repo.update!()

      conn
      |> visit(anomalies_path(org, product))
      |> assert_has("#anomalies-preview", text: "only server admins see anomalies for this product")
      |> assert_has("#nav-health-signals", text: "1 open")
      |> assert_has("#detection-list [role=row]", text: "Memory anomaly")
    end
  end

  describe "where anomalies are on" do
    setup %{product: product} do
      %{product: set_mode(product, :on)}
    end

    test "is marked as an early release", %{conn: conn, org: org, product: product} do
      conn
      |> visit(page_path(org, product))
      |> assert_has("#health-signals-early-release a[href='https://github.com/nerves-hub/nerves_hub_web/issues']",
        text: "Early release"
      )
      |> assert_has("#health-signals-early-release [role=tooltip]",
        text: "Please leave all feedback in a GitHub issue."
      )
    end

    test "lists the open ones under their kind, with what each reads now", context do
      %{conn: conn, org: org, product: product, device: device} = context
      open = anomaly(product, device)
      recovered = ended(product, device, :recovered, %{key: "cpu_usage_percent", peak: 70.0})

      conn
      |> visit(page_path(org, product) <> "?tab=detections")
      |> assert_has("#nav-health-signals", text: "1 open")
      |> click_link("#detection-kind-anomaly", "Anomalies")
      |> assert_has("#detection-kind-anomaly[aria-pressed=true]", text: "1")
      |> assert_has("#detection-#{open.id}", text: device.identifier)
      |> assert_has("#detection-#{open.id}", text: "Memory anomaly")
      |> assert_has("#detection-#{open.id}", text: "1,288 MB now, usually 1,150–1,210 MB")
      |> assert_has("#detection-#{open.id}", text: "Suspected")
      |> refute_has("#detection-#{recovered.id}")
      |> assert_has("#detections-ended", text: "1")
      |> click_link("#detections-ended", "Ended")
      |> assert_has("#detection-#{recovered.id}", text: "Recovered")
      |> assert_has("#detection-#{recovered.id}", text: "70% at its peak")
      |> refute_has("#detection-#{open.id}")
    end

    test "says when nothing is open, even with some that ended", context do
      %{conn: conn, org: org, product: product, device: device} = context
      recovered = ended(product, device, :recovered)

      conn
      |> visit(anomalies_path(org, product))
      |> assert_has("#detections-none-open")
      |> refute_has("#detection-#{recovered.id}")
    end

    test "narrows to a metric and a device, and says when nothing matches", context do
      %{conn: conn, org: org, product: product, firmware: firmware, device: device} = context
      other = Fixtures.device_fixture(org, product, firmware, %{identifier: "kiosk-load"})
      memory = anomaly(product, device)
      load = anomaly(product, other, %{key: "load_5min", latest: 3.6, usual_low: 0.3, usual_high: 0.6})

      conn
      |> visit(anomalies_path(org, product))
      |> within("#detection-filters", &select(&1, "Metric", option: "Load (5 min) (1)"))
      |> assert_has("#detection-#{load.id}")
      |> refute_has("#detection-#{memory.id}")
      |> assert_path(page_path(org, product), query_params: %{tab: "detections", kind: "anomaly", detail: "load_5min"})
      |> within("#detection-filters", &select(&1, "Metric", option: "Any metric"))
      |> within("#detection-filters", &fill_in(&1, "Search devices", with: "kiosk"))
      |> assert_has("#detection-#{load.id}")
      |> refute_has("#detection-#{memory.id}")
      |> within("#detection-filters", &fill_in(&1, "Search devices", with: "nothing-like-it"))
      |> assert_has("#detections-no-matches")
    end

    test "lists the ended ones by day, saying how each ended", context do
      %{conn: conn, org: org, product: product, device: device} = context
      recovered = ended(product, device, :recovered)
      offline = ended(product, device, :offline, %{key: "disk_used_percentage", peak: 51.0})
      reset = ended(product, device, :reset, %{key: "load_5min", latest: 4.2})
      Repo.delete_all(Ecto.Query.where(DeviceFirmware, device_id: ^device.id))

      Repo.insert!(%DeviceFirmware{
        device_id: device.id,
        firmware_metadata: %FirmwareMetadata{
          uuid: Ecto.UUID.generate(),
          version: "3.0.0",
          product: "valid product",
          architecture: "x86_64",
          platform: "platform"
        },
        inserted_at: %{DateTime.add(reset.started_at, 60) | microsecond: {0, 6}}
      })

      conn
      |> visit(ended_path(org, product))
      |> assert_has("#detection-#{offline.id}", text: "Went offline")
      |> assert_has("#detection-#{recovered.id}", text: "Recovered")
      |> assert_has("#detection-#{reset.id}", text: "Updated to 3.0.0")
    end

    test "dismisses one with a note", %{conn: conn, org: org, product: product, device: device} do
      %{id: id} = anomaly(product, device)

      conn
      |> visit(anomalies_path(org, product))
      |> unwrap(&(&1 |> element("#detection-#{id}-dismiss") |> render_click()))
      |> assert_has("#detection-dismiss", text: "Dismiss Memory anomaly?")
      |> assert_has("#detection-dismiss", text: device.identifier)
      |> within("#detection-dismiss-form", fn session ->
        session
        |> choose("Expected change", exact: false)
        |> fill_in("Note", with: "New cache size")
      end)
      |> click_button("#detection-dismiss button[form=detection-dismiss-form]", "Dismiss")
      |> assert_has("div", text: "Memory anomaly dismissed.")
      |> refute_has("#detection-#{id}")
      |> click_link("#detections-ended", "Ended")
      |> assert_has("#detection-#{id}", text: "Dismissed")
      |> assert_has("#detection-#{id}", text: "Expected change")

      assert %Anomaly{end_reason: :dismissed, feedback: :expected, note: "New cache size"} = Repo.get!(Anomaly, id)
    end

    test "says whether one was useful, once", %{conn: conn, org: org, product: product, device: device} do
      %{id: id} = ended(product, device, :recovered)

      conn
      |> visit(ended_path(org, product))
      |> click_button("#detection-#{id}-rate button", "Useful")
      |> assert_has("#detection-#{id}", text: "Useful")
      |> refute_has("#detection-#{id}-useful")

      assert %Anomaly{rating: :useful} = Repo.get!(Anomaly, id)

      assert AuditLog
             |> where(resource_id: ^device.id, kind: :anomaly_useful)
             |> Repo.exists?()
    end

    test "a viewer can read them but neither dismiss nor rate one", context do
      %{org: org, product: product, device: device} = context
      open = anomaly(product, device)
      recovered = ended(product, device, :recovered, %{key: "cpu_usage_percent"})
      viewer = member(org, %{role: :view})

      session =
        viewer
        |> signed_in_conn()
        |> visit(anomalies_path(org, product))
        |> assert_has("#detection-#{open.id}")
        |> refute_has("#detection-#{open.id}-dismiss")
        |> click_link("#detections-ended", "Ended")
        |> assert_has("#detection-#{recovered.id}")
        |> refute_has("#detection-#{recovered.id}-useful")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(
                 unwrap(session, &render_click(&1, "rate", %{"id" => "#{recovered.id}", "rating" => "useful"}))
               )

      assert %Anomaly{rating: nil} = Repo.get!(Anomaly, recovered.id)
    end

    test "a member limited to tagged devices sees only theirs", context do
      %{org: org, product: product, firmware: firmware, device: untagged} = context
      tagged = Fixtures.device_fixture(org, product, firmware, %{tags: ["support"]})
      hidden = anomaly(product, untagged)
      shown = anomaly(product, tagged)
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      limited = member(org, %{org_role_id: role.id})

      limited
      |> signed_in_conn()
      |> visit(anomalies_path(org, product))
      |> assert_has("#nav-health-signals", text: "1 open")
      |> assert_has("#detection-#{shown.id}")
      |> refute_has("#detection-#{hidden.id}")
    end
  end

  describe "the Settings tab" do
    setup %{product: product} do
      %{product: set_mode(product, :on)}
    end

    defp settings_path(org, product), do: page_path(org, product) <> "?tab=settings&section=anomalies"

    # The tab reads what each metric did last week in tasks.
    defp settled(session), do: unwrap(session, &render_async/1)

    defp keys(product), do: product |> Repo.reload!() |> Anomalies.metrics() |> Enum.map(&{&1.key, &1.direction})

    test "lists the metrics watched, which a viewer only reads", %{org: org, product: product} do
      viewer = member(org, %{role: :view})

      session =
        viewer
        |> signed_in_conn()
        |> visit(page_path(org, product))
        |> click_link("#signal-tab-settings", "Settings")
        |> click_link("#settings-section-anomalies", "Anomalies")
        |> settled()
        |> assert_path(page_path(org, product), query_params: %{tab: "settings", section: "anomalies"})
        |> assert_has("#anomaly-metric-0", text: "CPU")
        |> assert_has("#anomaly-metric-0", text: "Rises")
        |> assert_has("#anomaly-metric-0", text: "5%")
        |> assert_has("#anomaly-metric-3", text: "Memory")
        |> assert_has("#anomaly-metric-3", text: "50 MB")
        |> assert_has("#anomaly-metric-3", text: "Not reported last week")
        |> assert_has("#anomaly-settings", text: "learned from its last 7 days")
        |> assert_has("#anomalies-how", text: "suspected after 45 minutes")
        |> assert_has("#anomalies-how", text: "confirmed after 12 hours")
        |> refute_has("#anomaly-add-metric")
        |> refute_has("#anomaly-metrics input[type=text]")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(
                 unwrap(session, fn view ->
                   view |> with_target("#anomaly-settings") |> render_click("remove", %{"key" => "cpu_usage_percent"})
                 end)
               )

      assert product |> Repo.reload!() |> Map.fetch!(:anomaly_metrics_version) == 0
    end

    test "a member who may changes a metric and removes another, after saying what that ends", context do
      %{conn: conn, org: org, product: product, device: device} = context
      open = anomaly(product, device, %{key: "load_15min"})

      conn
      |> visit(settings_path(org, product))
      |> settled()
      |> assert_has("#anomalies-ranges", text: "Usual ranges not worked out yet")
      |> refute_has("#anomaly-metrics-save")
      |> unwrap(fn view ->
        view
        |> form("#anomaly-metrics", %{
          "metrics" => %{"0" => %{"direction" => "down", "min_change" => "8"}, "3" => %{"min_change" => "1,200"}}
        })
        |> render_change()
      end)
      |> unwrap(
        &(&1
          |> element("#anomaly-metric-2 button[aria-label='Remove Load average (15 min)']")
          |> render_click())
      )
      |> assert_has("#anomaly-metrics-save", text: "4 unsaved changes")
      |> assert_has("#anomaly-metrics-save", text: "CPU now alerts when it falls")
      |> unwrap(&(&1 |> form("#anomaly-metrics") |> render_submit()))
      |> assert_has("#anomaly-metrics-confirm", text: "CPU now alerts when it falls")
      |> assert_has("#anomaly-metrics-confirm", text: "Alerts when it falls at least 8% below a device’s usual range.")
      |> assert_has("#anomaly-metrics-confirm", text: "Memory minimum change 50 MB → 1,200 MB")
      |> assert_has("#anomaly-metrics-confirm", text: "Load average (15 min) removed")
      |> assert_has("#anomaly-metrics-confirm", text: "Its open anomaly ends, and shows under Ended as switched off.")
      |> unwrap(&(&1 |> element("#anomaly-metrics-save-confirm") |> render_click()))
      |> assert_has("[role=alert]", text: "Saved.")
      |> refute_has("#anomaly-metrics-confirm")
      |> refute_has("#anomaly-metrics-save")
      |> assert_has("#anomaly-metric-0", text: "CPU")
      |> refute_has("#anomaly-metrics", text: "Load average (15 min)")

      product = Repo.reload!(product)
      assert product.anomaly_metrics_version == 1

      assert %Metric{direction: :down, min_change: 8.0, resolution: 1.0} =
               Enum.find(Anomalies.metrics(product), &(&1.key == "cpu_usage_percent"))

      assert %Metric{min_change: 1200.0, resolution: 25.0} =
               Enum.find(Anomalies.metrics(product), &(&1.key == "mem_used_mb"))

      assert keys(product) == [
               {"cpu_usage_percent", :down},
               {"load_5min", :up},
               {"mem_used_mb", :up},
               {"disk_used_percentage", :up}
             ]

      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, open.id)
    end

    test "adds a metric its devices reported, once last week's readings show it moves", context do
      %{conn: conn, org: org, product: product, device: device, firmware: firmware} = context
      seconds = DateTime.to_unix(DateTime.utc_now())
      until = DateTime.from_unix!(seconds - rem(seconds, 900))

      Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 100, fn quarter ->
        %{"wifi_rssi" => -60 - rem(quarter, 2) * 10, "bytes_sent" => (100 - quarter) * 1000, "load_5min" => 0.5}
      end)

      conn
      |> visit(settings_path(org, product))
      |> settled()
      |> assert_has("#anomaly-metric-1", text: "Didn’t move on any device last week")
      |> unwrap(&(&1 |> element("#anomaly-add-metric") |> render_click()))
      |> settled()
      |> assert_has("#anomaly-add-picker [role=option]", text: "wifi_rssi")
      |> unwrap(&(&1 |> element("#anomaly-add-picker [role=option]", "bytes_sent") |> render_click()))
      |> settled()
      |> assert_has("#anomaly-add-check", text: "It can’t be watched")
      |> assert_has("#anomaly-add-check", text: "running total")
      |> assert_has("#anomaly-add [type=submit][disabled]", text: "Add metric")
      |> assert_has("#anomaly-add-min-change[value='']")
      |> unwrap(&(&1 |> element("#anomaly-add-picker-toggle") |> render_click()))
      |> unwrap(&(&1 |> element("#anomaly-add-picker [role=option]", "wifi_rssi") |> render_click()))
      |> settled()
      |> assert_has("#anomaly-add-check", text: "It has a usual range to watch")
      |> assert_has("#anomaly-add-check", text: "within ranges about 10 wide")
      |> assert_has("#anomaly-add-min-change[value='10']")
      |> unwrap(&(&1 |> form("#anomaly-add-form", %{"direction" => "down"}) |> render_change()))
      |> unwrap(&(&1 |> form("#anomaly-add-form") |> render_submit()))
      |> refute_has("#anomaly-add")
      |> assert_has("#anomaly-metric-5", text: "wifi_rssi")
      |> assert_has("#anomaly-metric-5", text: "Not saved")
      |> assert_has("#anomaly-metric-5", text: "About 10 wide")
      |> unwrap(&(&1 |> form("#anomaly-metrics") |> render_submit()))
      |> assert_has("#anomaly-metrics-confirm", text: "wifi_rssi added")
      |> assert_has("#anomaly-metrics-confirm", text: "Alerts when it falls at least 10 below a device’s usual range.")
      |> unwrap(&(&1 |> element("#anomaly-metrics-save-confirm") |> render_click()))
      |> assert_has("[role=alert]", text: "Saved.")

      assert %Metric{direction: :down, min_change: 10.0, resolution: 0.65, step: 0.65} =
               product |> Repo.reload!() |> Anomalies.metrics() |> Enum.find(&(&1.key == "wifi_rssi"))
    end

    test "gives an added metric its step back once its minimum change is raised", context do
      %{conn: conn, user: user, org: org, product: product} = context

      # Saved with a minimum change under its step, which held its resolution to it.
      {:ok, product} =
        Anomalies.save_metrics(
          product,
          [%{key: "wifi_rssi", direction: :down, resolution: 0.5, min_change: 0.5, step: 1.0}],
          user
        )

      conn
      |> visit(settings_path(org, product))
      |> settled()
      |> unwrap(&(&1 |> form("#anomaly-metrics", %{"metrics" => %{"0" => %{"min_change" => "6"}}}) |> render_change()))
      |> unwrap(&(&1 |> form("#anomaly-metrics") |> render_submit()))
      |> unwrap(&(&1 |> element("#anomaly-metrics-save-confirm") |> render_click()))
      |> assert_has("[role=alert]", text: "Saved.")

      assert [%Metric{key: "wifi_rssi", min_change: 6.0, resolution: 1.0, step: 1.0}] =
               product |> Repo.reload!() |> Anomalies.metrics()
    end

    test "refuses a save over one made since the draft began", %{conn: conn, user: user, org: org, product: product} do
      session =
        conn
        |> visit(settings_path(org, product))
        |> settled()
        |> unwrap(&(&1 |> element("#anomaly-metric-4 button[aria-label='Remove Disk']") |> render_click()))
        |> unwrap(&(&1 |> form("#anomaly-metrics") |> render_submit()))

      {:ok, _product} =
        Anomalies.save_metrics(
          product,
          [%{key: "cpu_usage_percent", direction: :up, resolution: 1.0, min_change: 9.0}],
          user
        )

      session
      |> unwrap(&(&1 |> element("#anomaly-metrics-save-confirm") |> render_click()))
      |> assert_has("[role=alert]", text: "Someone else saved changes to this list.")
      |> assert_has("#anomaly-metrics-save", text: "Disk removed")
      |> unwrap(&(&1 |> element("#anomaly-metrics-save button", "Discard") |> render_click()))
      |> refute_has("#anomaly-metrics-save")
      |> assert_has("#anomaly-metric-0", text: "CPU")
      |> refute_has("#anomaly-metric-1")

      assert keys(product) == [{"cpu_usage_percent", :up}]
    end

    test "says how far the usual ranges have got", %{conn: conn, user: user, org: org, product: product} do
      :ok = Anomalies.record_ranges(product.id, "basic", 0)

      session =
        conn
        |> visit(settings_path(org, product))
        |> assert_has("#anomalies-ranges", text: "Usual ranges updated today at")
        |> assert_has("#anomalies-ranges", text: "with these settings")

      {:ok, _product} =
        Anomalies.save_metrics(
          product,
          [%{key: "cpu_usage_percent", direction: :up, resolution: 1.0, min_change: 9.0}],
          user
        )

      session
      |> unwrap(fn view ->
        send(view.pid, :refresh)
        render(view)
      end)
      |> assert_has("#anomalies-ranges", text: "Working out usual ranges with the new settings")
      |> assert_has("#anomaly-metric-0 input[value='9']")
      |> refute_has("#anomaly-metric-1")
    end

    test "a server admin changes it while the product is in preview", %{org: org, product: product} do
      admin = member(org, %{role: :view})
      admin |> Ecto.Changeset.change(server_role: :admin) |> Repo.update!()

      admin
      |> signed_in_conn()
      |> visit(settings_path(org, set_mode(product, :preview)))
      |> settled()
      |> unwrap(&(&1 |> element("#anomaly-metric-4 button[aria-label='Remove Disk']") |> render_click()))
      |> unwrap(&(&1 |> form("#anomaly-metrics") |> render_submit()))
      |> unwrap(&(&1 |> element("#anomaly-metrics-save-confirm") |> render_click()))
      |> assert_has("[role=alert]", text: "Saved.")

      refute {"disk_used_percentage", :up} in keys(product)

      # Once it's on, the list is the product's members' to change.
      admin
      |> signed_in_conn()
      |> visit(settings_path(org, set_mode(Repo.reload!(product), :on)))
      |> assert_has("#anomaly-metric-0", text: "CPU")
      |> refute_has("#anomaly-add-metric")
    end

    test "a member limited to tagged devices reads it without last week's ranges", %{org: org, product: product} do
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})

      org
      |> member(%{org_role_id: role.id})
      |> signed_in_conn()
      |> visit(settings_path(org, product))
      |> settled()
      |> assert_has("#anomaly-metric-0", text: "CPU")
      |> refute_has("#anomaly-metrics [role=columnheader]", text: "Usual range last week")
      |> refute_has("#anomaly-metric-0", text: "Not reported last week")
      |> refute_has("#anomaly-add-metric")
    end
  end

  describe "a metric watched for a fall" do
    setup %{product: product, user: user} do
      signal = %{key: "wifi_rssi", direction: :down, resolution: 1.0, min_change: 6.0}
      {:ok, product} = product |> set_mode(:on) |> Anomalies.save_metrics([signal], user)

      %{product: product}
    end

    test "ended at its lowest", %{conn: conn, org: org, product: product, device: device} do
      fall =
        ended(product, device, :recovered, %{
          key: "wifi_rssi",
          direction: :down,
          usual_low: -62.0,
          typical: -58.0,
          usual_high: -55.0,
          latest: -74.0,
          peak: -78.0
        })

      conn
      |> visit(ended_path(org, product))
      |> assert_has("#detection-#{fall.id}", text: "-78 at its lowest")
    end
  end
end
