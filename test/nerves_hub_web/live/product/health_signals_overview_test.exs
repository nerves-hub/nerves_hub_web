defmodule NervesHubWeb.Live.Product.HealthSignalsOverviewTest do
  # Not async: the History tab and the change since yesterday read the
  # AnalyticsRepo (ClickHouse).
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.Accounts
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.Device
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Status
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  defp page_path(org, product, query \\ ""), do: "/org/#{org.name}/#{product.name}/health#{query}"

  # The fixture's device Unhealthy over its CPU threshold, and a second
  # device Warning from a flapping connection.
  setup %{org: org, product: product, firmware: firmware, device: device} do
    other = Fixtures.device_fixture(org, product, firmware, %{identifier: "kiosk-flapping"})

    Fixtures.flapping_detection_fixture(device, %{
      kind: :threshold,
      key: "cpu_usage_percent",
      detector: "threshold",
      level: :unhealthy,
      metadata: %{"warning" => 80.0, "alert" => 90.0}
    })

    Fixtures.flapping_detection_fixture(other)
    Status.update([device.id, other.id])

    %{other: other}
  end

  # A driver row's link to the Detections tab.
  defp driver_link(kind, key), do: "#health-driver-#{kind}-#{key} a[href*='tab=detections'][href*='kind=#{kind}']"

  # The sidebar link's count, and its words on the collapsed rail.
  @sidebar_count "#nav-health-signals [data-count]"
  @sidebar_words "#nav-health-signals [role=tooltip]"

  defp set_health(device, status) do
    {:ok, _} =
      Fixtures.device_health_fixture(%{
        "device_id" => device.id,
        "data" => %{},
        "status" => status,
        "status_reasons" => %{}
      })
  end

  test "is where the page opens: the devices by status, the longest not healthy and what drives them", context do
    %{conn: conn, org: org, product: product, device: device, other: other} = context
    devices = "/org/#{org.name}/#{product.name}/devices"

    conn
    |> visit(page_path(org, product))
    |> assert_has("#signal-tab-overview[aria-current=page]")
    |> assert_has("#health-overview > #health-figures + #health-longest + #health-drivers")
    |> assert_has("#health-longest-title", text: "Longest-running problems")
    |> assert_has("#health-drivers [role=columnheader]", text: "Unhealthy · Warning devices")
    |> assert_has("#health-driver-threshold-cpu_usage_percent span[aria-hidden]", text: "1 Unhealthy", exact: true)
    |> assert_has("#health-signals-summary", text: "2 of 2 devices aren't healthy")
    |> assert_has("#health-figure-unhealthy a[href='#{devices}?health_status=unhealthy']", text: "1")
    |> assert_has("#health-figure-unhealthy", text: "All from thresholds")
    |> assert_has("#health-figure-warning", text: "All from flapping connections")
    |> assert_has("#health-figure-healthy", text: "0%")
    |> assert_has("#health-driver-threshold-cpu_usage_percent", text: "CPU over its threshold")
    |> assert_has("#health-driver-threshold-cpu_usage_percent", text: "warning 80%, alert 90%")
    |> assert_has("#health-driver-flapping-connection", text: "Flapping connections")
    |> assert_has("#health-longest-#{device.id}", text: "Unhealthy · CPU over 90%")
    |> assert_has("#health-longest-#{other.id}", text: "Warning · Flapping connections")
    |> assert_has("#health-longest a[href='#{devices}/#{device.identifier}/health']", text: device.identifier)
  end

  test "the sidebar counts the devices that aren't healthy, as the summary does", context do
    %{conn: conn, org: org, product: product, device: device, other: other} = context

    conn
    |> visit(page_path(org, product))
    |> assert_has("#health-signals-summary", text: "2 of 2 devices aren't healthy")
    |> assert_has(@sidebar_count <> ".bg-alert-soft", text: "2", exact: true)
    |> assert_has(@sidebar_words, text: "2 devices aren't healthy")

    # Amber while every one is at Warning, and nothing once all are healthy.
    set_health(device, :healthy)

    conn
    |> visit(page_path(org, product))
    |> assert_has(@sidebar_count <> ".bg-warning-soft", text: "1", exact: true)
    |> assert_has(@sidebar_words, text: "1 device isn't healthy")

    set_health(other, :healthy)

    conn
    |> visit(page_path(org, product))
    |> assert_has("#nav-health-signals", text: "Health signals")
    |> refute_has(@sidebar_count)
  end

  test "lists each alarm that counts by name, and rolls up the rest", context do
    %{conn: conn, user: user, org: org, product: product, device: device, other: other} = context

    {:ok, _} =
      HealthDetections.save_alarms(
        product,
        %{confirm_minutes: 0, rules: [%{pattern: "SoilProbe.*", counts_as: :warning}]},
        user
      )

    Fixtures.device_alarms_fixture(other, %{"SoilProbe.BatteryLow" => "3.4 V", "disk_full" => "/data"})
    Fixtures.device_alarms_fixture(device, %{"mem_high" => "92%"})
    {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id, "198.51.100.2")
    :ok = Connections.device_connected(connection.id)

    conn
    |> visit(page_path(org, product))
    |> assert_has("#health-figure-warning", text: "1 from alarms")
    |> assert_has("#health-driver-alarm-SoilProbe\\.BatteryLow .font-mono", text: "SoilProbe.BatteryLow")
    |> assert_has("#health-driver-alarm-SoilProbe\\.BatteryLow", text: "Alarm · by SoilProbe.*")
    |> assert_has("#health-driver-alarm-SoilProbe\\.BatteryLow", text: "Warning")
    |> assert_has("#health-driver-alarm-others", text: "2 alarms that don't count")
    |> assert_has("#health-driver-alarm-others", text: "disk_full, mem_high")
    |> assert_has("#health-driver-alarm-others", text: "Doesn't count")
    |> assert_has("#health-longest-#{device.id} span", text: "mem_high alarm")
  end

  test "each driver opens the Detections tab on the detections it counts", context do
    %{conn: conn, user: user, org: org, product: product, other: other} = context

    {:ok, _} =
      HealthDetections.save_alarms(
        product,
        %{confirm_minutes: 0, rules: [%{pattern: "SoilProbe.*", counts_as: :warning}]},
        user
      )

    Fixtures.device_alarms_fixture(other, %{"SoilProbe.BatteryLow" => "3.4 V", "disk_full" => "/data"})

    conn
    |> visit(page_path(org, product))
    |> assert_has(driver_link("threshold", "cpu_usage_percent") <> "[href*='detail=cpu_usage_percent']")
    |> assert_has(driver_link("alarm", "SoilProbe\\.BatteryLow") <> "[href*='detail=SoilProbe.BatteryLow']")
    # One row each, or several names in one row: the whole kind.
    |> assert_has(driver_link("flapping", "connection"))
    |> refute_has("#health-driver-flapping-connection a[href*='detail=']")
    |> assert_has(driver_link("alarm", "others"))
    |> refute_has("#health-driver-alarm-others a[href*='detail=']")
    # The link covers the row's detail, so it carries the detail's full text.
    |> assert_has("#health-driver-alarm-others a[title='disk_full']")
    |> click_link("#health-driver-threshold-cpu_usage_percent a", "CPU over its threshold")
    |> assert_path(page_path(org, product),
      query_params: %{tab: "detections", kind: "threshold", detail: "cpu_usage_percent"}
    )
    |> assert_has("#signal-tab-detections[aria-current=page]")
    |> assert_has("#detection-kind-threshold[aria-pressed=true]")
    |> refute_has("#detection-kind-flapping[aria-pressed=true]")
  end

  test "a driver links only where the Detections tab lists its detections", context do
    %{conn: conn, user: user, org: org, product: product, device: device} = context
    product = product |> Product.anomalies_changeset(:preview) |> Repo.update!()

    Fixtures.flapping_detection_fixture(device, %{kind: :anomaly, key: "mem_used_mb", detector: "basic"})
    Fixtures.flapping_detection_fixture(device, %{kind: :outlier, key: "cpu_usage_percent", detector: "peers"})

    # In preview, a member who isn't a server admin gets no anomalies, and
    # no outliers kept, since the Detections tab lists the ones it finds.
    conn
    |> visit(page_path(org, product))
    |> refute_has("#health-driver-anomaly-mem_used_mb")
    |> refute_has("#health-driver-outlier-cpu_usage_percent")
    |> assert_has(driver_link("threshold", "cpu_usage_percent"))

    user |> Ecto.Changeset.change(server_role: :admin) |> Repo.update!()

    conn
    |> visit(page_path(org, product))
    |> assert_has(driver_link("anomaly", "mem_used_mb") <> "[href*='detail=mem_used_mb']")
    |> assert_has(driver_link("outlier", "cpu_usage_percent") <> "[href*='detail=cpu_usage_percent']")
  end

  test "says when nothing is open", %{conn: conn, org: org, product: product} do
    Repo.update_all(Detection, set: [ended_at: DateTime.utc_now(:second), end_reason: :recovered])
    Repo.all(Device) |> Enum.map(& &1.id) |> Status.update()

    conn
    |> visit(page_path(org, product))
    |> assert_has("#health-drivers-empty", text: "Nothing open.")
    |> assert_has("#health-drivers-empty",
      text: "clear of thresholds, flapping connections, failing updates and the rest"
    )
    |> assert_has("#health-longest-empty")
  end

  test "names flapping connections as clear only where they're looked for", context do
    %{conn: conn, org: org, product: product, user: user} = context
    {:ok, product} = HealthDetections.save_flapping(product, %{enabled: false}, user)
    Repo.update_all(Detection, set: [ended_at: DateTime.utc_now(:second), end_reason: :recovered])
    Repo.all(Device) |> Enum.map(& &1.id) |> Status.update()

    conn
    |> visit(page_path(org, product))
    |> assert_has("#health-drivers-empty", text: "clear of thresholds, failing updates and the rest")
    |> refute_has("#health-drivers-empty", text: "flapping connections")
  end

  test "shows the change since yesterday", %{conn: conn, org: org, product: product, device: device} do
    Fixtures.health_history_fixture([{device, "unhealthy", DateTime.add(DateTime.utc_now(), -1, :hour)}])

    conn
    |> visit(page_path(org, product))
    |> assert_has("#health-figure-unhealthy", text: "+1 since yesterday", timeout: 2_000)
    |> assert_has("#health-figure-warning", text: "same as yesterday")
  end

  test "a member who sees only some devices sees only theirs, and no History", context do
    %{org: org, product: product, device: device} = context
    role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
    limited = Fixtures.user_fixture()
    {:ok, _} = Accounts.add_org_user(org, limited, %{org_role_id: role.id})
    device |> Device.changeset(%{tags: ["support"]}) |> Repo.update!()

    limited
    |> signed_in_conn()
    |> visit(page_path(org, product, "?tab=history"))
    |> assert_has("#signal-tab-overview[aria-current=page]")
    |> refute_has("#signal-tab-history")
    |> assert_has("#health-signals-summary", text: "1 of 1 device isn't healthy")
    |> assert_has(@sidebar_count, text: "1", exact: true)
    |> assert_has("#health-longest-#{device.id}")
    |> refute_has("#health-longest", text: "kiosk-flapping")
    |> refute_has("#health-driver-flapping-connection")
    |> refute_has("#health-figure-unhealthy", text: "since yesterday")
    |> assert_has(driver_link("threshold", "cpu_usage_percent"))
  end

  test "a member who sees only some devices gets no outliers, there or on the Detections tab", context do
    %{org: org, product: product, device: device} = context
    product = product |> Product.anomalies_changeset(:on) |> Repo.update!()
    role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
    limited = Fixtures.user_fixture()
    {:ok, _} = Accounts.add_org_user(org, limited, %{org_role_id: role.id})
    device |> Device.changeset(%{tags: ["support"]}) |> Repo.update!()

    Fixtures.flapping_detection_fixture(device, %{kind: :anomaly, key: "mem_used_mb", detector: "basic"})
    Fixtures.flapping_detection_fixture(device, %{kind: :outlier, key: "cpu_usage_percent", detector: "peers"})

    limited
    |> signed_in_conn()
    |> visit(page_path(org, product))
    |> assert_has(driver_link("anomaly", "mem_used_mb") <> "[href*='detail=mem_used_mb']")
    |> refute_has("#health-driver-outlier-cpu_usage_percent")
  end

  test "keeps the outliers kept in preview to server admins, as the Detections tab does", context do
    %{conn: conn, user: user, org: org, product: product, device: device} = context
    product = product |> Product.anomalies_changeset(:preview) |> Repo.update!()
    Fixtures.flapping_detection_fixture(device, %{kind: :outlier, key: "cpu_usage_percent", detector: "peers"})
    {:ok, connection} = Connections.device_connecting(device.org_id, device.product_id, device.id, "198.51.100.2")
    :ok = Connections.device_connected(connection.id)

    # A member who isn't a server admin gets the outliers found on the
    # Detections tab, not the ones the peers detector keeps, so the Overview
    # and History leave those out.
    conn
    |> visit(page_path(org, product))
    |> assert_has("#health-driver-threshold-cpu_usage_percent")
    |> refute_has("#health-driver-outlier-cpu_usage_percent")
    |> assert_has("#health-longest-#{device.id}")
    |> refute_has("#health-longest-#{device.id} span", text: "CPU outlier")

    conn
    |> visit(page_path(org, product, "?tab=history"))
    |> assert_has("#history-threshold", timeout: 2_000)
    |> refute_has("#history-outlier")

    user |> Ecto.Changeset.change(server_role: :admin) |> Repo.update!()

    conn
    |> visit(page_path(org, product))
    |> assert_has("#health-driver-outlier-cpu_usage_percent", text: "CPU outlier")
    |> assert_has("#health-longest-#{device.id} span", text: "CPU outlier")

    conn
    |> visit(page_path(org, product, "?tab=history"))
    |> assert_has("#history-outlier", timeout: 2_000)
  end

  describe "the History tab" do
    test "draws the period's statuses and what each detector did", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      Fixtures.health_history_fixture([
        {device, "warning", DateTime.add(DateTime.utc_now(), -3, :day)},
        {device, "unhealthy", DateTime.add(DateTime.utc_now(), -1, :day)}
      ])

      conn
      |> visit(page_path(org, product))
      |> click_link("#signal-tab-history", "History")
      |> assert_path(page_path(org, product), query_params: %{tab: "history"})
      # The flapping device has no history, so it counts as Warning, as it
      # is now, all period.
      |> assert_has("#history-not-healthy", text: "2", timeout: 2_000)
      |> assert_has("#history-not-healthy", text: "1 Unhealthy · 1 Warning at worst")
      |> assert_has("#history-not-healthy", text: "100% of devices")
      |> assert_has("#history-opened", text: "2")
      |> assert_has("#history-chart title", text: "1 Unhealthy, 1 Warning")
      |> assert_has("#history-threshold", text: "Made 1 Unhealthy")
      |> assert_has("#history-flapping", text: "Made 1 Warning")
      |> assert_has("#history-policy", text: "Flapping connections")
    end

    test "gives no share of devices when the history counts more than the product has", context do
      %{conn: conn, org: org, product: product, firmware: firmware, device: device} = context
      at = DateTime.add(DateTime.utc_now(), -1, :day)

      gone =
        for name <- ~w(gone-1 gone-2) do
          Fixtures.device_fixture(org, product, firmware, %{identifier: name})
        end

      Fixtures.health_history_fixture(for d <- [device | gone], do: {d, "unhealthy", at})
      for d <- gone, do: d |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()

      conn
      |> visit(page_path(org, product, "?tab=history"))
      |> assert_has("#history-not-healthy", text: "3 Unhealthy · 1 Warning at worst", timeout: 2_000)
      |> refute_has("#history-not-healthy", text: "% of devices")
    end

    test "changes period", %{conn: conn, org: org, product: product} do
      conn
      |> visit(page_path(org, product, "?tab=history"))
      |> assert_has("#history-figures", timeout: 2_000)
      |> unwrap(&(&1 |> element("#history-days button", "7 days") |> render_click()))
      |> assert_path(page_path(org, product), query_params: %{tab: "history", days: "7"})
      |> assert_has("#history-days [aria-pressed=true]", text: "7 days")
      |> click_link("#signal-tab-overview", "Overview")
      |> click_link("#signal-tab-history", "History")
      |> assert_path(page_path(org, product), query_params: %{tab: "history", days: "7"})
      |> assert_has("#history-days [aria-pressed=true]", text: "7 days")
    end

    test "isn't there without analytics", %{conn: conn, org: org, product: product} do
      Application.put_env(:nerves_hub, :analytics_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :analytics_enabled, true) end)

      conn
      |> visit(page_path(org, product, "?tab=history"))
      |> assert_has("#signal-tab-overview[aria-current=page]")
      |> refute_has("#signal-tab-history")
    end
  end
end
