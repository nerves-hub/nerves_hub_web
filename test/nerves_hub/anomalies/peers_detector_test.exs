defmodule NervesHub.Anomalies.PeersDetectorTest do
  # Every query is scoped to the test's own product, so readings other tests
  # leave in ClickHouse's `device_metrics` never reach its groups.
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Anomalies.PeersDetector
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.Fixtures
  alias NervesHub.Insights.OutlierMetric
  alias NervesHub.Insights.Outliers
  alias NervesHub.Products
  alias NervesHub.Products.Product
  alias NervesHub.Support.Queries
  alias NervesHub.Workers.RefreshHealthStatus

  @moduletag :tmp_dir

  @hours 8

  setup %{tmp_dir: tmp_dir} do
    owner = Fixtures.user_fixture()
    org = Fixtures.org_fixture(owner)
    product = Fixtures.product_fixture(owner, org)
    org_key = Fixtures.org_key_fixture(org, owner, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    other_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    now = DateTime.utc_now()

    product = set_mode(product, :on)

    context = %{owner: owner, org: org, product: product, firmware: firmware, other_firmware: other_firmware, now: now}

    for device <- devices(context, 12, %{tags: ["fleet"]}) do
      Fixtures.hourly_metrics_fixture(device, firmware.uuid, now, @hours, %{"mem_used_percent" => 46.0})
    end

    Map.put(context, :busy, hot_device(context))
  end

  describe "check/2" do
    test "raises a suspected episode for a device far from its peers", %{product: product, busy: busy} = context do
      assert {:ok, %{raised: 1, confirmed: 0, ended: 0}} = PeersDetector.check(product.id, context.now)

      assert [anomaly] = Anomalies.open_for_product(product.id, "peers")

      assert %{
               device_id: busy_id,
               key: "mem_used_percent",
               direction: :up,
               detector: "peers",
               detector_version: "1",
               stage: :suspected,
               latest: 73.0,
               peak: 73.0,
               typical: typical
             } = anomaly

      assert busy_id == busy.id
      assert_in_delta typical, 46.0, 0.5
      assert anomaly.usual_low < typical and typical < anomaly.usual_high
      assert anomaly.usual_high < 73.0
      assert anomaly.firmware_uuid == context.firmware.uuid

      assert %{
               "family" => "memory",
               "group_devices" => 13,
               "hours" => @hours,
               "share" => 1.0,
               "setting" => %{"direction" => "either", "min_difference" => 10.0}
             } = anomaly.metadata

      assert anomaly.metadata["version"] == context.firmware.version
    end

    test "a device below its peers goes down", %{product: product} = context do
      [cold] = devices(context, 1)
      Fixtures.hourly_metrics_fixture(cold, context.firmware.uuid, context.now, @hours, %{"mem_used_percent" => 20.0})

      assert {:ok, %{raised: 2}} = PeersDetector.check(product.id, context.now)

      assert %{direction: :down} =
               product.id |> Anomalies.open_for_product("peers") |> Enum.find(&(&1.device_id == cold.id))
    end

    test "records a check while the device stays unlike its peers, and confirms it after a day", context do
      %{product: product, now: now} = context
      {:ok, %{raised: 1}} = PeersDetector.check(product.id, now)

      assert {:ok, %{raised: 0, checked: 1, confirmed: 0}} = PeersDetector.check(product.id, now)

      Repo.update_all(Anomaly, set: [started_at: DateTime.add(now, -23, :hour)])
      assert {:ok, %{confirmed: 0}} = PeersDetector.check(product.id, now)

      # The hourly check a day later can start a few seconds early.
      Repo.update_all(Anomaly, set: [started_at: DateTime.add(now, -24 * 3600 + 5, :second)])

      assert {:ok, %{confirmed: 1}} = PeersDetector.check(product.id, now)
      confirmed_at = DateTime.truncate(now, :second)
      assert [%{stage: :confirmed, confirmed_at: ^confirmed_at}] = Anomalies.open_for_product(product.id, "peers")
    end

    test "raises, confirms and ends many episodes with one write each", %{product: product, now: now} = context do
      for _ <- 1..5, do: hot_device(context)
      # Every run also ends what's no longer compared, which is one UPDATE
      # however many it ends. A stage's write joins a list of values.
      writes = fn queries ->
        Enum.filter(
          queries,
          &(&1 =~ ~r/^(INSERT INTO "device_health_detections"|UPDATE "device_health_detections".*VALUES)/s)
        )
      end

      {{:ok, %{raised: 6}}, queries} = Queries.capture(fn -> PeersDetector.check(product.id, now) end)
      assert [insert] = writes.(queries)
      assert insert =~ "INSERT"

      Repo.update_all(Anomaly, set: [started_at: DateTime.add(now, -25, :hour)])
      {{:ok, %{confirmed: 6}}, queries} = Queries.capture(fn -> PeersDetector.check(product.id, now) end)
      assert [_update] = writes.(queries)

      later = DateTime.add(now, 3, :hour)
      {{:ok, %{ended: 6, raised: 0}}, queries} = Queries.capture(fn -> PeersDetector.check(product.id, later) end)
      assert [_update] = writes.(queries)
      assert Anomaly |> where(end_reason: :offline) |> Repo.aggregate(:count) == 6
    end

    test "ends an episode as recovered once the device is back with its peers", context do
      %{product: product, firmware: firmware, now: now} = context
      [settled] = devices(context, 1)
      Fixtures.hourly_metrics_fixture(settled, firmware.uuid, now, @hours, %{"mem_used_percent" => 46.0})
      {:ok, %{id: id}} = Anomalies.suspect(product.id, open_attrs(settled, firmware, now))

      assert {:ok, %{ended: 1}} = PeersDetector.check(product.id, now)
      ended_at = DateTime.truncate(now, :second)
      assert %Anomaly{end_reason: :recovered, ended_at: ^ended_at} = Repo.get!(Anomaly, id)
    end

    test "raises nothing for a dismissed outlier while its device is still unlike its peers", context do
      %{owner: owner, org: org, product: product, now: now} = context
      {:ok, %{raised: 1}} = PeersDetector.check(product.id, now)
      [%{id: id}] = Anomalies.open_for_product(product.id, "peers")
      {:ok, _dismissed} = Anomalies.dismiss(scope(owner, org), id, :not_a_problem, nil)

      assert {:ok, %{raised: 0, cleared: 0}} = PeersDetector.check(product.id, now)
      assert Anomalies.open_for_product(product.id, "peers") == []
      assert [%{id: ^id}] = Anomalies.dismissed_outliers(product.id)
    end

    test "clears a dismissed outlier once its device is back with its peers", context do
      %{owner: owner, org: org, product: product, firmware: firmware, now: now} = context
      [settled] = devices(context, 1, %{tags: ["fleet"]})
      Fixtures.hourly_metrics_fixture(settled, firmware.uuid, now, @hours, %{"mem_used_percent" => 46.0})
      {:ok, %{id: id}} = Anomalies.suspect(product.id, open_attrs(settled, firmware, now))
      {:ok, _dismissed} = Anomalies.dismiss(scope(owner, org), id, :expected, nil)

      assert {:ok, %{cleared: 1}} = PeersDetector.check(product.id, now)
      cleared_at = DateTime.truncate(now, :second)
      assert %Anomaly{cleared_at: ^cleared_at} = Repo.get!(Anomaly, id)
      assert Anomalies.dismissed_outliers(product.id) == []
    end

    test "clears a dismissed outlier found on other firmware, and judges it afresh", context do
      %{owner: owner, org: org, product: product, busy: busy, other_firmware: other_firmware, now: now} = context
      {:ok, %{id: id}} = Anomalies.suspect(product.id, open_attrs(busy, other_firmware, now))
      {:ok, _dismissed} = Anomalies.dismiss(scope(owner, org), id, :expected, nil)

      assert {:ok, %{cleared: 1, raised: 1}} = PeersDetector.check(product.id, now)
      assert %Anomaly{cleared_at: %DateTime{}} = Repo.get!(Anomaly, id)
      assert [%{device_id: device_id}] = Anomalies.open_for_product(product.id, "peers")
      assert device_id == busy.id
    end

    test "keeps a dismissed outlier quiet while its device isn't reporting", context do
      %{owner: owner, org: org, product: product, firmware: firmware, now: now} = context
      [quiet] = devices(context, 1, %{tags: ["fleet"]})
      {:ok, %{id: id}} = Anomalies.suspect(product.id, open_attrs(quiet, firmware, now))
      {:ok, _dismissed} = Anomalies.dismiss(scope(owner, org), id, :expected, nil)

      assert {:ok, %{cleared: 0}} = PeersDetector.check(product.id, now)
      assert [%{id: ^id}] = Anomalies.dismissed_outliers(product.id)
    end

    test "clears its dismissed outliers once outliers are switched off for the product", context do
      %{owner: owner, org: org, product: product, now: now} = context
      {:ok, %{raised: 1}} = PeersDetector.check(product.id, now)
      [%{id: id}] = Anomalies.open_for_product(product.id, "peers")
      {:ok, _dismissed} = Anomalies.dismiss(scope(owner, org), id, :not_a_problem, nil)

      {:ok, product} = Anomalies.save_outliers(product, %{enabled: false, metrics: []}, owner)

      assert %Anomaly{cleared_at: %DateTime{}} = Repo.get!(Anomaly, id)
      assert Anomalies.dismissed_outliers(product.id) == []
    end

    test "clears its dismissed outliers once the product's anomalies are switched off", context do
      %{owner: owner, org: org, product: product, now: now} = context
      {:ok, %{raised: 1}} = PeersDetector.check(product.id, now)
      [%{id: id}] = Anomalies.open_for_product(product.id, "peers")
      {:ok, _dismissed} = Anomalies.dismiss(scope(owner, org), id, :not_a_problem, nil)

      {:ok, _product} = Anomalies.switch(product, :off)

      assert %Anomaly{cleared_at: %DateTime{}} = Repo.get!(Anomaly, id)
      assert Anomalies.dismissed_outliers(product.id) == []
    end

    test "ends an episode as reset when the device's readings are on other firmware", context do
      %{product: product, firmware: firmware, now: now} = context
      [moved] = devices(context, 1)
      Fixtures.hourly_metrics_fixture(moved, context.other_firmware.uuid, now, 1, %{"mem_used_percent" => 46.0})
      {:ok, %{id: id}} = Anomalies.suspect(product.id, open_attrs(moved, firmware, now))

      assert {:ok, _counts} = PeersDetector.check(product.id, now)
      assert %Anomaly{end_reason: :reset} = Repo.get!(Anomaly, id)
    end

    test "ends an episode as offline when the device has stopped reporting", context do
      %{product: product, firmware: firmware, now: now} = context
      [quiet] = devices(context, 1)

      Fixtures.hourly_metrics_fixture(quiet, firmware.uuid, DateTime.add(now, -5, :hour), 2, %{
        "mem_used_percent" => 46.0
      })

      {:ok, %{id: id}} = Anomalies.suspect(product.id, open_attrs(quiet, firmware, now))

      assert {:ok, _counts} = PeersDetector.check(product.id, now)
      # Its last reading was before the episode began, and an episode can't
      # end before it started.
      assert %Anomaly{end_reason: :offline, started_at: started_at, ended_at: ended_at} = Repo.get!(Anomaly, id)
      assert ended_at == started_at
    end

    test "raises nothing for a device that has stopped reporting, though it's still found",
         %{product: product, now: now} do
      assert {:ok, %{raised: 0}} = PeersDetector.check(product.id, DateTime.add(now, 3, :hour))
      assert Anomalies.open_for_product(product.id, "peers") == []
    end

    test "ends a found episode as offline once its device has stopped reporting",
         %{product: product, busy: busy, now: now} do
      {:ok, %{raised: 1}} = PeersDetector.check(product.id, now)

      assert {:ok, %{raised: 0, ended: 1}} = PeersDetector.check(product.id, DateTime.add(now, 3, :hour))
      assert Anomalies.open_for_product(product.id, "peers") == []
      assert %Anomaly{end_reason: :offline} = Repo.get_by!(Anomaly, device_id: busy.id, detector: "peers")
    end

    test "raises nothing in a product whose anomalies are off", %{product: product} = context do
      set_mode(product, :off)

      assert {:ok, %{raised: 0}} = PeersDetector.check(product.id, context.now)
      assert Anomalies.open_for_product(product.id, "peers") == []
    end

    test "writes no Activity entries", %{product: product, busy: busy} = context do
      {:ok, _counts} = PeersDetector.check(product.id, context.now)
      Repo.update_all(Anomaly, set: [started_at: DateTime.add(context.now, -25, :hour)])
      {:ok, %{confirmed: 1}} = PeersDetector.check(product.id, context.now)

      assert AuditLog |> where(resource_id: ^busy.id) |> where([a], not is_nil(a.kind)) |> Repo.all() == []
    end

    test "switching the product's anomalies off ends its episodes without Activity entries",
         %{product: product, busy: busy} = context do
      {:ok, %{raised: 1}} = PeersDetector.check(product.id, context.now)
      [%{id: id}] = Anomalies.open_for_product(product.id, "peers")

      {:ok, _product} = Anomalies.switch(product, :off)

      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, id)
      assert AuditLog |> where(resource_id: ^busy.id) |> where([a], not is_nil(a.kind)) |> Repo.all() == []
    end

    test "ends its open episodes as switched off once outliers are off for the product",
         %{product: product} = context do
      {:ok, %{raised: 1}} = PeersDetector.check(product.id, context.now)
      [%{id: id}] = Anomalies.open_for_product(product.id, "peers")

      {:ok, _product} = Products.update_product(product, %{outliers_enabled: false})
      refute_enqueued(worker: RefreshHealthStatus)

      assert {:ok, %{raised: 0, ended: 1}} = PeersDetector.check(product.id, context.now)
      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, id)
      assert Anomalies.open_for_product(product.id, "peers") == []
      assert_enqueued(worker: RefreshHealthStatus, args: %{product_id: product.id})
    end
  end

  describe "save_outliers/3" do
    setup %{product: product, now: now} do
      {:ok, %{raised: 1}} = PeersDetector.check(product.id, now)
      [%{id: id}] = Anomalies.open_for_product(product.id, "peers")
      %{memory_id: id}
    end

    defp without_memory(), do: Enum.reject(Outliers.default_settings(), &(&1.key == "mem_used_percent"))

    defp with_memory(attrs) do
      Enum.map(Outliers.default_settings(), fn
        %{key: "mem_used_percent"} = setting -> struct!(setting, attrs)
        setting -> setting
      end)
    end

    test "taking a metric off ends its open outliers and compares the rest", context do
      %{owner: owner, product: product, busy: busy, firmware: firmware, now: now, memory_id: memory_id} = context

      cpu = %{open_attrs(busy, firmware, now) | key: "cpu_usage_percent"}
      {:ok, %{id: cpu_id}} = Anomalies.suspect(product.id, cpu)

      assert {:ok, %Product{outlier_metrics: metrics, outlier_metric_settings: settings}} =
               Anomalies.save_outliers(product, %{enabled: true, metrics: without_memory()}, owner)

      assert metrics == ~w(cpu_usage_percent load_5min disk_used_percentage)
      assert settings == without_memory()
      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, memory_id)
      assert %Anomaly{ended_at: nil} = Repo.get!(Anomaly, cpu_id)
      assert_enqueued(worker: RefreshHealthStatus, args: %{product_id: product.id})

      assert [%AuditLog{description: description}] =
               Repo.all(from(a in AuditLog, where: a.resource_id == ^product.id and a.resource_type == ^Product))

      assert description =~
               "#{owner.name} changed the metrics outliers compare from cpu_usage_percent either way by at least 10, " <>
                 "mem_used_percent either way by at least 10, load_5min either way by at least 0.5, " <>
                 "disk_used_percentage higher by at least 10 to cpu_usage_percent either way by at least 10, " <>
                 "load_5min either way by at least 0.5, disk_used_percentage higher by at least 10 " <>
                 "in product #{product.name}"

      # The busy device isn't raised again on a metric no longer compared.
      Repo.delete_all(from(a in Anomaly, where: a.id == ^cpu_id))
      assert {:ok, %{raised: 0}} = PeersDetector.check(product.id, now)
    end

    test "flagging a metric only the other way ends its open outliers this way", context do
      %{owner: owner, product: product, memory_id: memory_id} = context

      assert {:ok, %Product{outlier_metrics: metrics}} =
               Anomalies.save_outliers(product, %{enabled: true, metrics: with_memory(direction: :higher)}, owner)

      assert "mem_used_percent" in metrics
      assert %Anomaly{ended_at: nil} = Repo.get!(Anomaly, memory_id)

      {:ok, product} =
        Anomalies.save_outliers(Repo.reload!(product), %{enabled: true, metrics: with_memory(direction: :lower)}, owner)

      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, memory_id)

      assert description =
               Repo.one(
                 from(a in AuditLog,
                   where: a.resource_id == ^product.id and a.resource_type == ^Product,
                   order_by: [desc: a.inserted_at],
                   limit: 1,
                   select: a.description
                 )
               )

      assert description =~ "mem_used_percent lower by at least 10"

      # It's above its peers, not below, so it isn't raised again.
      assert {:ok, %{raised: 0}} = PeersDetector.check(product.id, context.now)
    end

    test "a raised minimum is left to the hourly check, which ends what falls under it as switched off", context do
      %{owner: owner, product: product, now: now, memory_id: memory_id} = context

      # 27 points above its peers: under 30.
      {:ok, product} =
        Anomalies.save_outliers(product, %{enabled: true, metrics: with_memory(min_difference: 30.0)}, owner)

      assert %Anomaly{ended_at: nil} = Repo.get!(Anomaly, memory_id)

      assert {:ok, %{ended: 1, raised: 0}} = PeersDetector.check(product.id, now)
      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, memory_id)

      # Under the minimum it was raised at, it's back with its peers.
      {:ok, _product} =
        Anomalies.save_outliers(product, %{enabled: true, metrics: with_memory(min_difference: 20.0)}, owner)

      assert {:ok, %{raised: 1}} = PeersDetector.check(product.id, now)
      [%{id: id, metadata: metadata}] = Anomalies.open_for_product(product.id, "peers")
      assert %{"setting" => %{"min_difference" => 20.0}} = metadata

      # Back at 30 points, which it was never found by: switched off again.
      {:ok, _product} =
        Anomalies.save_outliers(
          Repo.reload!(product),
          %{enabled: true, metrics: with_memory(min_difference: 30.0)},
          owner
        )

      assert {:ok, %{ended: 1}} = PeersDetector.check(product.id, now)
      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, id)
    end

    test "one held back by the minimum it was found at went back to its peers", context do
      %{owner: owner, product: product, now: now, memory_id: memory_id} = context

      {:ok, _product} =
        Anomalies.save_outliers(product, %{enabled: true, metrics: with_memory(min_difference: 30.0)}, owner)

      # Found at 30 points, as if the device had been further out then.
      metadata = Repo.get!(Anomaly, memory_id).metadata
      setting = %{"direction" => "either", "min_difference" => 30.0}

      Repo.update_all(from(a in Anomaly, where: a.id == ^memory_id),
        set: [metadata: %{metadata | "setting" => setting}]
      )

      assert {:ok, %{ended: 1}} = PeersDetector.check(product.id, now)
      assert %Anomaly{end_reason: :recovered} = Repo.get!(Anomaly, memory_id)
    end

    test "turning outliers off ends every open outlier", context do
      %{owner: owner, product: product, memory_id: memory_id} = context

      assert {:ok, %Product{outliers_enabled: false}} =
               Anomalies.save_outliers(product, %{enabled: false, metrics: Outliers.default_settings()}, owner)

      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, memory_id)
      assert Anomalies.open_for_product(product.id, "peers") == []
      assert_enqueued(worker: RefreshHealthStatus, args: %{product_id: product.id})

      assert [%AuditLog{description: description}] =
               Repo.all(from(a in AuditLog, where: a.resource_id == ^product.id and a.resource_type == ^Product))

      assert description =~ "#{owner.name} turned outliers off in product #{product.name}"
    end

    test "logs only what changed when a save also moves a row", context do
      %{owner: owner, product: product} = context
      wifi = %OutlierMetric{key: "wifi_rssi"}
      temperature = Outliers.default_setting("cpu_temp")

      {:ok, product} = Anomalies.save_outliers(product, %{enabled: true, metrics: [wifi, temperature]}, owner)
      Repo.delete_all(from(a in AuditLog, where: a.resource_id == ^product.id and a.resource_type == ^Product))

      assert {:ok, %Product{outlier_metrics: ["cpu_temp", "wifi_rssi"]}} =
               Anomalies.save_outliers(product, %{enabled: false, metrics: [temperature, wifi]}, owner)

      assert [%AuditLog{description: description}] =
               Repo.all(from(a in AuditLog, where: a.resource_id == ^product.id and a.resource_type == ^Product))

      assert description =~ "#{owner.name} turned outliers off in product #{product.name}"
      refute description =~ "changed the metrics"
    end

    test "stores the defaults as none, in any order, and writes nothing when nothing changed", context do
      %{owner: owner, product: product, memory_id: memory_id} = context
      metrics = Enum.reverse(Outliers.default_settings())

      assert {:ok, %Product{outlier_metrics: [], outlier_metric_settings: []}} =
               Anomalies.save_outliers(product, %{enabled: true, metrics: metrics}, owner)

      assert %Anomaly{ended_at: nil} = Repo.get!(Anomaly, memory_id)
      refute_enqueued(worker: RefreshHealthStatus)
      assert Repo.all(from(a in AuditLog, where: a.resource_id == ^product.id and a.resource_type == ^Product)) == []
    end

    test "refuses a save begun from settings someone else has since changed", context do
      %{owner: owner, product: product, memory_id: memory_id} = context
      defaults = Outliers.default_settings()
      wifi = %OutlierMetric{key: "wifi_rssi"}

      {:ok, saved} =
        Anomalies.save_outliers(product, %{enabled: true, metrics: defaults ++ [wifi]}, owner,
          from: product.outlier_metrics_version
        )

      # Begun from the version before wifi_rssi was added.
      assert {:error, :stale} =
               Anomalies.save_outliers(product, %{enabled: true, metrics: without_memory()}, owner,
                 from: product.outlier_metrics_version
               )

      assert "wifi_rssi" in Outliers.metrics(Repo.reload!(product))
      assert %Anomaly{ended_at: nil} = Repo.get!(Anomaly, memory_id)

      # Begun from what's saved now.
      assert {:ok, _saved} =
               Anomalies.save_outliers(saved, %{enabled: true, metrics: defaults}, owner,
                 from: saved.outlier_metrics_version
               )
    end

    test "refuses a size, or a minimum difference that isn't more than 0", context do
      %{owner: owner, product: product, memory_id: memory_id} = context

      for metrics <- [
            [%OutlierMetric{key: "cpu_usage_percent"}, %OutlierMetric{key: "mem_size_mb"}],
            [%OutlierMetric{key: "wifi_rssi", min_difference: -1.0}]
          ] do
        assert {:error, %Ecto.Changeset{errors: [outlier_metrics: _error]}} =
                 Anomalies.save_outliers(product, %{enabled: true, metrics: metrics}, owner)
      end

      assert Repo.reload!(product).outlier_metrics == []
      assert %Anomaly{ended_at: nil} = Repo.get!(Anomaly, memory_id)
    end

    test "the hourly check ends an outlier on a metric no longer compared as switched off", context do
      %{owner: owner, org: org, product: product, busy: busy, firmware: firmware, now: now} = context

      # Left open on a metric the product doesn't compare.
      wifi = %{open_attrs(busy, firmware, now) | key: "wifi_rssi"}
      {:ok, %{id: id}} = Anomalies.suspect(product.id, wifi)
      {:ok, dismissed} = Anomalies.suspect(product.id, %{wifi | device_id: hd(devices(context, 1)).id})
      {:ok, _dismissed} = Anomalies.dismiss(scope(owner, org), dismissed.id, :expected, nil)

      assert {:ok, %{ended: 1, raised: 0}} = PeersDetector.check(product.id, now)
      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, id)
      assert %Anomaly{cleared_at: %DateTime{}} = Repo.get!(Anomaly, dismissed.id)
      assert_enqueued(worker: RefreshHealthStatus, args: %{product_id: product.id})
    end

    test "open_outliers/2 lists what saving would end, to a member who sees every device", context do
      %{owner: owner, org: org, product: product, busy: busy} = context
      busy_id = busy.id

      assert [
               %{
                 device_id: ^busy_id,
                 key: "mem_used_percent",
                 stage: :suspected,
                 direction: :up,
                 latest: 73.0,
                 typical: typical
               }
             ] = Anomalies.open_outliers(scope(owner, org), product)

      assert_in_delta typical, 46.0, 0.5

      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["fleet"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})

      assert Anomalies.open_outliers(scope(member, org, role), product) == []
    end
  end

  describe "a person's reads" do
    setup %{product: product, now: now} do
      {:ok, _counts} = PeersDetector.check(product.id, now)
      :ok
    end

    test "leave the peers detector's out of the Health tab", %{owner: owner, org: org, busy: busy, now: now} do
      scope = scope(owner, org)

      assert Anomalies.open_for_device(scope, busy) == []
      assert Anomalies.for_device(scope, busy, DateTime.add(now, -1, :day), now) == []
    end

    test "give the devices list each device's open episodes", %{owner: owner, org: org, product: product, busy: busy} do
      assert %{} = by_device = Anomalies.open_for_devices(scope(owner, org), product, [busy.id])
      assert [%Anomaly{detector: "peers", key: "mem_used_percent"}] = by_device[busy.id]
    end

    test "leave the peers detector's out for a member who sees only some devices", context do
      %{org: org, product: product, busy: busy} = context
      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["fleet"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})

      # The member sees the device, and its own anomalies, but not its peers.
      own = %{open_attrs(busy, context.firmware, context.now) | detector: "basic", key: "cpu_usage_percent"}
      {:ok, %{id: own_id}} = Anomalies.suspect(product.id, own)

      assert [%Anomaly{id: ^own_id}] = Anomalies.open_for_devices(scope(member, org, role), product, [busy.id])[busy.id]
      assert [_basic, _peers] = Anomalies.open_for_devices(scope(context.owner, org), product, [busy.id])[busy.id]
    end

    test "dismiss a peers episode, with an Activity entry", %{owner: owner, org: org, product: product, busy: busy} do
      [%{id: id}] = Anomalies.open_for_product(product.id, "peers")

      assert {:ok, %Anomaly{end_reason: :dismissed, feedback: :expected, cleared_at: nil}} =
               Anomalies.dismiss(scope(owner, org), id, :expected, "a load test")

      assert [%AuditLog{description: description}] =
               Repo.all(from(a in AuditLog, where: a.resource_id == ^busy.id and a.kind == :outlier_dismissed))

      assert description =~ "dismissed the outlier on"
      assert description =~ "as an expected change: \"a load test\""

      # A detector learning ranges has nothing to relearn from it.
      assert Anomalies.dismissed_since(product.id, DateTime.add(DateTime.utc_now(), -1, :hour)) == []
    end

    test "can't dismiss a peers episode for a member who sees only some devices", context do
      %{org: org, product: product} = context
      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["fleet"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})
      [%{id: id}] = Anomalies.open_for_product(product.id, "peers")

      assert {:error, :not_found} = Anomalies.dismiss(scope(member, org, role), id, :expected, nil)
    end

    test "show nothing while the product is in preview", %{owner: owner, org: org, product: product, busy: busy} do
      product = set_mode(product, :preview)

      assert Anomalies.open_for_devices(scope(owner, org), product, [busy.id]) == %{}
    end
  end

  describe "as_outlier/1" do
    test "puts a device's episodes back as Outliers.find/3 gives a device", %{product: product} = context do
      {:ok, _counts} = PeersDetector.check(product.id, context.now)
      anomalies = Repo.all(Anomaly)

      assert %{
               firmware_uuid: uuid,
               firmware: %{version: version},
               group: %{devices: 13},
               confirmed?: false,
               metrics: [%{key: "mem_used_percent", direction: :high, value: 73.0, hours: @hours}]
             } = PeersDetector.as_outlier(anomalies)

      assert uuid == context.firmware.uuid
      assert version == context.firmware.version
    end

    test "is nil for no episodes" do
      assert PeersDetector.as_outlier([]) == nil
    end
  end

  defp hot_device(context) do
    [busy] = devices(context, 1, %{tags: ["fleet"]})
    Fixtures.hourly_metrics_fixture(busy, context.firmware.uuid, context.now, @hours, %{"mem_used_percent" => 73.0})
    busy
  end

  defp open_attrs(device, firmware, now) do
    %{
      device_id: device.id,
      key: "mem_used_percent",
      direction: :up,
      detector: "peers",
      detector_version: "1",
      started_at: DateTime.add(now, -3, :hour),
      detected_at: DateTime.add(now, -3, :hour),
      usual_low: 40.0,
      typical: 46.0,
      usual_high: 52.0,
      latest: 70.0,
      latest_at: DateTime.add(now, -1, :hour),
      peak: 70.0,
      last_outside_at: DateTime.add(now, -1, :hour),
      firmware_uuid: firmware.uuid,
      metadata: %{
        "family" => "memory",
        "group_devices" => 13,
        "setting" => %{"direction" => "either", "min_difference" => 10.0}
      }
    }
  end

  defp devices(%{org: org, product: product, firmware: firmware}, count, attrs \\ %{}) do
    for _ <- 1..count, do: Fixtures.device_fixture(org, product, firmware, attrs)
  end

  defp set_mode(product, mode), do: product |> Product.anomalies_changeset(mode) |> Repo.update!()

  defp scope(user, org, role \\ :admin),
    do: user |> Repo.reload!() |> Scope.for_user() |> Scope.put_org(org) |> Scope.put_role(role)
