defmodule NervesHub.Insights.OutliersTest do
  # Every query is scoped to the test's own product, so readings other
  # tests leave in ClickHouse's `device_metrics` never reach its groups.
  use NervesHub.DataCase, async: true

  alias NervesHub.Devices
  alias NervesHub.Fixtures
  alias NervesHub.Insights.OutlierMetric
  alias NervesHub.Insights.Outliers

  @moduletag :tmp_dir

  @hours 8

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

    {:ok, %{org: org, product: product, firmware: firmware, now: DateTime.utc_now()}}
  end

  test "a device far from its group in at least half its hours is an outlier, in its direction", context do
    %{product: product, firmware: firmware, now: now} = context
    group = devices(context, 12)
    [busy, cold, blip] = devices(context, 3)

    for {device, i} <- Enum.with_index(group) do
      Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, fn _hour ->
        %{"cpu_usage_percent" => 1.0 + i * 0.01, "mem_used_percent" => 46.0}
      end)
    end

    # Pinned all day: an outlier on CPU, high.
    Fixtures.hourly_metrics_fixture(busy, firmware.uuid, now, @hours, fn _hour ->
      %{"cpu_usage_percent" => 35.0, "mem_used_percent" => 46.0}
    end)

    # Using far less memory than its peers: an outlier on memory, low.
    Fixtures.hourly_metrics_fixture(cold, firmware.uuid, now, @hours, fn _hour ->
      %{"cpu_usage_percent" => 1.0, "mem_used_percent" => 20.0}
    end)

    # Busy for two hours of eight: one strange hour is one vote, not a flag.
    Fixtures.hourly_metrics_fixture(blip, firmware.uuid, now, @hours, fn hour ->
      %{"cpu_usage_percent" => if(hour <= 2, do: 35.0, else: 1.0), "mem_used_percent" => 46.0}
    end)

    result = Outliers.find(product, "24h", now)

    assert [%{identifier: first}, %{identifier: second}] = result.devices
    assert Enum.sort([first, second]) == Enum.sort([busy.identifier, cold.identifier])

    busy_row = Enum.find(result.devices, &(&1.identifier == busy.identifier))
    assert busy_row.firmware == %{version: firmware.version, platform: firmware.platform}

    assert [%{key: "cpu_usage_percent", direction: :high, share: 1.0, hours: @hours, value: 35.0} = cpu] =
             busy_row.metrics

    assert_in_delta cpu.typical, 1.0, 0.2
    assert cpu.score > 4

    cold_row = Enum.find(result.devices, &(&1.identifier == cold.identifier))
    assert [%{key: "mem_used_percent", direction: :low}] = cold_row.metrics

    assert [%{devices: 15, compared?: true}] = result.groups
    assert result.held_back == []
  end

  test "a metric is flagged only the way its settings say, and by at least their minimum", context do
    %{product: product, firmware: firmware, now: now} = context
    group = devices(context, 12)
    [hot, cold, close] = devices(context, 3)

    for {device, i} <- Enum.with_index(group) do
      Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, %{"cpu_temp" => 30.0 + i * 0.1})
    end

    # Around 30 °C, a spread is 3 °C, so all three are more than 4 spreads
    # out: 20 °C warmer, 20 °C cooler, and 14 °C warmer.
    Fixtures.hourly_metrics_fixture(hot, firmware.uuid, now, @hours, %{"cpu_temp" => 50.6})
    Fixtures.hourly_metrics_fixture(cold, firmware.uuid, now, @hours, %{"cpu_temp" => 10.6})
    Fixtures.hourly_metrics_fixture(close, firmware.uuid, now, @hours, %{"cpu_temp" => 44.6})

    # With no minimum, either way: all three.
    product = %{product | outlier_metrics: ["cpu_temp"], outlier_metric_settings: [%OutlierMetric{key: "cpu_temp"}]}
    result = Outliers.find(product, "24h", now)
    assert Enum.sort(Enum.map(result.devices, & &1.id)) == Enum.sort([hot.id, cold.id, close.id])
    assert result.held_back == []

    # Temperature's defaults, higher by 15 °C: only the hot one. The close
    # one is held back by the minimum; the cold one isn't looked for.
    product = %{product | outlier_metric_settings: []}
    result = Outliers.find(product, "24h", now)
    assert [%{id: id, metrics: [%{key: "cpu_temp", direction: :high}]}] = result.devices
    assert id == hot.id
    assert result.held_back == [{close.id, "cpu_temp"}]

    # Lower only: the cold one, which compare/3 says too.
    setting = %OutlierMetric{key: "cpu_temp", direction: :lower, min_difference: 15.0}
    product = %{product | outlier_metric_settings: [setting]}
    assert [%{id: id, metrics: [%{direction: :low}]}] = Outliers.find(product, "24h", now).devices
    assert id == cold.id
    assert [%{key: "cpu_temp", direction: :low}] = Outliers.compare(product, cold.id, now).outlying
    assert Outliers.compare(product, hot.id, now).outlying == []
  end

  test "devices are compared only with devices of the same memory size", context do
    %{product: product, firmware: firmware, now: now} = context

    # The same ~500 MB in use is 6% of 8 GB and 27% of 2 GB. Mixed together,
    # the 2 GB boards would sit 20 spreads out from the 8 GB majority; apart,
    # neither group's devices stand out from their own.
    for device <- devices(context, 18) do
      Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, fn _ ->
        %{"mem_size_mb" => 8143.0, "mem_used_mb" => 500.0, "mem_used_percent" => 6.0}
      end)
    end

    for device <- devices(context, 10) do
      Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, fn _ ->
        %{"mem_size_mb" => 1784.0, "mem_used_mb" => 485.0, "mem_used_percent" => 27.0}
      end)
    end

    result = Outliers.find(product, "24h", now)

    assert result.devices == []
    assert [%{ram_mb: 1784, devices: 10}, %{ram_mb: 8143, devices: 18}] = Enum.sort_by(result.groups, & &1.ram_mb)
  end

  test "sizes aren't judged, and a small group isn't compared", context do
    %{product: product, firmware: firmware, now: now} = context
    [big_card | rest] = devices(context, 10)

    Fixtures.hourly_metrics_fixture(big_card, firmware.uuid, now, @hours, fn _ ->
      %{"disk_available_kb" => 9_000_000.0, "disk_total_kb" => 6.0e7}
    end)

    for device <- rest do
      Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, fn _ ->
        %{"disk_available_kb" => 900_000.0, "disk_total_kb" => 1.5e7}
      end)
    end

    # Three devices on a test build: one of them far from the other two, but
    # three is too few to say what's normal.
    [odd | small] = devices(context, 3)
    Fixtures.hourly_metrics_fixture(odd, "test-build", now, @hours, fn _ -> %{"cpu_usage_percent" => 90.0} end)

    for device <- small,
        do:
          Fixtures.hourly_metrics_fixture(device, "test-build", now, @hours, fn _ -> %{"cpu_usage_percent" => 1.0} end)

    result = Outliers.find(product, "24h", now)

    assert result.devices == []

    assert %{devices: 3, compared?: false, firmware: nil} =
             Enum.find(result.groups, &(&1.firmware_uuid == "test-build"))
  end

  test "a device that changed firmware is listed once, on the firmware it reported last", context do
    %{product: product, firmware: firmware, now: now} = context
    earlier = DateTime.add(now, -@hours, :hour)
    [updated | rest] = devices(context, 21)
    {before_update, after_update} = Enum.split(rest, 10)

    # Far from its group on the old build, then far from its group on the new
    # one: an outlier in both.
    for device <- before_update,
        do: Fixtures.hourly_metrics_fixture(device, firmware.uuid, earlier, @hours, %{"cpu_usage_percent" => 1.0})

    for device <- after_update,
        do: Fixtures.hourly_metrics_fixture(device, "new-build", now, @hours, %{"cpu_usage_percent" => 1.0})

    Fixtures.hourly_metrics_fixture(updated, firmware.uuid, earlier, @hours, %{"cpu_usage_percent" => 50.0})
    Fixtures.hourly_metrics_fixture(updated, "new-build", now, @hours, %{"cpu_usage_percent" => 50.0})

    assert [%{id: id, firmware_uuid: "new-build"}] = Outliers.find(product, "24h", now).devices
    assert id == updated.id
    assert %{group: %{firmware_uuid: "new-build"}} = Outliers.compare(product, updated.id, now)
  end

  test "a device that's an outlier only on the firmware it ran before isn't listed", context do
    %{product: product, firmware: firmware, now: now} = context
    earlier = DateTime.add(now, -@hours, :hour)
    [updated | group] = devices(context, 11)

    for device <- group,
        do: Fixtures.hourly_metrics_fixture(device, firmware.uuid, earlier, @hours, %{"cpu_usage_percent" => 1.0})

    Fixtures.hourly_metrics_fixture(updated, firmware.uuid, earlier, @hours, %{"cpu_usage_percent" => 50.0})
    # Its new build has no group to judge it in, as its Health tab would show.
    Fixtures.hourly_metrics_fixture(updated, "new-build", now, 2, %{"cpu_usage_percent" => 50.0})

    assert Outliers.find(product, "24h", now).devices == []
  end

  test "deleted devices and readings outside the period are left out", context do
    %{product: product, firmware: firmware, now: now} = context
    group = devices(context, 10)
    [deleted, last_week] = devices(context, 2)

    for device <- group,
        do: Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, fn _ -> %{"load_5min" => 0.2} end)

    Fixtures.hourly_metrics_fixture(deleted, firmware.uuid, now, @hours, fn _ -> %{"load_5min" => 4.6} end)
    {:ok, _} = Devices.delete_device(deleted)

    # Busy, but two days ago: inside a week, outside a day.
    for device <- group,
        do:
          Fixtures.hourly_metrics_fixture(device, firmware.uuid, DateTime.add(now, -2, :day), @hours, fn _ ->
            %{"load_5min" => 0.2}
          end)

    Fixtures.hourly_metrics_fixture(last_week, firmware.uuid, DateTime.add(now, -2, :day), @hours, fn _ ->
      %{"load_5min" => 4.6}
    end)

    assert Outliers.find(product, "24h", now).devices == []
    assert [%{identifier: identifier}] = Outliers.find(product, "7d", now).devices
    assert identifier == last_week.identifier
  end

  test "a reading too large to do arithmetic on is left out", context do
    %{product: product, firmware: firmware, now: now} = context
    group = devices(context, 11)
    [huge] = devices(context, 1)

    for device <- group,
        do: Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, %{"mem_used_percent" => 46.0})

    Fixtures.hourly_metrics_fixture(huge, firmware.uuid, now, @hours, %{"mem_used_percent" => 1.7e308})

    assert Outliers.find(product, "24h", now).devices == []
    refute Map.has_key?(Outliers.compare(product, huge.id, now).metrics, "mem_used_percent")
  end

  test "a product with fewer devices than a group needs reads no metrics", context do
    %{product: product, firmware: firmware, now: now} = context
    [deleted | live] = devices(context, Outliers.min_group())
    {:ok, _} = Devices.delete_device(deleted)

    for device <- live,
        do:
          Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, fn _ -> %{"cpu_usage_percent" => 1.0} end)

    # Read, these would make a group of nine, listed as too small to compare.
    assert Outliers.find(product, "24h", now) == %{period: "24h", groups: [], devices: [], held_back: []}
  end

  describe "compare/3" do
    test "a device against its group: each metric's medians, the outlier, and the hours", context do
      %{product: product, firmware: firmware, now: now} = context
      [busy | group] = devices(context, 13)

      for {device, i} <- Enum.with_index(group) do
        Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, fn _ ->
          %{"mem_size_mb" => 1784.0, "cpu_usage_percent" => 10.0 + i, "mem_used_percent" => 46.0}
        end)
      end

      Fixtures.hourly_metrics_fixture(busy, firmware.uuid, now, @hours, fn _ ->
        %{"mem_size_mb" => 1784.0, "cpu_usage_percent" => 80.0, "mem_used_percent" => 47.0}
      end)

      comparison = Outliers.compare(product, busy.id, now)

      assert comparison.group == %{
               firmware_uuid: firmware.uuid,
               firmware: %{version: firmware.version, platform: firmware.platform},
               ram_mb: 1784,
               devices: 13,
               compared?: true
             }

      assert [%{key: "cpu_usage_percent", direction: :high}] = comparison.outlying

      # 10 to 21, and 80: the seventh of the thirteen is 16.
      assert %{value: 80.0, typical: 16.0, outlier: %{key: "cpu_usage_percent"}} =
               comparison.metrics["cpu_usage_percent"]

      assert %{value: 47.0, typical: 46.0, outlier: nil} = comparison.metrics["mem_used_percent"]
      refute Map.has_key?(comparison.metrics, "mem_size_mb")

      hours = comparison.series["cpu_usage_percent"]
      assert length(hours) == @hours
      assert Enum.all?(hours, &(&1.value == 80.0 and &1.low <= &1.typical and &1.typical <= &1.high))
    end

    test "a group too small to compare has no hours to show", context do
      %{product: product, firmware: firmware, now: now} = context
      [device | others] = devices(context, 4)

      for other <- others,
          do:
            Fixtures.hourly_metrics_fixture(other, firmware.uuid, now, @hours, fn _ -> %{"cpu_usage_percent" => 4.0} end)

      Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, fn _ -> %{"cpu_usage_percent" => 80.0} end)

      assert %{group: %{devices: 4, compared?: false}, outlying: [], metrics: metrics, series: series} =
               Outliers.compare(product, device.id, now)

      assert metrics == %{}
      assert series == %{}
    end

    test "nil for a device with no readings in the last day", context do
      %{product: product, firmware: firmware, now: now} = context
      [device] = devices(context, 1)

      Fixtures.hourly_metrics_fixture(device, firmware.uuid, DateTime.add(now, -2, :day), @hours, fn _ ->
        %{"cpu_usage_percent" => 4.0}
      end)

      assert Outliers.compare(product, device.id, now) == nil
    end
  end

  test "spread/5 is where each of a group's devices sits on each metric asked for", context do
    %{product: product, firmware: firmware, now: now} = context
    small = devices(context, 3)
    large = devices(context, 2)

    for {device, i} <- Enum.with_index(small) do
      Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, fn _ ->
        %{"mem_size_mb" => 1784.0, "mem_used_percent" => 20.0 + i, "counter_#{i}" => 1.0}
      end)
    end

    for device <- large do
      Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, fn _ ->
        %{"mem_size_mb" => 8143.0, "mem_used_percent" => 5.0}
      end)
    end

    spread = Outliers.spread(product, {firmware.uuid, 1784}, "24h", ["mem_used_percent"], now)
    assert %{"mem_used_percent" => values} = spread
    assert Map.keys(spread) == ["mem_used_percent"]

    assert Enum.sort(values) == Enum.sort(for {device, i} <- Enum.with_index(small), do: {device.id, 20.0 + i})
  end

  test "lines/5 is each device's hours on a metric, over its group's band", context do
    %{product: product, firmware: firmware, now: now} = context
    # Eleven, so the group still has ten reporting in the hour the busy one
    # doesn't.
    [busy | calm] = devices(context, 11)
    few = devices(context, 2)

    for {device, i} <- Enum.with_index(calm) do
      Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, fn _ ->
        %{"mem_size_mb" => 1784.0, "cpu_usage_percent" => 10.0 + i}
      end)
    end

    Fixtures.hourly_metrics_fixture(busy, firmware.uuid, now, @hours, fn hour ->
      if hour == 1, do: %{"mem_size_mb" => 1784.0}, else: %{"mem_size_mb" => 1784.0, "cpu_usage_percent" => 80.0}
    end)

    for device <- few do
      Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, fn _ ->
        %{"mem_size_mb" => 8143.0, "cpu_usage_percent" => 50.0}
      end)
    end

    lines =
      Outliers.lines(
        product,
        {firmware.uuid, 1784},
        [{busy.id, "cpu_usage_percent"}, {busy.id, "load_1min"}],
        "24h",
        now
      )

    # A metric nobody in the group reports has no band, so no line.
    assert Map.keys(lines) == [{busy.id, "cpu_usage_percent"}]

    # Every hour of the band, oldest first, with a gap where it didn't report.
    hours = lines[{busy.id, "cpu_usage_percent"}]
    assert length(hours) == @hours
    assert Enum.sort_by(hours, & &1.at) == hours
    assert Enum.map(hours, & &1.value) == List.duplicate(80.0, @hours - 1) ++ [nil]
    assert Enum.all?(hours, &(&1.low <= &1.typical and &1.typical <= &1.high))

    # The other group is too small for a band.
    assert Outliers.lines(product, {firmware.uuid, 8143}, [{hd(few).id, "cpu_usage_percent"}], "24h", now) == %{}
    assert Outliers.lines(product, {firmware.uuid, 1784}, [], "24h", now) == %{}
  end

  test "families/0 and family/1 sort metrics for the Outliers reason" do
    assert Outliers.families() == ~w(memory temperature cpu load disk other)
    assert Outliers.family("mem_used_mb") == "memory"
    assert Outliers.family("load_15min") == "load"
    assert Outliers.family("signal_strength") == "other"
  end

  describe "the metrics a product compares" do
    test "are the defaults until it lists its own", %{product: product} do
      assert product.outlier_metrics == []
      assert Outliers.metrics(product) == ~w(cpu_usage_percent mem_used_percent load_5min disk_used_percentage)

      assert [
               %OutlierMetric{key: "cpu_usage_percent", direction: :either, min_difference: 10.0},
               %OutlierMetric{key: "mem_used_percent", direction: :either, min_difference: 10.0},
               %OutlierMetric{key: "load_5min", direction: :either, min_difference: 0.5},
               %OutlierMetric{key: "disk_used_percentage", direction: :higher, min_difference: 10.0}
             ] = Outliers.settings(product)
    end

    test "are judged by their saved settings, else by each metric's defaults", %{product: product} do
      saved = %OutlierMetric{key: "cpu_temp", direction: :either, min_difference: 5.0}

      product = %{
        product
        | outlier_metrics: ["cpu_temp", "mem_used_mb", "wifi_rssi"],
          outlier_metric_settings: [saved]
      }

      # A node on an earlier release writes only the names, so a metric with
      # no settings goes by its defaults: a built-in one's own, and one a
      # device names itself with no minimum, either way.
      assert Outliers.settings(product) == [
               saved,
               %OutlierMetric{key: "mem_used_mb", direction: :either, min_difference: 100.0},
               %OutlierMetric{key: "wifi_rssi", direction: :either, min_difference: nil}
             ]

      assert Outliers.metrics(product) == ["cpu_temp", "mem_used_mb", "wifi_rssi"]
      assert Outliers.compared_families(product) == ["memory", "temperature", "other"]
    end

    test "store nothing when they're the defaults, in any order" do
      assert Outliers.stored_metrics(Outliers.default_settings()) == []
      assert Outliers.stored_metrics(Enum.reverse(Outliers.default_settings())) == []

      changed = [%{hd(Outliers.default_settings()) | min_difference: 20.0} | tl(Outliers.default_settings())]
      assert Outliers.stored_metrics(changed) == changed

      one = [%OutlierMetric{key: "cpu_usage_percent", direction: :either, min_difference: 10.0}]
      assert Outliers.stored_metrics(one) == one
    end

    test "take single metrics, no size, a minimum over 0, and no more than ten" do
      setting = &%OutlierMetric{key: &1}

      assert Outliers.check_metrics([]) == :ok
      assert Outliers.check_metrics([setting.("mem_used_percent"), setting.("wifi_rssi")]) == :ok

      assert Outliers.check_metrics([setting.("wifi_rssi"), setting.("wifi_rssi")]) ==
               {:error, "has a metric more than once"}

      assert Outliers.check_metrics([setting.("mem_size_mb")]) ==
               {:error, "has a metric that describes a device's size"}

      bad = {:error, "has a metric that isn't a name, or a minimum difference that isn't more than 0"}
      assert Outliers.check_metrics([setting.("")]) == bad
      assert Outliers.check_metrics([%OutlierMetric{key: "wifi_rssi", min_difference: -1.0}]) == bad
      assert Outliers.check_metrics(["wifi_rssi"]) == bad

      assert Outliers.check_metrics(for(i <- 1..10, do: setting.("custom_#{i}"))) == :ok

      assert Outliers.check_metrics(for(i <- 1..11, do: setting.("custom_#{i}"))) ==
               {:error, "should have at most 10 metrics"}
    end
  end

  test "only the metrics the product compares are read", context do
    %{product: product, firmware: firmware, now: now} = context
    group = devices(context, 12)
    [loud] = devices(context, 1)

    for {device, i} <- Enum.with_index(group) do
      Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, %{
        "cpu_usage_percent" => 1.0 + i * 0.01,
        "wifi_rssi" => -50.0 - i * 0.01
      })
    end

    Fixtures.hourly_metrics_fixture(loud, firmware.uuid, now, @hours, %{
      "cpu_usage_percent" => 1.0,
      "wifi_rssi" => -90.0
    })

    # Its own metric isn't one of the defaults, so nobody stands out.
    assert Outliers.find(product, "24h", now).devices == []

    product = %{product | outlier_metrics: ["wifi_rssi"]}
    assert [%{id: id, metrics: [%{key: "wifi_rssi", direction: :low}]}] = Outliers.find(product, "24h", now).devices
    assert id == loud.id
    refute Map.has_key?(Outliers.compare(product, loud.id, now).metrics, "cpu_usage_percent")
  end

  test "last_week/3 says what comparing on a metric would have flagged over the last week, at any setting", context do
    %{product: product, firmware: firmware, now: now} = context
    group = devices(context, 12)
    [loud, quiet] = devices(context, 2)
    two_days_ago = DateTime.add(now, -2, :day)

    for {device, i} <- Enum.with_index(group) do
      Fixtures.hourly_metrics_fixture(device, firmware.uuid, two_days_ago, @hours, %{"wifi_rssi" => -50.0 - i * 0.1})
    end

    Fixtures.hourly_metrics_fixture(loud, firmware.uuid, two_days_ago, @hours, %{"wifi_rssi" => -90.0})
    Fixtures.hourly_metrics_fixture(quiet, firmware.uuid, two_days_ago, @hours, %{"wifi_rssi" => -25.0})

    week = Outliers.last_week(product, "wifi_rssi", now)
    assert %{groups: 1, devices: 14, usual: usual, outliers: outliers} = week
    assert is_float(usual)

    # Each the most it could be from its peers' median and still be flagged.
    assert %{high: nil, low: low} = Enum.find(outliers, &(&1.device_id == loud.id))
    assert_in_delta low, 39.5, 0.2
    assert %{high: high, low: nil} = Enum.find(outliers, &(&1.device_id == quiet.id))
    assert_in_delta high, 25.5, 0.2

    either = %OutlierMetric{key: "wifi_rssi"}
    assert Outliers.flagged_last_week(week, either) == 2
    assert Outliers.flagged_last_week(week, %{either | min_difference: 30.0}) == 1
    assert Outliers.flagged_last_week(week, %{either | min_difference: 50.0}) == 0
    assert Outliers.flagged_last_week(week, %{either | direction: :higher}) == 1
    assert Outliers.flagged_last_week(week, %{either | direction: :higher, min_difference: 30.0}) == 0

    # Nobody reports it, so there's no group to compare in.
    assert Outliers.last_week(product, "soil_moisture", now) == %{groups: 0, devices: 0, usual: nil, outliers: []}
  end

  test "last_reported/3 says how lately each metric was reported", context do
    %{product: product, firmware: firmware, now: now} = context
    [device, other] = devices(context, 2)

    Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, 2, %{"cpu_usage_percent" => 4.0})
    Fixtures.hourly_metrics_fixture(other, firmware.uuid, now, 2, %{"cpu_usage_percent" => 4.0})
    Fixtures.hourly_metrics_fixture(device, firmware.uuid, DateTime.add(now, -3, :day), 2, %{"cpu_temp" => 40.0})

    assert %{"cpu_usage_percent" => {:devices, 2}, "cpu_temp" => {:last, at}, "wifi_rssi" => :none} =
             Outliers.last_reported(product, ["cpu_usage_percent", "cpu_temp", "wifi_rssi"], now)

    assert DateTime.diff(now, at, :hour) in 48..72
    assert Outliers.last_reported(product, [], now) == %{}
  end

  defp devices(%{org: org, product: product, firmware: firmware}, count) do
    for _ <- 1..count, do: Fixtures.device_fixture(org, product, firmware)
  end
end
