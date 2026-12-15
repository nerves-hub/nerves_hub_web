defmodule NervesHub.Anomalies.MetricStatsTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Anomalies.MetricStats
  alias NervesHub.Fixtures

  @moduletag :tmp_dir

  # A device that did nothing unusual: 7 days of 15-minute means.
  defp device(overrides) do
    Map.merge(%{means: 672, width: 4.0, level: 40.0, step: 1.0, rises: 300, falls: 300, resets: 0}, overrides)
  end

  describe "judge/1" do
    test "watches a metric that moves both ways, sized from the median device" do
      devices = [device(%{width: 3.0}), device(%{width: 4.0}), device(%{width: 40.0, step: 0.5})]

      assert %{verdict: :moves, devices: 3, median_width: 4.0, widest: 40.0, resolution: 1.0, min_change: 4.0} =
               MetricStats.judge(devices)
    end

    test "refuses a running total, saying whether it was every device" do
      total = device(%{falls: 0, rises: 600})

      assert %{verdict: :running_total, every?: true} = MetricStats.judge([total, total, total])

      # One device of ten went down once, after a reboot.
      almost = List.duplicate(total, 9) ++ [device(%{falls: 1})]
      assert %{verdict: :running_total, every?: false} = MetricStats.judge(almost)

      # A quarter of the devices moving both ways is a metric that moves.
      assert %{verdict: :moves} = MetricStats.judge([total, total, total, device(%{})])
    end

    test "refuses a count that starts again each day" do
      daily = device(%{falls: 7, resets: 7, rises: 600})
      assert %{verdict: :daily_count} = MetricStats.judge([daily, daily, device(%{})])

      # Falling far more often than it resets is a metric that moves.
      assert %{verdict: :moves} = MetricStats.judge([device(%{falls: 300, resets: 7})])
    end

    test "watches a metric that held steady, with a step to judge it by" do
      steady = device(%{rises: 0, falls: 0, width: 0.0, step: nil, level: 3.0})

      assert %{verdict: :steady, median_width: +0.0, resolution: 0.03, min_change: 0.03} =
               MetricStats.judge([steady, steady])

      assert %{verdict: :steady} = MetricStats.judge([steady, steady, device(%{})])
      assert %{resolution: 1.0} = MetricStats.judge([device(%{rises: 0, falls: 0, width: 0.0, step: nil, level: 0.0})])
    end

    test "has nothing to go on without readings" do
      assert %{verdict: :no_readings, devices: 0, median_width: nil, widest: nil} = MetricStats.judge([])
    end

    test "sizes from devices with a day of readings, and suggests round numbers" do
      devices = [device(%{width: 123.4, step: 0.0123}), device(%{means: 20, width: 9000.0, step: nil})]

      assert %{median_width: 123.4, widest: 123.4, resolution: 0.012, min_change: 120.0} = MetricStats.judge(devices)
    end

    test "suggests 0 from a width that is only float noise" do
      noise = device(%{width: 1.0e-17, step: 1.0e-17})

      assert %{median_width: 1.0e-17, resolution: +0.0, min_change: +0.0} = MetricStats.judge([noise])
    end
  end

  describe "against ClickHouse" do
    setup %{tmp_dir: tmp_dir} do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user)
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      seconds = DateTime.to_unix(DateTime.utc_now())
      until = DateTime.from_unix!(seconds - rem(seconds, 900))

      %{org: org, product: product, firmware: firmware, until: until, now: DateTime.add(until, 5, :minute)}
    end

    test "counts the devices that sent each name last week", context do
      %{org: org, product: product, firmware: firmware, until: until, now: now} = context
      one = Fixtures.device_fixture(org, product, firmware)
      two = Fixtures.device_fixture(org, product, firmware)

      Fixtures.quarter_metrics_fixture(one, firmware.uuid, until, 4, %{"cpu_usage_percent" => 10, "wifi_rssi" => -60})
      Fixtures.quarter_metrics_fixture(two, firmware.uuid, until, 4, %{"cpu_usage_percent" => 12})

      # Too long ago to count.
      Fixtures.quarter_metrics_fixture(two, firmware.uuid, DateTime.add(until, -8, :day), 4, %{
        "disk_used_percentage" => 1
      })

      assert {:ok, %{total: 2, keys: %{"cpu_usage_percent" => 2, "wifi_rssi" => 1} = keys}} =
               MetricStats.reported(product, now)

      assert map_size(keys) == 2
    end

    test "measures each device's usual range of a metric, once it has a day of readings", context do
      %{org: org, product: product, firmware: firmware, until: until, now: now} = context
      narrow = Fixtures.device_fixture(org, product, firmware)
      wide = Fixtures.device_fixture(org, product, firmware)
      short = Fixtures.device_fixture(org, product, firmware)

      # Ranges 10 and 40 wide, and one too short to have a range.
      Fixtures.quarter_metrics_fixture(narrow, firmware.uuid, until, 100, &%{"wifi_rssi" => -60 - rem(&1, 2) * 10})
      Fixtures.quarter_metrics_fixture(wide, firmware.uuid, until, 100, &%{"wifi_rssi" => -40 - rem(&1, 2) * 40})
      Fixtures.quarter_metrics_fixture(short, firmware.uuid, until, 20, &%{"wifi_rssi" => -rem(&1, 2) * 100})

      assert {:ok, %{"wifi_rssi" => %{median: 25.0, widest: 40.0}} = widths} =
               MetricStats.widths(product, ["wifi_rssi", "cpu_usage_percent"], now)

      assert map_size(widths) == 1
      assert {:ok, %{}} = MetricStats.widths(product, [], now)
    end

    test "checks a metric that moves, with the step it moves in", context do
      %{org: org, product: product, firmware: firmware, until: until, now: now} = context
      device = Fixtures.device_fixture(org, product, firmware)

      # Two readings a quarter-hour, half a degree apart.
      Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 100, &%{"cpu_temp" => 50 + rem(&1, 3)})

      Fixtures.quarter_metrics_fixture(device, firmware.uuid, DateTime.add(until, 3, :minute), 100, fn quarter ->
        %{"cpu_temp" => 50.5 + rem(quarter, 3)}
      end)

      assert {:ok, %{verdict: :moves, devices: 1, resolution: 0.5, min_change: 2.0}} =
               MetricStats.check(product, "cpu_temp", now)

      assert {:ok, %{verdict: :no_readings}} = MetricStats.check(product, "wifi_rssi", now)
    end

    test "checks a running total and a daily count", context do
      %{org: org, product: product, firmware: firmware, until: until, now: now} = context
      device = Fixtures.device_fixture(org, product, firmware)

      # Quarter 1 is the newest, so a total grows as the quarter falls.
      Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 200, fn quarter ->
        %{"bytes_sent" => (200 - quarter) * 1000, "bytes_today" => rem(200 - quarter, 96) * 1000 + 1}
      end)

      assert {:ok, %{verdict: :running_total, every?: true}} = MetricStats.check(product, "bytes_sent", now)
      assert {:ok, %{verdict: :daily_count}} = MetricStats.check(product, "bytes_today", now)
    end
  end
end