end

defmodule NervesHub.Anomalies.PeersDetectorJudgeOpenTest do
  # judge_open/4 on plain maps, without the ClickHouse readings the module
  # above sets up for every test.
  use ExUnit.Case, async: true

  alias NervesHub.Anomalies.PeersDetector
  alias NervesHub.Insights.OutlierMetric

  @now ~U[2026-12-01 12:00:00Z]

  describe "judge_open/4" do
    test "ends it offline once the device has sent nothing in two hours, at its last reading" do
      last = %{at: DateTime.add(@now, -2, :hour), firmware_uuid: "fw"}

      assert {:check, _attrs} =
               PeersDetector.judge_open(open(), entry(), %{last | at: DateTime.add(@now, -1, :hour)}, @now)

      assert {:finish, :offline, %{ended_at: ended_at}} = PeersDetector.judge_open(open(), entry(), last, @now)
      assert ended_at == last.at
      assert {:finish, :offline, %{ended_at: ^ended_at}} = PeersDetector.judge_open(open(), nil, last, @now)
    end

    test "ends it offline when the episode began, if that was after the last reading" do
      started_at = DateTime.add(@now, -3, :hour)
      last = %{at: DateTime.add(@now, -5, :hour), firmware_uuid: "fw"}

      assert {:finish, :offline, %{ended_at: ^started_at}} =
               PeersDetector.judge_open(open(%{started_at: started_at}), entry(), last, @now)
    end

    test "ends it offline at its latest reading when the device sent nothing in the last day" do
      latest_at = DateTime.add(@now, -20, :hour)

      assert {:finish, :offline, %{ended_at: ^latest_at}} =
               PeersDetector.judge_open(open(%{latest_at: latest_at}), nil, nil, @now)
    end

    test "resets it when the device moved to other firmware, found or not" do
      last = %{at: @now, firmware_uuid: "other"}

      assert {:finish, :reset, %{ended_at: @now}} =
               PeersDetector.judge_open(open(), entry(%{firmware_uuid: "other"}), last, @now)

      assert {:finish, :reset, %{ended_at: @now}} = PeersDetector.judge_open(open(), nil, last, @now)
    end

    test "recovers it when nothing is found on the same firmware" do
      assert {:finish, :recovered, %{ended_at: @now}} =
               PeersDetector.judge_open(open(), nil, %{at: @now, firmware_uuid: "fw"}, @now)
    end

    test "confirms a suspected one half an hour short of a day, and only a suspected one" do
      last = %{at: @now, firmware_uuid: "fw"}
      day = 24 * 60 - 30

      assert {:check, _attrs} =
               PeersDetector.judge_open(
                 open(%{started_at: DateTime.add(@now, -(day - 1), :minute)}),
                 entry(),
                 last,
                 @now
               )

      started_at = DateTime.add(@now, -day, :minute)

      assert {:confirm, %{confirmed_at: @now, latest: 70.0, latest_at: @now}} =
               PeersDetector.judge_open(open(%{started_at: started_at}), entry(), last, @now)

      assert {:check, attrs} =
               PeersDetector.judge_open(open(%{started_at: started_at, stage: :confirmed}), entry(), last, @now)

      refute Map.has_key?(attrs, :confirmed_at)
    end

    test "keeps the peak furthest out in its direction" do
      last = %{at: @now, firmware_uuid: "fw"}

      assert {:check, %{peak: 75.0, last_outside_at: @now}} =
               PeersDetector.judge_open(open(%{peak: 75.0}), entry(), last, @now)

      assert {:check, %{peak: 70.0}} = PeersDetector.judge_open(open(%{peak: 65.0}), entry(), last, @now)

      assert {:check, %{peak: 20.0}} =
               PeersDetector.judge_open(open(%{direction: :down, peak: 20.0}), entry(%{value: 25.0}), last, @now)

      assert {:check, %{peak: 25.0}} =
               PeersDetector.judge_open(open(%{direction: :down, peak: 30.0}), entry(%{value: 25.0}), last, @now)
    end

    test "keeps the setting it was last found by" do
      last = %{at: @now, firmware_uuid: "fw"}

      assert {:check, %{metadata: %{"setting" => %{"direction" => "higher", "min_difference" => 15.0}}}} =
               PeersDetector.judge_open(open(), entry(), last, @now)
    end

    test "ends one held back by a minimum raised since it was found as switched off" do
      last = %{at: @now, firmware_uuid: "fw"}
      found_at = open(%{metadata: %{"setting" => %{"direction" => "higher", "min_difference" => 15.0}}})
      raised = %OutlierMetric{key: "cpu_temp", direction: :higher, min_difference: 20.0}

      assert {:finish, :switched_off, %{ended_at: @now}} =
               PeersDetector.judge_open(found_at, {:held_back, raised}, last, @now)

      # Found before settings were kept, it passed no minimum.
      assert {:finish, :switched_off, %{ended_at: @now}} =
               PeersDetector.judge_open(open(), {:held_back, raised}, last, @now)

      # Held back by the minimum it was found at, or a lower one, it went
      # back to its peers.
      for least <- [15.0, 10.0] do
        assert {:finish, :recovered, %{ended_at: @now}} =
                 PeersDetector.judge_open(found_at, {:held_back, %{raised | min_difference: least}}, last, @now)
      end

      # Offline or moved, whatever the setting.
      assert {:finish, :reset, _attrs} =
               PeersDetector.judge_open(found_at, {:held_back, raised}, %{last | firmware_uuid: "other"}, @now)

      assert {:finish, :offline, _attrs} =
               PeersDetector.judge_open(
                 found_at,
                 {:held_back, raised},
                 %{last | at: DateTime.add(@now, -3, :hour)},
                 @now
               )
    end
  end

  defp open(attrs \\ %{}) do
    Map.merge(
      %{
        stage: :suspected,
        direction: :up,
        firmware_uuid: "fw",
        started_at: DateTime.add(@now, -3, :hour),
        latest_at: DateTime.add(@now, -1, :hour),
        peak: 70.0
      },
      attrs
    )
  end

  defp entry(attrs \\ %{}) do
    {firmware_uuid, attrs} = Map.pop(attrs, :firmware_uuid, "fw")

    %{
      firmware_uuid: firmware_uuid,
      firmware: nil,
      ram_mb: 512,
      group_devices: 13,
      metric: Map.merge(%{key: "cpu_temp", value: 70.0, score: 5.0, share: 1.0, hours: 8}, attrs),
      setting: %OutlierMetric{key: "cpu_temp", direction: :higher, min_difference: 15.0}
    }
  end
end
