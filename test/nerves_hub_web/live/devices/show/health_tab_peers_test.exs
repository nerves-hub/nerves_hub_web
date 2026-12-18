defmodule NervesHubWeb.Live.Devices.Show.HealthTabPeersTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  alias NervesHub.Accounts
  alias NervesHub.Analytics.Buffer
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Devices.Metrics
  alias NervesHub.Fixtures
  alias NervesHub.Insights.OutlierMetric
  alias NervesHub.Insights.Outliers
  alias NervesHub.Products
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  # Eleven 2 GB devices that agree and one pinned at 80% CPU, all on one
  # firmware, for eight hours. Readings are kept to the test's own product,
  # so nothing needs clearing.
  setup %{org: org, product: product, firmware: firmware, device: busy} do
    now = DateTime.utc_now()
    peers = for _ <- 1..11, do: Fixtures.device_fixture(org, product, firmware)

    for {peer, i} <- Enum.with_index(peers), do: record_history(peer, firmware.uuid, now, 2048, 10.0 + i * 0.1)
    record_history(busy, firmware.uuid, now, 2048, 80.0)

    record_latest(busy, %{"cpu_usage_percent" => 80.0, "mem_used_percent" => 30.0})
    record_latest(hd(peers), %{"cpu_usage_percent" => 10.0, "mem_used_percent" => 30.0})

    %{busy: busy, peer: hd(peers), peers: peers}
  end

  defp health_path(org, product, device), do: "/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health"

  test "an outlier says how it's unlike its peers", %{
    conn: conn,
    org: org,
    product: product,
    firmware: firmware,
    busy: busy
  } do
    peers =
      "/org/#{org.name}/#{product.name}/health?tab=detections&kind=outlier&peers_firmware=#{firmware.uuid}&peers_ram=2048"

    conn
    |> visit(health_path(org, product, busy))
    |> assert_has("#health-now", text: "Outlier · 1 metric", timeout: 2_000)
    |> assert_has("#health-peers-group", text: "Compared with 11 others on #{firmware.version} · 2 GB")
    |> assert_has("#health-peers-group a[href='#{peers}']")
    # The group's median takes in every device, the outlier too: 10.55%.
    |> assert_has("#health-tile-cpu", text: "Peers 11% · 69 points above")
    |> assert_has("#health-tile-memory", text: "Peers 30%")
    |> assert_has("#health-peers", text: "CPU has run 69 points above its peers in every hour it reported")
    |> assert_has(
      "#health-peers a[href='/org/#{org.name}/#{product.name}/health?tab=settings&section=outliers#outlier-metric-cpu_usage_percent']",
      text: "10 points either way"
    )
    |> assert_has("#health-peers a[href='#{peers}']", text: "Others like it")
    |> assert_has("#health-chart-cpu_usage_percent", text: "Outlier")
    |> refute_has("#health-chart-mem_used_percent", text: "Outlier")
    |> assert_has("#cpu_usage_percent-chart[data-peers*='typical']")
    |> assert_has("#health-chart-legend", text: "Peers, typical and spread")
  end

  test "the 15 minute load chart is marked when the device is out on both load averages it compares", %{
    conn: conn,
    org: org,
    product: product,
    firmware: firmware,
    busy: busy,
    peers: peers
  } do
    now = DateTime.utc_now()
    loads = Enum.map(~w(load_1min load_15min), &Outliers.default_setting/1)
    product |> Product.outliers_changeset(true, Outliers.default_settings() ++ loads) |> Repo.update!()

    for {peer, i} <- Enum.with_index(peers) do
      load = 0.5 + i * 0.01
      Fixtures.hourly_metrics_fixture(peer, firmware.uuid, now, 8, %{"load_1min" => load, "load_15min" => load})
    end

    Fixtures.hourly_metrics_fixture(busy, firmware.uuid, now, 8, %{"load_1min" => 4.0, "load_15min" => 4.0})
    record_latest(busy, %{"load_1min" => 4.0, "load_15min" => 4.0})

    # Only the 15 minute chart is drawn when a device reports both.
    conn
    |> visit(health_path(org, product, busy))
    |> assert_has("#health-chart-load_15min", text: "Outlier", timeout: 2_000)
    |> refute_has("#health-chart-load_1min")
  end

  test "a metric a device names itself goes by the product's label for it", %{
    conn: conn,
    org: org,
    product: product,
    firmware: firmware,
    busy: busy,
    peers: peers
  } do
    now = DateTime.utc_now()
    {:ok, _label} = Products.set_custom_health_metrics_label(product, "fan_rpm", "Fan speed")
    # Only the metrics the product lists are compared, and the defaults leave it out.
    product
    |> Product.outliers_changeset(true, Outliers.default_settings() ++ [%OutlierMetric{key: "fan_rpm"}])
    |> Repo.update!()

    for {peer, i} <- Enum.with_index(peers) do
      Fixtures.hourly_metrics_fixture(peer, firmware.uuid, now, 8, %{"fan_rpm" => 1000.0 + i})
    end

    Fixtures.hourly_metrics_fixture(busy, firmware.uuid, now, 8, %{"fan_rpm" => 5000.0})

    conn
    |> visit(health_path(org, product, busy))
    |> assert_has("#health-peers", text: "Fan speed has run", timeout: 2_000)
    |> assert_has("#health-peers", text: "past the 4 spreads either way it flags at")
  end

  test "a device like its peers shows what they read, and nothing more", %{
    conn: conn,
    org: org,
    product: product,
    peer: peer
  } do
    conn
    |> visit(health_path(org, product, peer))
    |> assert_has("#health-tile-cpu", text: "Peers 11%", timeout: 2_000)
    |> refute_has("#health-now", text: "Outlier")
    |> refute_has("#health-peers")
    |> refute_has("#health-chart-cpu_usage_percent", text: "Outlier")
  end

  test "a device with too few others to compare says so", %{
    conn: conn,
    org: org,
    product: product,
    firmware: firmware
  } do
    alone = Fixtures.device_fixture(org, product, firmware)
    record_history(alone, firmware.uuid, DateTime.utc_now(), 8192, 10.0)
    record_latest(alone, %{"cpu_usage_percent" => 10.0})

    conn
    |> visit(health_path(org, product, alone))
    |> assert_has("#health-peers-group",
      text: "No others on #{firmware.version} · 8 GB to compare with",
      timeout: 2_000
    )
    |> refute_has("#health-tile-cpu", text: "Peers")
  end

  test "a member who sees only some devices isn't shown its peers", %{
    conn: conn,
    org: org,
    product: product,
    user: user,
    busy: busy
  } do
    {:ok, busy} = NervesHub.Devices.update_device(busy, %{tags: ["support"]})
    role = Fixtures.org_role_fixture(org, %{name: "Support", device_tags: ["support"], permissions: ["device:update"]})
    {:ok, org_user} = Accounts.get_org_user(org, user)
    {:ok, _} = Accounts.change_org_user_role(org_user, role)

    conn
    |> visit(health_path(org, product, busy))
    |> assert_has("#health-tile-cpu")
    |> refute_has("#health-peers-group")
    |> refute_has("#health-tile-cpu", text: "Peers")
    |> refute_has("#health-now", text: "Outlier")
  end

  # The device's readings over the eight hours before `until`, on its
  # firmware, beside its memory size, which puts it in its group.
  defp record_history(device, firmware_uuid, until, memory, cpu) do
    Fixtures.hourly_metrics_fixture(device, firmware_uuid, until, 8, %{
      "mem_size_mb" => memory,
      "cpu_usage_percent" => cpu,
      "mem_used_percent" => 30.0
    })
  end

  # The device's latest report, which the Now card reads.
  defp record_latest(device, metrics) do
    info = %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: device.org_id,
      product_id: device.product_id
    }

    {:ok, _count} = Metrics.record(info, metrics)
    :ok = Buffer.flush(DeviceMetric)
  end
end
