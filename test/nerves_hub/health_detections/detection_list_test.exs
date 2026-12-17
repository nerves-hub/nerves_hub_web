defmodule NervesHub.HealthDetections.DetectionListTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceFirmware
  alias NervesHub.Firmwares.FirmwareMetadata
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections.DetectionList
  alias NervesHub.HealthDetections.Status
  alias NervesHub.Products.Product

  @moduletag :tmp_dir

  @kinds DetectionList.kinds()

  # Four devices, in a product with anomalies on: one Unhealthy from a CPU
  # threshold with an anomaly on it too, one Warning from a flapping connection, one with a flapping
  # connection not confirmed yet, and one with an alarm that doesn't count
  # (no rule counts alarms until one is added).
  setup %{tmp_dir: tmp_dir} do
    owner = Fixtures.user_fixture()
    org = Fixtures.org_fixture(owner)
    product = owner |> Fixtures.product_fixture(org) |> Product.anomalies_changeset(:on) |> Repo.update!()
    org_key = Fixtures.org_key_fixture(org, owner, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

    [hot, flapping, quiet, alarmed] =
      for name <- ~w(hot flapping quiet alarmed) do
        Fixtures.device_fixture(org, product, firmware, %{identifier: "#{name}-#{System.unique_integer([:positive])}"})
      end

    over =
      detection(hot, %{
        kind: :threshold,
        key: "cpu_usage_percent",
        detector: "threshold",
        level: :unhealthy,
        metadata: %{"warning" => 80.0, "alert" => 90.0},
        started_at: ago(3 * 3_600)
      })

    anomaly = detection(hot, %{kind: :anomaly, key: "mem_used_percent", detector: "basic", started_at: ago(2 * 3_600)})
    confirmed = Fixtures.flapping_detection_fixture(flapping)
    suspected = Fixtures.flapping_detection_fixture(quiet, %{stage: :suspected, confirmed_at: nil})
    alarm = detection(alarmed, %{kind: :alarm, key: "SoilProbe.SensorTimeout", detector: "alarm", metadata: %{}})

    Status.update([hot.id, flapping.id, quiet.id, alarmed.id])

    %{
      owner: owner,
      org: org,
      product: product,
      firmware: firmware,
      hot: hot,
      flapping: flapping,
      quiet: quiet,
      alarmed: alarmed,
      over: over,
      anomaly: anomaly,
      confirmed: confirmed,
      suspected: suspected,
      alarm: alarm,
      scope: scope(owner, org, product)
    }
  end

  defp scope(user, org, product),
    do: user |> Repo.reload!() |> Scope.for_user() |> Scope.put_org(org) |> Map.put(:product, product)

  defp detection(device, attrs), do: Fixtures.flapping_detection_fixture(device, attrs)

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(:second), -seconds)

  defp filters(attrs \\ %{}),
    do: Map.merge(%{kinds: @kinds, picked: [], health: nil, detail: nil, firmware: nil, search: nil}, attrs)

  defp ids(rows), do: Enum.map(rows, & &1.detection.id)

  defp finish(detection, attrs) do
    detection
    |> Ecto.Changeset.change(Map.merge(%{ended_at: DateTime.utc_now(:second), end_reason: :recovered}, attrs))
    |> Repo.update!()
  end

  describe "by_section/4" do
    test "leaves out anomalies and kept outliers for a member who doesn't see anomalies", context do
      %{owner: owner, product: product, hot: hot} = context
      kept = detection(hot, %{kind: :outlier, key: "cpu_usage_percent", detector: "peers"})
      product = product |> Product.anomalies_changeset(:preview) |> Repo.update!()
      scope = %{context.scope | product: product}

      sections = DetectionList.by_section(scope, product, filters())
      listed = Enum.flat_map(Map.values(sections), &ids(&1.rows))
      refute context.anomaly.id in listed
      refute kept.id in listed

      admin = owner |> Ecto.Changeset.change(server_role: :admin) |> Repo.update!()
      sections = DetectionList.by_section(scope(admin, context.org, product), product, filters())
      listed = Enum.flat_map(Map.values(sections), &ids(&1.rows))
      assert context.anomaly.id in listed
      assert kept.id in listed
    end

    test "puts each open detection where its device's health says it counts", context do
      sections = DetectionList.by_section(context.scope, context.product, filters())

      assert ids(sections.unhealthy.rows) == [context.over.id]
      assert ids(sections.warning.rows) == [context.confirmed.id]
      assert ids(sections.suspected.rows) == [context.suspected.id]
      assert Enum.sort(ids(sections.none.rows)) == Enum.sort([context.anomaly.id, context.alarm.id])
      assert sections.none.count == 2
    end

    test "says how many others of the list are on each row's device", context do
      %{unhealthy: %{rows: [row]}, warning: %{rows: [flapping]}} =
        DetectionList.by_section(context.scope, context.product, filters())

      assert row.others == 1
      assert row.detection.device.id == context.hot.id
      assert flapping.others == 0
    end

    test "lists the first few of a section until it's shown in full", context do
      for _ <- 1..DetectionList.shown() do
        device = Fixtures.device_fixture(context.org, context.product, context.firmware)
        detection(device, %{kind: :alarm, key: "SoilProbe.PumpStalled", detector: "alarm", metadata: %{}})
      end

      shown = DetectionList.by_section(context.scope, context.product, filters())
      assert shown.none.count == DetectionList.shown() + 2
      assert length(shown.none.rows) == DetectionList.shown()

      expanded = DetectionList.by_section(context.scope, context.product, filters(), [:none])
      assert length(expanded.none.rows) == DetectionList.shown() + 2
    end

    test "narrows to a kind, a section, a detail, a firmware and a device", context do
      %{scope: scope, product: product} = context

      assert %{none: %{rows: [row]}} = DetectionList.by_section(scope, product, filters(%{picked: [:alarm]}))
      assert row.detection.id == context.alarm.id

      sections = DetectionList.by_section(scope, product, filters(%{picked: [:alarm, :flapping]}))
      assert ids(sections.none.rows) == [context.alarm.id]
      assert ids(sections.warning.rows) == [context.confirmed.id]
      assert ids(sections.suspected.rows) == [context.suspected.id]
      assert sections.unhealthy.count == 0

      assert %{warning: %{count: 1}, unhealthy: %{count: 0}, none: %{count: 0}} =
               DetectionList.by_section(scope, product, filters(%{health: :warning}))

      assert %{unhealthy: %{count: 1}, none: %{count: 0}} =
               DetectionList.by_section(scope, product, filters(%{detail: "cpu_usage_percent"}))

      assert %{warning: %{count: 1}, suspected: %{count: 1}} =
               DetectionList.by_section(scope, product, filters(%{picked: [:flapping], detail: "wifi"}))

      assert %{warning: %{count: 0}} =
               DetectionList.by_section(scope, product, filters(%{picked: [:flapping], detail: "cellular"}))

      assert %{unhealthy: %{count: 0}, warning: %{count: 0}} =
               DetectionList.by_section(scope, product, filters(%{firmware: "9.9.9"}))

      assert %{unhealthy: %{count: 1}, warning: %{count: 0}} =
               DetectionList.by_section(scope, product, filters(%{search: "hot"}))
    end

    test "leaves out the kinds the member may not see", context do
      sections = DetectionList.by_section(context.scope, context.product, filters(%{kinds: [:threshold, :flapping]}))

      assert sections.none.count == 0
    end

    test "lists only the devices a tag-limited member sees", context do
      %{org: org, product: product, hot: hot} = context
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      limited = Fixtures.user_fixture()
      {:ok, _} = Accounts.add_org_user(org, limited, %{org_role_id: role.id})
      hot |> Device.changeset(%{tags: ["support"]}) |> Repo.update!()

      sections = DetectionList.by_section(scope(limited, org, product), product, filters())

      assert sections.unhealthy.count == 1
      assert sections.warning.count == 0
      assert sections.suspected.count == 0
      assert ids(sections.none.rows) == [context.anomaly.id]
    end
  end

  describe "rail/3 and summary/3" do
    test "counts each kind by section, under every filter but the kind", context do
      rail = DetectionList.rail(context.scope, context.product, filters(%{picked: [:alarm], detail: "x"}))

      assert rail.threshold == %{unhealthy: 1, warning: 0, none: 0, suspected: 0, total: 1}
      assert rail.flapping == %{unhealthy: 0, warning: 1, none: 0, suspected: 1, total: 2}
      assert rail.alarm.none == 1
      assert rail.outlier.total == 0

      assert %{flapping: %{total: 0}, threshold: %{total: 1}} =
               DetectionList.rail(context.scope, context.product, filters(%{search: "hot"}))
    end

    test "counts the open ones and the devices they make Unhealthy and Warning", context do
      assert DetectionList.summary(context.scope, context.product, filters()) == %{
               total: 5,
               devices: 4,
               unhealthy: 1,
               warning: 1,
               none: 2,
               suspected: 1,
               unhealthy_devices: 1,
               warning_devices: 1
             }
    end
  end

  describe "by_device/4" do
    test "puts each device under its status, with the detections that matched and the rest", context do
      statuses = DetectionList.by_device(context.scope, context.product, filters(%{picked: [:anomaly]}))

      assert %{unhealthy: %{count: 1, devices: [entry]}, warning: %{count: 0}} = statuses
      assert entry.device.id == context.hot.id
      assert ids(entry.detections) == [context.anomaly.id]
      assert [%{section: :unhealthy} = also] = entry.also
      assert also.detection.id == context.over.id
    end

    test "lists a device once, however many of its detections match", context do
      %{unhealthy: %{devices: [entry]}} = DetectionList.by_device(context.scope, context.product, filters())

      assert Enum.sort(ids(entry.detections)) == Enum.sort([context.over.id, context.anomaly.id])
      assert entry.also == []
    end
  end

  describe "fetch_open/4" do
    test "finds an open detection of the kinds given", context do
      assert {:ok, detection} = DetectionList.fetch_open(context.scope, context.product, @kinds, context.alarm.id)
      assert detection.device.id == context.alarmed.id

      assert {:error, :not_found} =
               DetectionList.fetch_open(context.scope, context.product, [:threshold], context.alarm.id)
    end

    test "doesn't find one that has ended", context do
      finish(context.alarm, %{})

      assert {:error, :not_found} = DetectionList.fetch_open(context.scope, context.product, @kinds, context.alarm.id)
    end
  end

  describe "ended" do
    setup context do
      # At least ten minutes into the UTC day, so the two that ended a minute
      # or two before `now` ended today whenever the test runs.
      real_now = DateTime.utc_now(:second)
      now = Enum.max([real_now, DateTime.new!(DateTime.to_date(real_now), ~T[00:10:00])], DateTime)
      recovered = finish(context.confirmed, %{ended_at: DateTime.add(now, -60)})

      dismissed =
        finish(context.alarm, %{
          ended_at: DateTime.add(now, -120),
          end_reason: :dismissed,
          feedback: :expected,
          feedback_at: now
        })

      anomaly = finish(context.anomaly, %{ended_at: DateTime.add(now, -2 * 86_400)})
      old = finish(context.suspected, %{ended_at: DateTime.add(now, -40 * 86_400), end_reason: :offline})

      %{now: now, recovered: recovered, dismissed: dismissed, ended_anomaly: anomaly, old: old}
    end

    test "counts the last 30 days by kind and by how they ended", context do
      %{scope: scope, product: product, now: now} = context

      assert %{flapping: 1, alarm: 1, anomaly: 1, threshold: 0} =
               DetectionList.ended_rail(scope, product, filters(%{picked: [:alarm]}), now)

      assert DetectionList.ended_summary(scope, product, filters(), now) == %{
               total: 3,
               devices: 3,
               recovered: 2,
               dismissed: 1,
               other: 0
             }
    end

    test "lists them by the day they ended, newest first, an anomaly with whether it was useful", context do
      %{scope: scope, product: product, now: now} = context
      Repo.update_all(from(a in Anomaly, where: a.id == ^context.ended_anomaly.id), set: [rating: :useful])

      assert [today, earlier] = DetectionList.by_day(scope, product, filters(), "Etc/UTC", now)
      assert today.count == 2
      assert ids(today.rows) == [context.recovered.id, context.dismissed.id]
      assert [%{anomaly: %Anomaly{rating: :useful}}] = earlier.rows
    end

    test "names the firmware an update reset an anomaly to", context do
      %{scope: scope, product: product, now: now, hot: hot} = context
      reset = finish(context.ended_anomaly, %{end_reason: :reset, ended_at: context.ended_anomaly.ended_at})
      Repo.delete_all(where(DeviceFirmware, device_id: ^hot.id))

      Repo.insert!(%DeviceFirmware{
        device_id: hot.id,
        firmware_metadata: %FirmwareMetadata{
          uuid: Ecto.UUID.generate(),
          version: "9.9.9",
          product: "valid product",
          architecture: "x86_64",
          platform: "platform"
        },
        inserted_at: %{DateTime.add(reset.started_at, 60) | microsecond: {0, 6}}
      })

      assert [today, earlier] = DetectionList.by_day(scope, product, filters(), "Etc/UTC", now)
      assert [%{reset_to: "9.9.9", anomaly: %Anomaly{}}] = earlier.rows
      assert Enum.all?(today.rows, &is_nil(&1.reset_to))
    end

    test "lists the devices, the one that ended last first", context do
      %{scope: scope, product: product, now: now} = context

      assert %{count: 3, devices: [first, second, third]} =
               DetectionList.ended_by_device(scope, product, filters(), now)

      assert first.device.id == context.flapping.id
      assert second.device.id == context.alarmed.id
      assert third.device.id == context.hot.id
    end
  end

  describe "facets/5" do
    test "offers the metrics and alarm names, or a kind's own choices, and the firmware", context do
      %{scope: scope, product: product, firmware: firmware} = context
      now = DateTime.utc_now(:second)
      version = firmware.version

      assert %{details: details, firmware: [{^version, 5}]} =
               DetectionList.facets(scope, product, :open, filters(), now)

      assert %{firmware: [{^version, 5}]} =
               DetectionList.facets(scope, product, :open, filters(%{firmware: version}), now)

      assert details |> Enum.map(& &1.value) |> Enum.sort() ==
               ~w(SoilProbe.SensorTimeout cpu_usage_percent mem_used_percent)

      assert %{details: [%{value: "wifi", count: 2}]} =
               DetectionList.facets(scope, product, :open, filters(%{picked: [:flapping]}), now)

      # With several picked, the metrics and alarm names of those named by one.
      assert %{details: [%{value: "SoilProbe.SensorTimeout"}]} =
               DetectionList.facets(scope, product, :open, filters(%{picked: [:alarm, :flapping]}), now)
    end
  end
end
