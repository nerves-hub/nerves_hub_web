defmodule NervesHubWeb.Live.Devices.Show.HealthTabPeersOffTest do
  # Not async: one describe turns outliers off for the whole node.
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.Analytics.Buffer
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Devices.Metrics
  alias NervesHub.Fixtures
  alias NervesHub.Products

  # As in `HealthTabPeersTest`: eleven 2 GB devices that agree and one pinned
  # at 80% CPU, all on one firmware, for eight hours. With outliers on, the
  # busy device's tab would say it's unlike its peers.
  setup %{org: org, product: product, firmware: firmware, device: busy} do
    now = DateTime.utc_now()
    peers = for _ <- 1..11, do: Fixtures.device_fixture(org, product, firmware)

    for {peer, i} <- Enum.with_index(peers), do: record_history(peer, firmware.uuid, now, 10.0 + i * 0.1)
    record_history(busy, firmware.uuid, now, 80.0)
    record_latest(busy, %{"cpu_usage_percent" => 80.0, "mem_used_percent" => 30.0})

    %{busy: busy}
  end

  defp health_path(org, product, device), do: "/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health"

  describe "with outliers off for the product" do
    setup %{product: product} do
      {:ok, product} = Products.update_product(product, %{outliers_enabled: false})
      %{product: product}
    end

    test "the tab shows nothing of the device's peers", %{conn: conn, org: org, product: product, busy: busy} do
      conn
      |> visit(health_path(org, product, busy))
      |> assert_no_peers()
    end
  end

  describe "with outliers off for the platform" do
    setup do
      Application.put_env(:nerves_hub, :outliers_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :outliers_enabled, true) end)
    end

    test "the tab shows nothing of the device's peers", %{conn: conn, org: org, product: product, busy: busy} do
      conn
      |> visit(health_path(org, product, busy))
      |> assert_no_peers()
    end
  end

  # Waits for every task the tab started, charts included, so a comparison
  # that had been started would have drawn its parts by then.
  defp assert_no_peers(session) do
    session
    |> unwrap(&render_async/1)
    |> assert_has("#health-tile-cpu", text: "80")
    |> assert_has("#cpu_usage_percent-chart")
    |> refute_has("#health-now", text: "Unlike its peers")
    |> refute_has("#health-peers-group")
    |> refute_has("#health-tile-cpu", text: "Peers")
    |> refute_has("#health-peers")
    |> refute_has("#health-chart-cpu_usage_percent", text: "Unlike its peers")
    |> refute_has("#health-chart-legend", text: "Peers, typical and spread")
    |> refute_has("#cpu_usage_percent-chart[data-peers*='typical']")
  end

  defp record_history(device, firmware_uuid, until, cpu) do
    Fixtures.hourly_metrics_fixture(device, firmware_uuid, until, 8, %{
      "mem_size_mb" => 2048,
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
