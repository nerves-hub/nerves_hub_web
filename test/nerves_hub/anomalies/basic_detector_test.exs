defmodule NervesHub.Anomalies.BasicDetectorTest do
  # Every query is scoped to the test's own product, so readings other tests
  # leave in ClickHouse never reach its ranges.
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts.Scope
  alias NervesHub.AnalyticsRepo
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Anomalies.BasicDetector
  alias NervesHub.Anomalies.RangeRun
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.Fixtures
  alias NervesHub.Products.Product
  alias NervesHub.Support.Queries

  @moduletag :tmp_dir

  @firmware "8a1c6b0e-3e0a-4f43-9d6b-7a3c9a1f0b2e"
  @band %{low: 1180.0, typical: 1210.0, high: 1240.0, firmware_uuid: @firmware, means: 400}

  @memory %{key: "mem_used_mb", direction: :up, resolution: 25.0, min_change: 50.0}

  # Wi-Fi signal strength, a metric a product might watch for falls.
  @signal %{key: "wifi_rssi", direction: :down, resolution: 1.0, min_change: 6.0}
  @signal_band %{low: -62.0, typical: -58.0, high: -55.0, firmware_uuid: @firmware, means: 400}

  # A quarter-hour start, an hour after midnight, so the windows are easy to
  # reason about.
  @t0 ~U[2026-12-01 01:00:00Z]

  defp quarters(means, firmware \\ @firmware) do
    means
    |> Enum.with_index()
    |> Enum.map(fn {mean, i} -> %{at: DateTime.add(@t0, i * 15, :minute), mean: mean / 1, firmware_uuid: firmware} end)
  end

  defp open(overrides \\ %{}) do
    Map.merge(
      %{
        direction: :up,
        stage: :suspected,
        started_at: @t0,
        usual_low: 1180.0,
        usual_high: 1240.0,
        peak: 1350.0,
        latest_at: @t0,
        last_outside_at: @t0,
        firmware_uuid: @firmware
      },
      overrides
    )
  end

  defp default_metric(key), do: Enum.find(Anomalies.default_metrics(), &(&1.key == key))

  describe "fire_at/2" do
    test "is a range-width above the top, or the minimum change, whichever is more" do
      # 60 MB wide beats the 50 MB change.
      assert BasicDetector.fire_at(@memory, @band) == 1300.0

      # A 10 MB range is narrower than the change.
      assert BasicDetector.fire_at(@memory, %{low: 1230.0, high: 1240.0}) == 1290.0

      # A flat range still has a width: the metric's resolution.
      assert BasicDetector.fire_at(default_metric("load_5min"), %{low: 0.4, high: 0.4}) == 0.9
      assert BasicDetector.fire_at(default_metric("cpu_usage_percent"), %{low: 10.0, high: 30.0}) == 50.0
    end

    test "is below the bottom for a metric that falls" do
      # 7 dB wide beats the 6 dB change.
      assert BasicDetector.fire_at(@signal, @signal_band) == -69.0

      # A 2 dB range is narrower than the change.
      assert BasicDetector.fire_at(@signal, %{low: -60.0, high: -58.0}) == -66.0
    end
  end

  describe "judge_new/3" do
    test "fires on 3 means in a row at or over the line, still above at the newest" do
      assert nil == BasicDetector.judge_new(@memory, quarters([1200, 1300, 1300]), @band)

      assert %{started_at: started_at, latest: 1300.0, peak: 1310.0, usual_high: 1240.0} =
               BasicDetector.judge_new(@memory, quarters([1200, 1250, 1300, 1310, 1300]), @band)

      # It started at the first mean above the range, not the first over the line.
      assert started_at == DateTime.add(@t0, 15, :minute)
    end

    test "needs the run to be unbroken" do
      assert nil == BasicDetector.judge_new(@memory, quarters([1300, 1300, 1290, 1300, 1300]), @band)
    end

    test "only counts the means since the metric last came back inside" do
      # Over the line for an hour, back inside, then above again: the old run
      # doesn't raise a new anomaly with the first mean back above.
      assert nil == BasicDetector.judge_new(@memory, quarters([1300, 1300, 1300, 1200, 1260]), @band)
    end

    test "doesn't judge means on firmware other than the range's" do
      assert nil == BasicDetector.judge_new(@memory, quarters([1300, 1300, 1300], "other"), @band)
    end

    test "fires on a fall for a metric that falls, with its lowest mean as the peak" do
      # Above the range is fine for a metric that falls.
      assert nil == BasicDetector.judge_new(@signal, quarters([-40, -40, -40]), @signal_band)

      # Below the bottom, but not past the line, three times over.
      assert nil == BasicDetector.judge_new(@signal, quarters([-66, -66, -66]), @signal_band)

      assert %{direction: :down, started_at: started_at, latest: -70.0, peak: -74.0, usual_low: -62.0} =
               BasicDetector.judge_new(@signal, quarters([-58, -64, -70, -74, -70]), @signal_band)

      assert started_at == DateTime.add(@t0, 15, :minute)
    end
  end

  describe "judge_open/3" do
    test "ends it offline with no reading in the window" do
      assert {:finish, :offline, %{ended_at: @t0}} = BasicDetector.judge_open(open(), [], @t0)
    end

    test "ends it on a firmware change, at the first mean on the new firmware" do
      quarters = quarters([1300, 1300]) ++ (quarters([0, 0, 1200, 1200], "new") |> Enum.drop(2))

      assert {:finish, :reset, %{ended_at: ended_at}} = BasicDetector.judge_open(open(), quarters, @t0)
      assert ended_at == DateTime.add(@t0, 30, :minute)
    end

    test "recovers after 4 means in a row back inside, from the first of them" do
      assert {:check, _} = BasicDetector.judge_open(open(), quarters([1300, 1200, 1200, 1200]), @t0)

      assert {:finish, :recovered, %{ended_at: ended_at}} =
               BasicDetector.judge_open(open(), quarters([1300, 1200, 1200, 1240, 1200]), @t0)

      assert ended_at == DateTime.add(@t0, 15, :minute)
    end

    test "confirms at 12 hours" do
      quarters = quarters([1300, 1300])

      assert {:check, _} = BasicDetector.judge_open(open(), quarters, DateTime.add(@t0, 11, :hour))

      now = DateTime.add(@t0, 12, :hour)
      assert {:confirm, %{confirmed_at: ^now}} = BasicDetector.judge_open(open(), quarters, now)

      assert {:check, _} = BasicDetector.judge_open(open(%{stage: :confirmed}), quarters, now)
    end

    test "is judged against the range it kept, not a newer one" do
      # A range refreshed after the rise would put 1300 inside it; the open
      # anomaly kept 1240 as its top, so it stays open.
      assert {:check, %{latest: 1300.0, peak: 1350.0}} =
               BasicDetector.judge_open(open(), quarters([1300, 1300, 1300, 1300, 1300]), @t0)
    end

    test "records the latest, the peak and when it was last outside" do
      assert {:check, seen} = BasicDetector.judge_open(open(), quarters([1400, 1300, 1230]), @t0)

      assert seen.latest == 1230.0
      assert seen.peak == 1400.0
      assert seen.last_outside_at == DateTime.add(@t0, 15, :minute)
    end

    test "judges a fall against the bottom of the range it kept" do
      fall = open(%{direction: :down, usual_low: -62.0, usual_high: -55.0, peak: -70.0})

      # Back above the bottom for three means: not yet recovered.
      assert {:check, seen} = BasicDetector.judge_open(fall, quarters([-75, -60, -60, -60]), @t0)
      assert seen.peak == -75.0
      assert seen.last_outside_at == @t0

      assert {:finish, :recovered, %{ended_at: ended_at}} =
               BasicDetector.judge_open(fall, quarters([-75, -60, -60, -62, -58]), @t0)

      assert ended_at == DateTime.add(@t0, 15, :minute)
    end
  end

  describe "against ClickHouse" do
    setup %{tmp_dir: tmp_dir} do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user)
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      product = product |> Product.anomalies_changeset(:on) |> Repo.update!()

      now = DateTime.utc_now()
      seconds = DateTime.to_unix(now)
      until = DateTime.from_unix!(seconds - rem(seconds, 900))

      %{org: org, user: user, product: product, firmware: firmware, until: until}
    end

    defp bands(product) do
      %{rows: rows} =
        AnalyticsRepo.query!(
          "SELECT device_id, toString(key), toString(firmware_uuid), low, typical, high, means FROM anomaly_bands FINAL WHERE product_id = {$0:UInt64} ORDER BY device_id, key",
          [product.id]
        )

      rows
    end

    test "works out ranges from a day of means on the device's newest firmware", context do
      %{org: org, product: product, firmware: firmware, until: until} = context
      device = Fixtures.device_fixture(org, product, firmware)
      short = Fixtures.device_fixture(org, product, firmware)

      # Two days on old firmware at a higher level, then two days on the
      # newest. Only the newest counts.
      Fixtures.quarter_metrics_fixture(device, "old", DateTime.add(until, -2, :day), 192, %{"mem_used_mb" => 2000})

      Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 192, fn quarter ->
        %{"mem_used_mb" => 1000 + rem(quarter, 10) * 10, "cpu_temp" => 50}
      end)

      # Less than a day of means: no range.
      Fixtures.quarter_metrics_fixture(short, firmware.uuid, until, 90, %{"mem_used_mb" => 500})

      assert :ok = BasicDetector.compute_bands(product, DateTime.add(until, 5, :minute))

      assert [[device_id, "mem_used_mb", uuid, low, typical, high, 192]] = bands(product)
      assert device_id == device.id
      assert uuid == firmware.uuid
      assert low == 1010.0
      assert typical == 1040.0
      assert high == 1080.0
    end

    test "learns a range again after a gap of more than 2 hours", context do
      %{org: org, product: product, firmware: firmware, until: until} = context
      device = Fixtures.device_fixture(org, product, firmware)

      # A day and a half before the gap, a day after it.
      Fixtures.quarter_metrics_fixture(device, firmware.uuid, DateTime.add(until, -27, :hour), 144, %{
        "cpu_usage_percent" => 80
      })

      Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 100, %{"cpu_usage_percent" => 20})

      assert :ok = BasicDetector.compute_bands(product, until)
      assert [[_device_id, "cpu_usage_percent", _uuid, 20.0, 20.0, 20.0, 100]] = bands(product)
    end

    test "learns a range again from after a dismissal", context do
      %{org: org, user: user, product: product, firmware: firmware, until: until} = context
      device = Fixtures.device_fixture(org, product, firmware)

      Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 192, %{"mem_used_mb" => 1000})

      {:ok, %{id: id}} =
        Anomalies.suspect(product.id, %{
          device_id: device.id,
          key: "mem_used_mb",
          detector: "basic",
          detector_version: "1",
          started_at: until,
          detected_at: until,
          usual_low: 1.0,
          typical: 1.0,
          usual_high: 1.0,
          latest: 1000.0,
          latest_at: until,
          peak: 1000.0,
          last_outside_at: until
        })

      {:ok, _} = user |> Scope.for_user() |> Scope.put_org(org) |> Anomalies.dismiss(id, :expected, nil)

      # Only means after the dismissal count, and there aren't a day of them.
      assert :ok = BasicDetector.compute_bands(product, DateTime.add(until, 1, :hour))
      assert bands(product) == []
    end

    test "a check raises, then judges, an anomaly", context do
      %{org: org, product: product, firmware: firmware, until: until} = context
      device = Fixtures.device_fixture(org, product, firmware)
      quiet = Fixtures.device_fixture(org, product, firmware)

      # A day steady at 1,000 MB with a little wobble, up to 1,060 MB.
      for target <- [device, quiet] do
        Fixtures.quarter_metrics_fixture(target, firmware.uuid, DateTime.add(until, -2, :hour), 120, fn quarter ->
          %{"mem_used_mb" => 1000 + rem(quarter, 4) * 20}
        end)
      end

      assert :ok = BasicDetector.compute_bands(product, DateTime.add(until, -2, :hour))

      # Then the last two hours: the device steps up to 1,200 MB for the last
      # four quarter-hours; the quiet one stays.
      Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 8, fn quarter ->
        %{"mem_used_mb" => if(quarter <= 4, do: 1200, else: 1020)}
      end)

      Fixtures.quarter_metrics_fixture(quiet, firmware.uuid, until, 8, %{"mem_used_mb" => 1020})

      now = DateTime.add(until, 5, :minute)
      assert {:ok, %{raised: 1, ended: 0}} = BasicDetector.check(product, now)

      assert [%Anomaly{} = anomaly] = Repo.all(Anomaly)
      assert anomaly.device_id == device.id
      assert anomaly.started_at == DateTime.add(until, -60, :minute)
      assert anomaly.usual_high == 1060.0
      assert anomaly.latest == 1200.0
      assert anomaly.firmware_uuid == firmware.uuid

      # Run again: nothing new, and the open one is checked.
      assert {:ok, %{raised: 0, checked: 1}} = BasicDetector.check(product, now)

      # Twelve hours on, with the device still reporting high, it's confirmed.
      later = DateTime.add(until, 12, :hour)
      Fixtures.quarter_metrics_fixture(device, firmware.uuid, later, 8, %{"mem_used_mb" => 1200})
      assert {:ok, %{confirmed: 1}} = BasicDetector.check(product, DateTime.add(later, 5, :minute))
      assert %Anomaly{stage: :confirmed} = Repo.reload!(anomaly)

      # Two hours with nothing from the device ends it.
      assert {:ok, %{ended: 1}} = BasicDetector.check(product, DateTime.add(later, 3, :hour))
      assert %Anomaly{end_reason: :offline} = Repo.reload!(anomaly)
    end

    test "a check writes many anomalies and their Activity entries with one statement each", context do
      %{org: org, product: product, firmware: firmware, until: until} = context
      devices = for _ <- 1..5, do: Fixtures.device_fixture(org, product, firmware)

      for device <- devices do
        Fixtures.quarter_metrics_fixture(device, firmware.uuid, DateTime.add(until, -2, :hour), 120, fn quarter ->
          %{"mem_used_mb" => 1000 + rem(quarter, 4) * 20}
        end)
      end

      assert :ok = BasicDetector.compute_bands(product, DateTime.add(until, -2, :hour))

      for device <- devices do
        Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 8, fn quarter ->
          %{"mem_used_mb" => if(quarter <= 4, do: 1200, else: 1020)}
        end)
      end

      # A stage's UPDATE joins a list of values; the anomalies and their
      # Activity entries are each one INSERT.
      writes = fn queries ->
        Enum.filter(
          queries,
          &(&1 =~ ~r/^(INSERT INTO "(device_health_detections|audit_logs)"|UPDATE "device_health_detections".*VALUES)/s)
        )
      end

      check = fn at -> Queries.capture(fn -> BasicDetector.check(product, at) end) end

      assert {{:ok, %{raised: 5}}, queries} = check.(DateTime.add(until, 5, :minute))
      assert [_anomalies, _activity] = writes.(queries)

      later = DateTime.add(until, 12, :hour)

      for device <- devices do
        Fixtures.quarter_metrics_fixture(device, firmware.uuid, later, 8, %{"mem_used_mb" => 1200})
      end

      assert {{:ok, %{confirmed: 5}}, queries} = check.(DateTime.add(later, 5, :minute))
      assert [_anomalies, _activity] = writes.(queries)

      assert {{:ok, %{ended: 5}}, queries} = check.(DateTime.add(later, 3, :hour))
      assert [_anomalies, _activity] = writes.(queries)

      for kind <- [:anomaly_suspected, :anomaly_confirmed, :anomaly_ended] do
        assert AuditLog |> where(kind: ^kind) |> Repo.aggregate(:count) == 5
      end
    end

    test "a check counts each mean once when two refreshes land in the same quarter-hour", context do
      %{org: org, product: product, firmware: firmware, until: until} = context
      device = Fixtures.device_fixture(org, product, firmware)

      Fixtures.quarter_metrics_fixture(device, firmware.uuid, DateTime.add(until, -2, :hour), 120, %{
        "mem_used_mb" => 1000
      })

      # The cron's refresh and one queued by switching the product on, both
      # stamped with the same quarter-hour.
      refreshed_at = DateTime.add(until, -2, :hour)
      assert :ok = BasicDetector.compute_bands(product, refreshed_at)
      assert :ok = BasicDetector.compute_bands(product, DateTime.add(refreshed_at, 7, :minute))

      # Two quarter-hours over the line are one short of raising.
      Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 8, fn quarter ->
        %{"mem_used_mb" => if(quarter <= 2, do: 1200, else: 1000)}
      end)

      assert {:ok, %{raised: 0}} = BasicDetector.check(product, DateTime.add(until, 5, :minute))
    end

    test "a check doesn't raise against a range worked out before a dismissal", context do
      %{org: org, user: user, product: product, firmware: firmware, until: until} = context
      device = Fixtures.device_fixture(org, product, firmware)

      Fixtures.quarter_metrics_fixture(device, firmware.uuid, DateTime.add(until, -2, :hour), 120, %{
        "mem_used_mb" => 1000
      })

      assert :ok = BasicDetector.compute_bands(product, DateTime.add(until, -2, :hour))
      Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 8, %{"mem_used_mb" => 1200})

      assert {:ok, %{raised: 1}} = BasicDetector.check(product, DateTime.add(until, 5, :minute))
      [anomaly] = Repo.all(Anomaly)
      {:ok, _} = user |> Scope.for_user() |> Scope.put_org(org) |> Anomalies.dismiss(anomaly.id, :expected, nil)

      assert {:ok, %{raised: 0}} = BasicDetector.check(product, DateTime.add(until, 5, :minute))
    end

    test "stamps the ranges with the product's metrics version, and records the run", context do
      %{org: org, user: user, product: product, firmware: firmware, until: until} = context
      device = Fixtures.device_fixture(org, product, firmware)

      Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 120, %{"mem_used_mb" => 1000, "load_1min" => 0.5})

      {:ok, product} = Anomalies.save_metrics(product, [memory_attrs(%{min_change: 80.0})], user)
      assert :ok = BasicDetector.compute_bands(product, until)

      # Only the metric it watches, and not the 1 minute load, which no
      # product watches unless it chooses to.
      %{rows: rows} =
        AnalyticsRepo.query!(
          "SELECT toString(key), metrics_version FROM anomaly_bands FINAL WHERE product_id = {$0:UInt64}",
          [product.id]
        )

      assert rows == [["mem_used_mb", 1]]
      assert %RangeRun{metrics_version: 1} = Repo.get_by!(RangeRun, product_id: product.id, detector: "basic")
    end

    test "a check raises nothing until ranges of the product's current version are ready", context do
      %{org: org, user: user, product: product, firmware: firmware, until: until} = context
      device = Fixtures.device_fixture(org, product, firmware)

      Fixtures.quarter_metrics_fixture(device, firmware.uuid, DateTime.add(until, -2, :hour), 120, %{
        "mem_used_mb" => 1000
      })

      assert :ok = BasicDetector.compute_bands(product, DateTime.add(until, -2, :hour))
      Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 8, %{"mem_used_mb" => 1200})

      # Saved since the ranges were worked out: they're of the old version.
      {:ok, product} = Anomalies.save_metrics(product, [memory_attrs(%{min_change: 100.0})], user)
      assert {:ok, %{raised: 0}} = BasicDetector.check(product, DateTime.add(until, 5, :minute))

      assert :ok = BasicDetector.compute_bands(product, DateTime.add(until, -2, :hour))
      assert {:ok, %{raised: 1}} = BasicDetector.check(product, DateTime.add(until, 5, :minute))
    end

    test "raises a fall of a metric the product watches for falls", context do
      %{org: org, user: user, product: product, firmware: firmware, until: until} = context
      device = Fixtures.device_fixture(org, product, firmware)

      {:ok, product} = Anomalies.save_metrics(product, [@signal], user)

      Fixtures.quarter_metrics_fixture(device, firmware.uuid, DateTime.add(until, -2, :hour), 120, fn quarter ->
        %{"wifi_rssi" => -58 - rem(quarter, 3)}
      end)

      assert :ok = BasicDetector.compute_bands(product, DateTime.add(until, -2, :hour))

      # A rise is left alone; the last hour's fall to -75 dBm isn't.
      Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 8, fn quarter ->
        %{"wifi_rssi" => if(quarter <= 4, do: -75, else: -30)}
      end)

      assert {:ok, %{raised: 1}} = BasicDetector.check(product, DateTime.add(until, 5, :minute))

      assert [%Anomaly{key: "wifi_rssi", direction: :down, latest: -75.0, peak: -75.0, usual_low: -60.0}] =
               Repo.all(Anomaly)
    end

    test "still judges an open anomaly of a metric the product no longer watches", context do
      %{org: org, product: product, firmware: firmware, until: until} = context
      device = Fixtures.device_fixture(org, product, firmware)

      # Raised by an earlier release, which judged the 1 minute load.
      # `Anomalies.suspect/2` refuses a metric the product doesn't watch now,
      # so it's written as that release left it.
      product
      |> Anomaly.create_changeset(%{
        device_id: device.id,
        key: "load_1min",
        detector: "basic",
        detector_version: "1",
        started_at: DateTime.add(until, -3, :hour),
        detected_at: DateTime.add(until, -3, :hour),
        usual_low: 0.2,
        typical: 0.3,
        usual_high: 0.4,
        latest: 2.0,
        latest_at: DateTime.add(until, -2, :hour),
        peak: 2.0,
        last_outside_at: DateTime.add(until, -2, :hour),
        firmware_uuid: firmware.uuid
      })
      |> Repo.insert!()

      # Back inside: it recovers, rather than ending as offline for want of
      # readings the check didn't ask for.
      Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 8, %{"load_1min" => 0.3})

      assert {:ok, %{ended: 1}} = BasicDetector.check(product, DateTime.add(until, 5, :minute))
      assert [%Anomaly{end_reason: :recovered}] = Repo.all(Anomaly)
    end
  end

  defp memory_attrs(overrides) do
    Map.merge(@memory, overrides)
  end
end
