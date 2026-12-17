defmodule NervesHub.HealthDetections.StatusTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Extensions.PubSub, as: ExtensionsPubSub
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.HealthStatusSettings
  alias NervesHub.HealthDetections.Status
  alias NervesHub.HealthDetections.ThresholdDetector
  alias NervesHub.Products.Product
  alias NervesHub.Support.Queries
  alias NervesHub.Webhooks.Payloads
  alias NervesHub.Workers.RefreshHealthStatus
  alias Phoenix.Socket.Broadcast

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    owner = Fixtures.user_fixture()
    org = Fixtures.org_fixture(owner)
    product = Fixtures.product_fixture(owner, org)
    org_key = Fixtures.org_key_fixture(org, owner, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)

    %{owner: owner, org: org, product: product, firmware: firmware, device: device, now: DateTime.utc_now(:second)}
  end

  defp scope(user, org), do: user |> Repo.reload!() |> Scope.for_user() |> Scope.put_org(org)

  defp threshold(device, key, level, attrs \\ %{}) do
    Fixtures.flapping_detection_fixture(
      device,
      Map.merge(
        %{
          kind: :threshold,
          key: key,
          detector: "threshold",
          level: level,
          confirmed_at: DateTime.add(DateTime.utc_now(:second), -3_600),
          metadata: %{"warning" => 80.0, "alert" => 90.0}
        },
        attrs
      )
    )
  end

  defp health(device), do: Repo.get_by(DeviceHealth, device_id: device.id)

  describe "work_out/3" do
    setup %{device: device, now: now} do
      %{
        warning: threshold(device, "cpu_usage_percent", :warning, %{started_at: DateTime.add(now, -7_200)}),
        alert: threshold(device, "mem_used_percent", :unhealthy, %{started_at: DateTime.add(now, -3_600)}),
        flapping: Fixtures.flapping_detection_fixture(device, %{confirmed_at: DateTime.add(now, -600)}),
        suspected: Fixtures.flapping_detection_fixture(device, %{key: "other", stage: :suspected, confirmed_at: nil})
      }
    end

    test "is the worst that counts, with the one counted longest first", context do
      open = [context.flapping, context.alert, context.suspected, context.warning]

      assert {:unhealthy, [warning, alert, flapping]} = Status.work_out(open, %HealthStatusSettings{}, true)

      assert warning == %{
               "id" => context.warning.id,
               "kind" => "threshold",
               "key" => "cpu_usage_percent",
               "level" => "warning",
               "since" => DateTime.to_iso8601(context.warning.started_at),
               "direction" => "up",
               "threshold" => 80.0
             }

      assert %{"level" => "unhealthy", "threshold" => 90.0} = alert
      assert %{"kind" => "flapping", "level" => "warning", "since" => since} = flapping
      assert since == DateTime.to_iso8601(context.flapping.confirmed_at)
    end

    test "counts each kind as its product says", context do
      settings = %HealthStatusSettings{threshold_warning: :unhealthy, flapping: :none}

      assert {:unhealthy, [%{"key" => "cpu_usage_percent", "level" => "unhealthy"}]} =
               Status.work_out([context.warning, context.flapping], settings, true)
    end

    test "is Healthy with nothing counting once metrics were judged, Unknown before", context do
      assert Status.work_out([context.suspected], %HealthStatusSettings{}, true) == {:healthy, []}
      assert Status.work_out([], %HealthStatusSettings{}, false) == {:unknown, []}
      assert {:warning, [_flapping]} = Status.work_out([context.flapping], %HealthStatusSettings{}, false)
    end
  end

  describe "counting/1" do
    test "leaves anomalies and outliers out unless the product's anomalies are on", %{product: product} do
      product = %{product | health_status: %HealthStatusSettings{anomaly: :warning, outlier: :unhealthy}}

      assert %{anomaly: :none, outlier: :none} = Status.counting(%{product | anomalies: :preview})
      assert %{anomaly: :warning} = Status.counting(%{product | anomalies: :on})
      assert %{outlier: :none} = Status.counting(%{product | anomalies: :on, outliers_enabled: false})
    end
  end

  describe "lock/1 and lock_all/1" do
    # The advisory locks this connection holds: what stands in for a health
    # row a device doesn't have yet.
    defp advisory_locks() do
      Repo.query!("SELECT objid FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid()").rows
    end

    test "lock the ids with no row first, and the rows after", context do
      %{org: org, product: product, firmware: firmware, device: device} = context
      reported = Fixtures.device_fixture(org, product, firmware)
      Repo.insert!(%DeviceHealth{device_id: reported.id, status: :healthy})

      Repo.transact(fn ->
        assert :ok = Status.lock_all([reported.id, device.id])
        assert [[_key]] = advisory_locks()
        {:ok, nil}
      end)
    end

    test "lock every device with no row in one query", %{org: org, product: product, firmware: firmware} do
      ids = for _ <- 1..5, do: Fixtures.device_fixture(org, product, firmware).id

      Repo.transact(fn ->
        assert {:ok, queries} = Queries.capture(fn -> Status.lock_all(ids) end)
        assert [_lock] = Enum.filter(queries, &(&1 =~ "pg_advisory_xact_lock"))
        assert length(advisory_locks()) == 5
        {:ok, nil}
      end)
    end

    test "lock a device with no health row by its id", %{device: device} do
      Repo.transact(fn ->
        assert Status.lock(device.id) == nil
        assert [[_key]] = advisory_locks()
        {:ok, nil}
      end)

      Repo.transact(fn ->
        assert :ok = Status.lock_all([device.id, device.id])
        assert [[_key]] = advisory_locks()
        {:ok, nil}
      end)
    end

    test "lock a device's row once it has one, and nothing more", %{device: device} do
      # Written directly: an advisory lock lasts until the test's own
      # transaction ends.
      Repo.insert!(%DeviceHealth{device_id: device.id, status: :warning})

      Repo.transact(fn ->
        assert %{status: :warning} = Status.lock(device.id)
        assert :ok = Status.lock_all([device.id])
        assert advisory_locks() == []
        {:ok, nil}
      end)
    end
  end

  describe "update/1" do
    test "saves every device whose status changed in one INSERT", context do
      %{org: org, product: product, firmware: firmware, device: device} = context
      devices = [device | for(_ <- 1..4, do: Fixtures.device_fixture(org, product, firmware))]
      for device <- devices, do: threshold(device, "cpu_usage_percent", :warning)

      # One device already has the status it would be given, so it's left as it is.
      [unchanged | changing] = devices
      [_change] = Status.update([unchanged.id])
      %DeviceHealth{updated_at: kept} = health(unchanged)

      {changes, queries} =
        Queries.capture(fn ->
          Repo.transact(fn -> {:ok, Status.update(Enum.map(devices, & &1.id))} end) |> elem(1)
        end)

      assert [_insert] = Enum.filter(queries, &(&1 =~ ~s(INSERT INTO "device_health")))
      assert length(changes) == 4

      for {%Device{id: id}, %DeviceHealth{device_id: device_id, status: :warning}, nil} <- changes do
        assert id == device_id
      end

      assert Enum.sort(for {device, _health, _previous} <- changes, do: device.id) ==
               Enum.sort(Enum.map(changing, & &1.id))

      assert %DeviceHealth{status: :warning, updated_at: ^kept} = health(unchanged)
    end

    test "keep a status a node on an earlier release judged, which leaves metrics_judged unset", %{device: device} do
      Repo.insert!(%DeviceHealth{device_id: device.id, status: :healthy, status_reasons: %{}})
      assert [{_device, %DeviceHealth{status: :healthy, metrics_judged: true}, :healthy}] = Status.update([device.id])

      Repo.update_all(DeviceHealth, set: [status: :warning, metrics_judged: false])
      assert [{_device, %DeviceHealth{status: :healthy}, :warning}] = Status.update([device.id])
    end

    test "start a device that moved again as Unknown, keeping nothing from the product it left", context do
      %{owner: owner, device: device} = context
      _ = threshold(device, "cpu_usage_percent", :warning)
      reasons = %{"warning" => %{"cpu_usage_percent" => %{"operator" => "gt", "threshold" => 80, "value" => 85}}}
      [_change] = Status.update([device.id], %{status_reasons: reasons, metrics_judged: true})
      assert %DeviceHealth{status: :warning, status_reasons: ^reasons} = health(device)

      other_org = Fixtures.org_fixture(owner, %{name: "other-org"})
      {:ok, _moved} = NervesHub.Devices.move(device, Fixtures.product_fixture(owner, other_org), owner)

      assert %DeviceHealth{status: :unknown, status_reasons: nil, metrics_judged: false, causes: []} = health(device)
    end

    test "keep what a device was judged when it moves into the product it's in", context do
      %{owner: owner, product: product, device: device} = context
      [_change] = Status.update([device.id], %{status_reasons: %{}, metrics_judged: true})
      assert %DeviceHealth{status: :healthy} = health(device)

      {:ok, _moved} = NervesHub.Devices.move(device, product, owner)

      assert %DeviceHealth{status: :healthy, metrics_judged: true} = health(device)
    end

    test "saves the status, its causes and when it began", %{device: device} do
      detection = threshold(device, "cpu_usage_percent", :warning)

      assert [{_device, %DeviceHealth{status: :warning}, nil}] =
               Repo.transact(fn -> {:ok, Status.update([device.id])} end) |> elem(1)

      assert %DeviceHealth{status: :warning, causes: [%{"id" => id}], status_since: since} = health(device)
      assert id == detection.id

      # A status that doesn't move keeps when it began.
      Repo.update_all(where(Detection, id: ^detection.id), set: [metadata: %{"warning" => 70.0, "alert" => 90.0}])
      Status.refresh([device.id])

      assert %DeviceHealth{status: :warning, causes: [%{"threshold" => 70.0}], status_since: ^since} = health(device)
    end

    test "writes no row for a device with nothing to say", %{device: device} do
      Status.refresh([device.id])

      refute health(device)
    end

    test "is Unknown, or Healthy once judged, after the last one ends", %{device: device, now: now} do
      detection = threshold(device, "cpu_usage_percent", :warning)
      Status.refresh([device.id])

      Repo.update_all(where(Detection, id: ^detection.id), set: [ended_at: now, end_reason: "recovered"])
      Status.refresh([device.id])
      assert %DeviceHealth{status: :unknown, causes: []} = health(device)

      Repo.update_all(where(DeviceHealth, device_id: ^device.id), set: [metrics_judged: true])
      Status.refresh([device.id])
      assert %DeviceHealth{status: :healthy} = health(device)
    end
  end

  test "the webhook payload names what counts", %{device: device} do
    since = "2026-12-10T11:00:00Z"

    causes = [
      %{"id" => 1, "kind" => "flapping", "key" => "connection", "level" => "warning", "since" => since},
      %{
        "id" => 2,
        "kind" => "threshold",
        "key" => "mem_used_percent",
        "level" => "warning",
        "since" => since,
        "direction" => "up",
        "threshold" => 85.0
      }
    ]

    assert %{
             device: %{identifier: identifier},
             status: "warning",
             previous_status: "healthy",
             detections: detections
           } = Payloads.health_status_changed(device, :healthy, %DeviceHealth{status: :warning, causes: causes})

    assert identifier == device.identifier

    assert detections == [
             %{kind: "flapping", key: "connection", level: "warning", since: since},
             %{
               kind: "threshold",
               key: "mem_used_percent",
               level: "warning",
               since: since,
               direction: "up",
               threshold: 85.0
             }
           ]
  end

  describe "save_health_status/3" do
    test "saves what each kind counts as, says who, and refreshes the product", %{owner: owner, product: product} do
      assert HealthDetections.health_status(product) == %HealthStatusSettings{}

      assert {:ok, saved} =
               HealthDetections.save_health_status(product, %{"flapping" => "none", "anomaly" => "warning"}, owner)

      assert %HealthStatusSettings{flapping: :none, anomaly: :warning, threshold_alert: :unhealthy} =
               saved.health_status

      assert HealthDetections.health_status(Repo.reload!(product)) == saved.health_status

      assert_enqueued(worker: RefreshHealthStatus, args: %{product_id: product.id})

      assert AuditLog
             |> where(resource_id: ^product.id, resource_type: ^Product)
             |> select([a], a.description)
             |> Repo.all() == [
               "User #{owner.name} changed what counts toward health status in product #{product.name}: " <>
                 "a flapping connection from Warning to nothing, an anomaly from nothing to Warning"
             ]
    end

    test "refuses a choice a kind can't be", %{owner: owner, product: product} do
      assert {:error, %Ecto.Changeset{}} =
               HealthDetections.save_health_status(product, %{"threshold_alert" => "none"}, owner)

      refute_enqueued(worker: RefreshHealthStatus)
    end

    test "queues nothing when nothing changed", %{owner: owner, product: product} do
      assert {:ok, _saved} = HealthDetections.save_health_status(product, %{"flapping" => "warning"}, owner)
      refute_enqueued(worker: RefreshHealthStatus)
    end

    test "the refresh works out again the devices it could change", %{owner: owner, product: product, device: device} do
      Fixtures.flapping_detection_fixture(device)
      Status.refresh([device.id])
      assert %DeviceHealth{status: :warning} = health(device)

      {:ok, _saved} = HealthDetections.save_health_status(product, %{"flapping" => "unhealthy"}, owner)
      assert :ok = perform_job(RefreshHealthStatus, %{product_id: product.id})

      assert %DeviceHealth{status: :unhealthy, causes: [%{"kind" => "flapping", "level" => "unhealthy"}]} =
               health(device)
    end
  end

  describe "dismissing a threshold" do
    test "stops it counting, and keeps its metric quiet until it's back within",
         %{owner: owner, org: org, device: device, now: now} do
      info = %{device_id: device.id, product_id: device.product_id, org_id: device.org_id}
      over = %{"cpu_usage_percent" => %{level: :warning, direction: :up, warning: 80.0, alert: 90.0}}

      :ok = ThresholdDetector.write(info, ThresholdDetector.changes(info, Status.detections(info.device_id), over), now)
      Status.refresh([device.id])
      assert [%Detection{id: id}] = HealthDetections.open_on_device(scope(owner, org), device)

      :ok = ExtensionsPubSub.subscribe_reports(device.id)

      assert {:ok, %Detection{end_reason: :dismissed, cleared_at: nil}} =
               HealthDetections.dismiss(scope(owner, org), id, :not_a_problem, nil)

      assert %DeviceHealth{status: :unknown, causes: []} = health(device)
      assert_receive %Broadcast{event: "health_check_report"}

      assert AuditLog
             |> where(resource_id: ^device.id, kind: :threshold_dismissed)
             |> Repo.exists?()

      # Still over: nothing opens.
      assert ThresholdDetector.changes(info, Status.detections(info.device_id), over) == []

      # Back under clears it, and the next time over opens a new one.
      :ok =
        ThresholdDetector.write(
          info,
          ThresholdDetector.changes(info, Status.detections(info.device_id), %{"cpu_usage_percent" => :healthy}),
          now
        )

      assert %Detection{cleared_at: %DateTime{}} = Repo.get!(Detection, id)

      :ok = ThresholdDetector.write(info, ThresholdDetector.changes(info, Status.detections(info.device_id), over), now)
      assert [%Detection{id: new_id}] = HealthDetections.open_on_device(scope(owner, org), device)
      assert new_id != id
    end
  end

  describe "open_counts/2" do
    test "counts each kind the settings set, on the devices a member sees", context do
      %{owner: owner, org: org, product: product, firmware: firmware, device: device} = context
      tagged = Fixtures.device_fixture(org, product, firmware, %{tags: ["support"]})

      threshold(device, "cpu_usage_percent", :warning)
      threshold(device, "mem_used_percent", :unhealthy)
      threshold(tagged, "cpu_usage_percent", :warning)
      Fixtures.flapping_detection_fixture(device)
      Fixtures.flapping_detection_fixture(tagged, %{stage: :suspected, confirmed_at: nil})
      Fixtures.update_failure_detection_fixture(tagged)

      assert HealthDetections.open_counts(scope(owner, org), product) == %{
               threshold_warning: 2,
               threshold_alert: 1,
               flapping: 1,
               update_failure: 1,
               anomaly: 0,
               outlier: 0
             }

      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})

      assert %{threshold_warning: 1, threshold_alert: 0, flapping: 0, update_failure: 1} =
               HealthDetections.open_counts(scope(member, org), product)
    end
  end
end
