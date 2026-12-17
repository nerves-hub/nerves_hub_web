defmodule NervesHubWeb.Live.Product.HealthSignalsSettingsSwitchesTest do
  # The Settings tab's Outliers section, and the switch at the top of its
  # Anomalies section. Readings are kept to the test's own product, so
  # nothing needs clearing.
  use NervesHubWeb.ConnCase.Browser, async: true
  use Mimic

  alias NervesHub.Accounts
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Anomalies.PeersDetector
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.Insights.Outliers
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  # Twelve 2 GB devices that agree, the busy one pinned at 80% CPU, and one
  # whose Wi-Fi is far weaker than the rest: a metric of the product's own,
  # which the defaults don't compare.
  setup %{org: org, product: product, firmware: firmware, device: busy} do
    now = DateTime.utc_now()
    peers = for _ <- 1..12, do: Fixtures.device_fixture(org, product, firmware)
    weak = Fixtures.device_fixture(org, product, firmware)

    for {peer, i} <- Enum.with_index(peers), do: record(peer, firmware.uuid, now, 10.0 + i * 0.1, -50.0 - i * 0.1)
    record(busy, firmware.uuid, now, 80.0, -50.0)
    record(weak, firmware.uuid, now, 10.0, -90.0)

    # Flapping connections would show a section of their own.
    stub(HealthDetections, :available?, fn -> false end)

    %{busy: busy, weak: weak, now: now}
  end

  defp outliers_path(org, product), do: "/org/#{org.name}/#{product.name}/health?tab=settings&section=outliers"
  defp anomalies_path(org, product), do: "/org/#{org.name}/#{product.name}/health?tab=settings&section=anomalies"

  # The page finds the outliers, and the section checks a metric, in tasks.
  # The page reads ClickHouse in several tasks, which can take longer than
  # render_async's default 100ms on a busy runner.
  defp settled(session), do: unwrap(session, &render_async(&1, 2_000))

  defp row(id), do: "[id='outlier-metric-#{id}']"

  defp member(org, attrs) do
    user = Fixtures.user_fixture()
    {:ok, _} = Accounts.add_org_user(org, user, attrs)
    user
  end

  defp set_mode(product, mode), do: product |> Product.anomalies_changeset(mode) |> Repo.update!()

  describe "the Outliers section" do
    test "lists the default families, with what each flagged, which a viewer only reads", %{org: org, product: product} do
      viewer = member(org, %{role: :view})

      session =
        viewer
        |> signed_in_conn()
        |> visit(outliers_path(org, product))
        |> settled()
        |> assert_has("#settings-section-outliers[aria-current=page]")
        |> assert_has("#settings-section-outliers-count", text: "5 metrics")
        |> assert_has("#outlier-settings h2", text: "Outliers")
        |> assert_has("#outliers-enabled[checked][disabled]")
        |> assert_has(row("family:cpu"), text: "CPU")
        |> assert_has(row("family:cpu"), text: "cpu_usage_percent")
        |> assert_has(row("family:cpu"), text: "1 of 14 devices · 7.1%")
        |> assert_has(row("family:memory"), text: "0 of 14 devices · 0.0%")
        |> refute_has(row("key:wifi_rssi"))
        |> assert_has("#outliers-how", text: "mem_size_mb")
        |> assert_has("#outliers-counts-toward-health", text: "Doesn’t count")
        |> refute_has("#outliers-add-metric")
        |> refute_has("#outlier-metrics button[aria-label^='Remove']")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(
                 unwrap(session, fn view ->
                   view |> with_target("#outlier-settings") |> render_click("remove", %{"row" => "family:cpu"})
                 end)
               )

      assert Repo.reload!(product).outlier_metrics == []
    end

    test "adds a metric of the product's own once it's checked against last week",
         %{org: org, product: product} = ctx do
      ctx.conn
      |> visit(outliers_path(org, product))
      |> settled()
      |> assert_has("#outlier-metrics", text: "5 of 10")
      |> click_button("#outliers-add-metric", "Add metric")
      |> settled()
      |> assert_has("#outliers-add h2", text: "Add a metric")
      |> assert_has("#outliers-add-confirm[disabled]")
      |> assert_has("#outliers-add-picker", text: "Already compared")
      |> refute_has("#outliers-add-picker", text: "mem_size_mb")
      |> click_button("[id='outliers-pick-key:wifi_rssi']", "wifi_rssi")
      |> settled()
      |> assert_has("#outliers-add-check", text: "Its devices can be compared")
      |> assert_has("#outliers-add", text: "Reported by 14 of 14 devices last week.")
      |> click_button("#outliers-add-confirm", "Add metric")
      |> refute_has("#outliers-add")
      |> assert_has(row("key:wifi_rssi"), text: "added")
      |> assert_has(row("key:wifi_rssi"), text: "Would have flagged 1 of 14 devices last week")
      |> assert_has("#outliers-unsaved", text: "1 unsaved change")
      |> assert_has("#outliers-if-you-save",
        text: "Wifi rssi, added, is compared from the next hourly check; last week it would have flagged 1 device."
      )
      |> unwrap(&(&1 |> form("#outlier-settings-form") |> render_submit()))
      |> settled()
      |> assert_has("[role=alert]", text: "Saved. Devices are compared on these metrics from now on.")
      |> refute_has("#outliers-unsaved")
      |> assert_has("#settings-section-outliers-count", text: "6 metrics")
      |> assert_has(row("key:wifi_rssi"), text: "1 of 14 devices")

      assert Repo.reload!(product).outlier_metrics == Outliers.default_metrics() ++ ["wifi_rssi"]
    end

    # The task that fails logs its exit.
    @tag :capture_log
    test "reads a metric's last week once, however often it's picked, and again only to retry a failed check",
         %{conn: conn, org: org, product: product} do
      expect(Outliers, :last_week, fn _product, _metrics, _now -> raise "ClickHouse is away" end)

      expect(Outliers, :last_week, fn product, metrics, now ->
        call_original(Outliers, :last_week, [product, metrics, now])
      end)

      # A third read would fail too, showing it couldn't be checked.
      conn
      |> visit(outliers_path(org, product))
      |> settled()
      |> click_button("#outliers-add-metric", "Add metric")
      |> settled()
      |> click_button("[id='outliers-pick-key:wifi_rssi']", "wifi_rssi")
      |> settled()
      |> assert_has("#outliers-add-check", text: "It couldn’t be checked")
      |> click_button("#outliers-add-check button", "Try again")
      |> settled()
      |> assert_has("#outliers-add-check", text: "Its devices can be compared")
      |> unwrap(&(&1 |> with_target("#outlier-settings") |> render_click("retry-check", %{})))
      |> click_button("#outliers-add-picker-toggle", "")
      |> click_button("[id='outliers-pick-key:wifi_rssi']", "wifi_rssi")
      |> settled()
      |> assert_has("#outliers-add-check", text: "Its devices can be compared")

      verify!()
    end

    test "won't add a metric no group of ten reported", %{conn: conn, org: org, product: product, weak: weak, now: now} do
      Fixtures.hourly_metrics_fixture(weak, "other-build", now, 8, %{"soil_moisture" => 40.0})

      conn
      |> visit(outliers_path(org, product))
      |> settled()
      |> click_button("#outliers-add-metric", "Add metric")
      |> settled()
      |> click_button("[id='outliers-pick-key:soil_moisture']", "soil_moisture")
      |> settled()
      |> assert_has("#outliers-add-check", text: "It can’t be compared")
      |> assert_has("#outliers-add-confirm[disabled]")
    end

    test "removing a family says which open outliers it ends, and saving ends them", context do
      %{conn: conn, org: org, product: product, now: now} = context
      product = set_mode(product, :on)
      {:ok, %{raised: 1}} = PeersDetector.check(product.id, now)
      [%{id: id, key: "cpu_usage_percent"}] = Anomalies.open_for_product(product.id, "peers")

      conn
      |> visit(outliers_path(org, product))
      |> settled()
      |> assert_has("#outliers-switch-line",
        text: "Turning it off ends the open outlier and takes peers off every page."
      )
      |> refute_has("#outliers-if-you-save")
      |> click_button(row("family:cpu") <> " button[aria-label='Remove CPU']", "")
      |> refute_has(row("family:cpu"))
      |> assert_has("#outliers-unsaved", text: "1 unsaved change")
      |> assert_has("#outliers-if-you-save-open", text: "was 1")
      |> assert_has("#outliers-if-you-save", text: "CPU, removed, has 1 open outlier, which ends as switched off.")
      |> unwrap(&(&1 |> form("#outlier-settings-form") |> render_submit()))
      |> settled()
      |> assert_has("[role=alert]", text: "Saved.")
      |> assert_has("#settings-section-outliers-count", text: "4 metrics")

      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, id)
      refute "cpu_usage_percent" in Outliers.metrics(Repo.reload!(product))
    end

    test "Discard puts back what's saved", %{conn: conn, org: org, product: product} do
      conn
      |> visit(outliers_path(org, product))
      |> settled()
      |> click_button(row("family:disk") <> " button[aria-label='Remove Disk']", "")
      |> refute_has(row("family:disk"))
      |> click_button("#outlier-settings button", "Discard")
      |> assert_has(row("family:disk"))
      |> refute_has("#outliers-unsaved")
    end

    test "a draft begun before someone else saved is refused, and Discard shows theirs", context do
      %{conn: conn, org: org, product: product, user: user} = context

      session =
        conn
        |> visit(outliers_path(org, product))
        |> settled()
        |> click_button(row("family:disk") <> " button[aria-label='Remove Disk']", "")

      {:ok, _saved} =
        Anomalies.save_outliers(product, %{enabled: true, metrics: Outliers.default_metrics() ++ ["wifi_rssi"]}, user)

      session
      |> unwrap(&(&1 |> form("#outlier-settings-form") |> render_submit()))
      |> assert_has("[role=alert]", text: "Someone else saved changes to these settings. Discard yours to see theirs.")
      |> click_button("#outlier-settings button", "Discard")
      |> assert_has(row("key:wifi_rssi"))
      |> assert_has(row("family:disk"))

      assert "wifi_rssi" in Outliers.metrics(Repo.reload!(product))
      assert "disk_used_percentage" in Outliers.metrics(Repo.reload!(product))
    end

    test "a refused save takes outliers off the page if someone else turned them off", context do
      %{conn: conn, org: org, product: product, user: user} = context

      session =
        conn
        |> visit(outliers_path(org, product))
        |> settled()
        |> assert_has("#settings-section-outliers-count", text: "5 metrics")
        |> click_button(row("family:disk") <> " button[aria-label='Remove Disk']", "")

      {:ok, _saved} = Anomalies.save_outliers(product, %{enabled: false, metrics: Outliers.default_metrics()}, user)

      session
      |> unwrap(&(&1 |> form("#outlier-settings-form") |> render_submit()))
      |> assert_has("[role=alert]", text: "Someone else saved changes to these settings.")
      |> assert_has("#settings-section-outliers-count", text: "Off")
      |> click_link("#signal-tab-detections", "Detections")
      |> refute_has("#detection-kind-outlier")
    end

    test "turning it off asks first, and Cancel keeps it on", %{conn: conn, org: org, product: product} do
      session =
        conn
        |> visit(outliers_path(org, product))
        |> settled()
        |> unwrap(&(&1 |> form("#outlier-settings-form", %{"outliers" => %{"enabled" => "false"}}) |> render_change()))
        |> refute_has("#outliers-enabled[checked]")
        |> assert_has("#outlier-settings-form", text: "was on")
        |> assert_has("#outlier-metrics", text: "Nothing is compared while it’s off")
        |> assert_has("#outliers-if-you-save", text: "No device is compared with its peers, on any page")
        |> unwrap(&(&1 |> form("#outlier-settings-form") |> render_submit()))
        |> assert_has("#outliers-off-confirm h2", text: "Turn off outliers for #{product.name}?")
        |> assert_has("#outliers-off-confirm li", text: "Needs attention lists no outliers")
        |> unwrap(&(&1 |> with_target("#outlier-settings") |> render_click("cancel-save", %{})))
        |> refute_has("#outliers-off-confirm")

      assert Repo.reload!(product).outliers_enabled

      session
      |> unwrap(&(&1 |> form("#outlier-settings-form") |> render_submit()))
      |> click_button("#outliers-off-confirm-save", "Turn off outliers")
      |> assert_has("[role=alert]", text: "Saved. Outliers are off for this product.")
      |> assert_has("#settings-section-outliers-count", text: "Off")
      |> assert_has("#outliers-switch-line", text: "Turning it on compares devices again at the next hourly check.")
      |> click_link("#signal-tab-detections", "Detections")
      |> refute_has("#detection-kind-outlier")

      refute Repo.reload!(product).outliers_enabled
    end

    test "turning it off while the page is still finding outliers", %{conn: conn, org: org, product: product} do
      stub(Outliers, :find, fn product, period ->
        Process.sleep(300)
        call_original(Outliers, :find, [product, period])
      end)

      conn
      |> visit(outliers_path(org, product))
      |> unwrap(&(&1 |> form("#outlier-settings-form", %{"outliers" => %{"enabled" => "false"}}) |> render_change()))
      |> unwrap(&(&1 |> form("#outlier-settings-form") |> render_submit()))
      |> click_button("#outliers-off-confirm-save", "Turn off outliers")
      |> settled()
      |> assert_has("[role=alert]", text: "Saved. Outliers are off for this product.")
      |> click_link("#signal-tab-detections", "Detections")
      |> refute_has("#detection-kind-outlier")
      |> refute_has("#peers-banner")
    end

    test "turning it back on doesn't ask", %{conn: conn, org: org, product: product} do
      product = product |> Ecto.Changeset.change(outliers_enabled: false) |> Repo.update!()

      conn
      |> visit(outliers_path(org, product))
      |> settled()
      |> assert_has("#settings-section-outliers-count", text: "Off")
      |> unwrap(&(&1 |> form("#outlier-settings-form", %{"outliers" => %{"enabled" => "true"}}) |> render_change()))
      |> assert_has("#outliers-if-you-save", text: "Devices are compared with their peers again on every page")
      |> unwrap(&(&1 |> form("#outlier-settings-form") |> render_submit()))
      |> settled()
      |> refute_has("#outliers-off-confirm")
      |> assert_has("[role=alert]", text: "Saved. Devices are compared on these metrics from now on.")
      |> click_link("#signal-tab-detections", "Detections")
      |> assert_has("#detection-kind-outlier")

      assert Repo.reload!(product).outliers_enabled
    end

    test "isn't there for a member who sees only some devices", %{org: org, product: product} do
      role = Fixtures.org_role_fixture(org, %{device_tags: ["fleet"]})
      limited = member(org, %{org_role_id: role.id})

      limited
      |> signed_in_conn()
      |> visit(outliers_path(org, product))
      |> refute_has("#settings-section-outliers")
      |> refute_has("#outlier-settings")
    end
  end

  describe "the Anomalies section's switch" do
    test "turning it on asks first, then watches the product", %{conn: conn, org: org, product: product} do
      conn
      |> visit(anomalies_path(org, product))
      |> settled()
      |> assert_has("#settings-section-anomalies-count", text: "Off")
      |> assert_has("#anomalies-switch-form", text: "Watch for anomalies")
      |> assert_has("#anomalies-switch-early-release")
      |> assert_has("#anomalies-watch", text: "climbing above a device’s usual range")
      |> refute_has("#anomalies-on[checked]")
      |> refute_has("#anomalies-if-you-save")
      |> unwrap(&(&1 |> form("#anomalies-switch-form", %{"anomalies" => %{"on" => "true"}}) |> render_change()))
      |> assert_has("#anomalies-on[checked]")
      |> assert_has("#anomalies-switch-form", text: "was off")
      |> assert_has("#anomalies-if-you-save", text: "Each device’s usual ranges are worked out straight away")
      |> assert_has("#anomaly-metrics-save", text: "watching for anomalies turned on")
      |> unwrap(&(&1 |> form("#anomaly-metrics") |> render_submit()))
      |> assert_has("#anomaly-metrics-confirm h2", text: "Watch for anomalies in #{product.name}?")
      |> click_button("#anomaly-metrics-save-confirm", "Turn on")
      |> assert_has("[role=alert]", text: "Watching for anomalies.")
      |> assert_has("#anomalies-on[checked]")
      |> refute_has("#anomaly-metrics-save")

      assert Repo.reload!(product).anomalies == :on
    end

    test "keeps the list it saved when the switch is then refused", %{conn: conn, org: org, product: product} do
      session =
        conn
        |> visit(anomalies_path(org, product))
        |> settled()
        |> unwrap(&(&1 |> element("#anomaly-metric-4 button[aria-label='Remove Disk']") |> render_click()))
        |> unwrap(&(&1 |> form("#anomalies-switch-form", %{"anomalies" => %{"on" => "true"}}) |> render_change()))
        |> unwrap(&(&1 |> form("#anomaly-metrics") |> render_submit()))

      # A server admin tries the product in preview meanwhile.
      {:ok, _preview} = Anomalies.set_preview(product, :preview)

      session
      |> click_button("#anomaly-metrics-save-confirm", "Turn on")
      |> assert_has("[role=alert]",
        text: "A server admin is trying this product in preview, so anomalies can't be turned on here."
      )
      |> assert_has("#anomaly-metric-3", text: "Memory")
      |> refute_has("#anomaly-metric-4")
      |> refute_has("#anomaly-metrics-save")

      product = Repo.reload!(product)
      assert product.anomalies == :preview
      refute "disk_used_percentage" in Enum.map(Anomalies.metrics(product), & &1.key)
    end

    test "turning it off asks first, and Cancel leaves it on", %{conn: conn, org: org, product: product} do
      product = set_mode(product, :on)

      session =
        conn
        |> visit(anomalies_path(org, product))
        |> settled()
        |> assert_has("#anomalies-on[checked]")
        |> unwrap(&(&1 |> form("#anomalies-switch-form", %{"anomalies" => %{"on" => "false"}}) |> render_change()))
        |> unwrap(&(&1 |> form("#anomaly-metrics") |> render_submit()))
        |> assert_has("#anomaly-metrics-confirm h2", text: "Stop watching for anomalies?")
        |> unwrap(&(&1 |> with_target("#anomaly-settings") |> render_click("cancel-save", %{})))
        |> refute_has("#anomaly-metrics-confirm")

      assert Repo.reload!(product).anomalies == :on

      session
      |> unwrap(&(&1 |> form("#anomaly-metrics") |> render_submit()))
      |> click_button("#anomaly-metrics-save-confirm", "Turn off")
      |> assert_has("[role=alert]", text: "Stopped watching for anomalies.")
      |> click_link("#signal-tab-detections", "Detections")
      |> refute_has("#detection-kind-anomaly")

      assert Repo.reload!(product).anomalies == :off
    end

    test "needs product:update, while the list needs anomaly:configure", %{org: org, product: product} do
      role = Fixtures.org_role_fixture(org, %{permissions: ["anomaly:configure"]})
      configurer = member(org, %{org_role_id: role.id})

      session =
        configurer
        |> signed_in_conn()
        |> visit(anomalies_path(org, product))
        |> settled()
        |> assert_has("#anomalies-on[disabled]")
        |> assert_has("#anomaly-add-metric")

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(
                 unwrap(session, fn view ->
                   view
                   |> with_target("#anomaly-settings")
                   |> render_change("switch", %{"anomalies" => %{"on" => "true"}})
                 end)
               )

      assert Repo.reload!(product).anomalies == :off
    end

    test "isn't there while a server admin tries the product in preview", context do
      %{conn: conn, user: user, org: org, product: product} = context
      user |> Ecto.Changeset.change(server_role: :admin) |> Repo.update!()
      product = set_mode(product, :preview)

      conn
      |> visit(anomalies_path(org, product))
      |> settled()
      |> assert_has("#anomaly-settings")
      |> refute_has("#anomalies-switch-form")
    end
  end

  # A CPU and a Wi-Fi reading in each of the eight hours before `until`,
  # beside the device's memory size, which puts it in its group.
  defp record(device, firmware_uuid, until, cpu, wifi) do
    Fixtures.hourly_metrics_fixture(device, firmware_uuid, until, 8, %{
      "mem_size_mb" => 2048.0,
      "cpu_usage_percent" => cpu,
      "mem_used_percent" => 30.0,
      "wifi_rssi" => wifi
    })
  end
end
