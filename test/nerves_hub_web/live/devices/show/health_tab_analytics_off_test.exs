defmodule NervesHubWeb.Live.Devices.Show.HealthTabAnalyticsOffTest do
  # Not async: analytics is turned off for the whole node.
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.Analytics.Buffer
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Devices.Metrics
  alias NervesHub.Fixtures

  setup %{device: device} do
    {:ok, _count} =
      Metrics.record(
        %DeviceInfo{
          device_id: device.id,
          device_identifier: device.identifier,
          org_id: device.org_id,
          product_id: device.product_id
        },
        %{"cpu_usage_percent" => 12.0, "mem_used_percent" => 30.0}
      )

    :ok = Buffer.flush(DeviceMetric)

    Application.put_env(:nerves_hub, :analytics_enabled, false)
    on_exit(fn -> Application.put_env(:nerves_hub, :analytics_enabled, true) end)
  end

  test "the History card still lists the device's detections, without the band or Connection row", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    detection = Fixtures.flapping_detection_fixture(device)

    conn
    |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
    |> unwrap(&render_async/1)
    |> assert_has("#health-detection-#{detection.id}", text: "Flapping connections")
    |> refute_has("#health-timeline-band")
    |> refute_has("#health-timeline-connection")
  end
end
