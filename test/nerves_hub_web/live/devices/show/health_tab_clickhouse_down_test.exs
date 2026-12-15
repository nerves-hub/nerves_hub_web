defmodule NervesHubWeb.Live.Devices.Show.HealthTabClickhouseDownTest do
  # Not async: the stubs have to reach the page's tasks (set_mimic_global).
  use NervesHubWeb.ConnCase.Browser, async: false
  use Mimic

  alias NervesHub.Analytics.Buffer
  alias NervesHub.AnalyticsRepo
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Devices.Metrics
  alias NervesHub.Fixtures

  setup :set_mimic_global

  # The History card shows once the device has readings.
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
  end

  test "the History card still lists the device's detections when ClickHouse can't be read", %{
    conn: conn,
    org: org,
    product: product,
    device: device
  } do
    detection = Fixtures.flapping_detection_fixture(device)

    stub(AnalyticsRepo, :all, fn _query -> raise Ch.Error, message: "down" end)
    stub(AnalyticsRepo, :all, fn _query, _opts -> raise Ch.Error, message: "down" end)
    stub(AnalyticsRepo, :one, fn _query -> raise Ch.Error, message: "down" end)
    stub(AnalyticsRepo, :one, fn _query, _opts -> raise Ch.Error, message: "down" end)

    conn
    |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}/health")
    |> unwrap(&render_async/1)
    |> assert_has("#health-detection-#{detection.id}", text: "Flapping connections")
    |> refute_has("#health-timeline-band")
    |> refute_has("#health-timeline-connection")
  end
end
