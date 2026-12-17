defmodule NervesHub.HealthDetectionsTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.Anomalies
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.Devices
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.FlappingDetector
  alias NervesHub.HealthDetections.FlappingSettings
  alias NervesHub.HealthDetections.Status
  alias NervesHub.Products.Product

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

  defp device_kinds(device) do
    AuditLog
    |> where(resource_id: ^device.id, resource_type: ^Devices.Device)
    |> where([a], not is_nil(a.kind))
    |> select([a], a.kind)
    |> Repo.all()
    |> Enum.sort()
  end

  defp audit_descriptions(product) do
    AuditLog
    |> where(resource_id: ^product.id, resource_type: ^Product)
    |> select([a], a.description)
    |> Repo.all()
  end

  describe "flapping settings" do
    test "are the defaults, and on, for a product that never changed them", %{product: product} do
      assert %FlappingSettings{enabled: true, drops: 3, window_minutes: 60, confirm_minutes: 90, hold_hours: 2} =
               Repo.reload!(product).flapping
    end

    # Every product made before the settings existed has `{}`, the column's default.
    test "are the defaults, and on, for a product stored before they existed", context do
      %{owner: owner, product: product, now: now} = context

      # Ecto loads NULL as nil rather than the defaults, so the column fills
      # every existing product with `{}`.
      assert %{rows: [["NO", "'{}'::jsonb"]]} =
               Repo.query!("""
               SELECT is_nullable, column_default FROM information_schema.columns
               WHERE table_name = 'products' AND column_name = 'flapping'
               """)

      Repo.query!("UPDATE products SET flapping = '{}' WHERE id = $1", [product.id])

      assert %FlappingSettings{enabled: true, drops: 3, window_minutes: 60, confirm_minutes: 90, hold_hours: 2} =
               Repo.reload!(product).flapping

      assert product.id in HealthDetections.flapping_product_ids()
      assert {:ok, %{raised: 0}} = FlappingDetector.check(product.id, now)

      assert {:ok, %Product{flapping: %FlappingSettings{hold_hours: 1}}} =
               HealthDetections.save_flapping(Repo.reload!(product), %{hold_hours: 1}, owner)

      assert [entry] = audit_descriptions(product)

      assert entry =~
               "ended after 2 hours connected to 3 drops in 60 minutes, confirmed 90 minutes on, ended after 1 hour connected"
    end

    test "save the numbers given, and say who changed them", %{owner: owner, product: product} do
      assert {:ok, %Product{flapping: %FlappingSettings{drops: 5, window_minutes: 30, hold_hours: 2}}} =
               HealthDetections.save_flapping(product, %{"drops" => "5", "window_minutes" => "30"}, owner)

      assert %FlappingSettings{drops: 5, window_minutes: 30} = Repo.reload!(product).flapping

      assert [entry] = audit_descriptions(product)

      assert entry =~
               "changed when flapping connections open and end from 3 drops in 60 minutes, confirmed 90 minutes on, " <>
                 "ended after 2 hours connected to 5 drops in 30 minutes"

      {:ok, _same} = HealthDetections.save_flapping(product, %{"drops" => "5"}, owner)
      assert [_entry] = audit_descriptions(product)
    end

    test "refuse numbers out of range", %{owner: owner, product: product} do
      assert {:error, %Ecto.Changeset{}} = HealthDetections.save_flapping(product, %{drops: 1}, owner)
      assert {:error, %Ecto.Changeset{}} = HealthDetections.save_flapping(product, %{window_minutes: 45}, owner)
      assert {:error, %Ecto.Changeset{}} = HealthDetections.save_flapping(product, %{hold_hours: 0}, owner)
      assert %FlappingSettings{drops: 3} = Repo.reload!(product).flapping
    end

    # So once it's back on, every device starts afresh.
    test "turned off end the open detections and clear the dismissed ones", context do
      %{owner: owner, org: org, product: product, firmware: firmware, device: device} = context
      open = Fixtures.flapping_detection_fixture(device)

      dismissed =
        Fixtures.flapping_detection_fixture(Fixtures.device_fixture(org, product, firmware), %{
          ended_at: DateTime.utc_now(:second),
          end_reason: :dismissed,
          feedback: :expected
        })

      assert {:ok, %Product{flapping: %FlappingSettings{enabled: false}}} =
               HealthDetections.save_flapping(product, %{enabled: false}, owner)

      assert %Detection{end_reason: :switched_off} = Repo.reload!(open)
      assert %Detection{cleared_at: %DateTime{}} = Repo.reload!(dismissed)
      assert [entry] = audit_descriptions(product)
      assert entry =~ "turned flapping connections off in product #{product.name}"
    end
  end

  test "flapping_product_ids/0 lists the products with flapping on and devices", context do
    %{owner: owner, org: org, product: product} = context
    off = Fixtures.product_fixture(owner, org, %{name: "off"})
    {:ok, _off} = HealthDetections.save_flapping(off, %{enabled: false}, owner)
    Fixtures.device_fixture(org, off, context.firmware)
    empty = Fixtures.product_fixture(owner, org, %{name: "empty"})

    ids = HealthDetections.flapping_product_ids()

    assert product.id in ids
    refute off.id in ids
    refute empty.id in ids
  end

  describe "alarm settings" do
    test "audit only the rules that changed, so one edit of many rules reads whole", context do
      %{owner: owner, product: product} = context
      rules = for index <- 1..30, do: %{pattern: "SoilProbe.Sensor#{index}", counts_as: :warning}
      {:ok, product} = HealthDetections.save_alarms(product, %{default: :none, rules: rules}, owner)

      changed =
        rules
        |> List.replace_at(0, %{pattern: "SoilProbe.Sensor1", counts_as: :unhealthy})
        |> List.delete_at(1)
        |> Kernel.++([%{pattern: "Pump.*", counts_as: :warning}])

      {:ok, _product} = HealthDetections.save_alarms(product, %{default: :warning, rules: changed}, owner)

      assert ("User #{owner.name} changed what alarms count as: \"SoilProbe.Sensor1\" from Warning to Unhealthy, " <>
                ~s(added "Pump.*" as Warning, removed "SoilProbe.Sensor2", any other from nothing to Warning ) <>
                "in product #{product.name}") in audit_descriptions(product)
    end
  end

  describe "ignoring alarms" do
    test "audits a rule that ignores, and one that takes a built-in's place", %{owner: owner, product: product} do
      {:ok, product} =
        HealthDetections.save_alarms(product, %{rules: [%{pattern: "disk_full", counts_as: :warning}]}, owner)

      rules = [
        %{pattern: "disk_full", counts_as: "ignore"},
        %{pattern: "NervesHubLink.UpdateInProgress", counts_as: :warning}
      ]

      {:ok, _product} = HealthDetections.save_alarms(product, %{rules: rules}, owner)

      assert ("User #{owner.name} changed what alarms count as: \"disk_full\" from Warning to ignored, " <>
                ~s("NervesHubLink.UpdateInProgress" from ignored to Warning in product #{product.name})) in audit_descriptions(
               product
             )
    end
  end

  describe "dismiss/4" do
    test "ends an open one with what it was", %{owner: owner, org: org, device: device} do
      detection = Fixtures.flapping_detection_fixture(device)

      assert {:ok, %Detection{end_reason: :dismissed, feedback: :expected, note: "Swapping the antenna"} = dismissed} =
               HealthDetections.dismiss(scope(owner, org), detection.id, :expected, " Swapping the antenna ")

      assert dismissed.feedback_by_id == owner.id
      assert dismissed.cleared_at == nil

      assert AuditLog
             |> where(resource_id: ^device.id, kind: :flapping_dismissed)
             |> select([a], a.description)
             |> Repo.one!() ==
               "User #{owner.name} dismissed the flapping connection on device #{device.identifier} " <>
                 "as an expected change: \"Swapping the antenna\""
    end

    test "can't reach one that ended, or one in another organization", %{owner: owner, org: org, device: device} do
      ended =
        Fixtures.flapping_detection_fixture(device, %{ended_at: DateTime.utc_now(:second), end_reason: :recovered})

      assert HealthDetections.dismiss(scope(owner, org), ended.id, :expected, nil) == {:error, :not_found}

      other_owner = Fixtures.user_fixture()
      other_org = Fixtures.org_fixture(other_owner, %{name: "other-org"})
      open = Fixtures.flapping_detection_fixture(device)
      assert HealthDetections.dismiss(scope(other_owner, other_org), open.id, :expected, nil) == {:error, :not_found}
    end

    test "refuses a note that's too long", %{owner: owner, org: org, device: device} do
      detection = Fixtures.flapping_detection_fixture(device)
      note = String.duplicate("a", Detection.note_max_length() + 1)

      assert {:error, %Ecto.Changeset{}} = HealthDetections.dismiss(scope(owner, org), detection.id, :expected, note)
    end
  end

  describe "dismiss_permission/1 and dismiss_detection/4" do
    test "an anomaly or outlier needs anomaly:dismiss, the others health_detection:dismiss" do
      assert HealthDetections.dismiss_permission(%Detection{kind: :anomaly}) == :"anomaly:dismiss"
      assert HealthDetections.dismiss_permission(%Detection{kind: :outlier}) == :"anomaly:dismiss"
      assert HealthDetections.dismiss_permission(%Detection{kind: :threshold}) == :"health_detection:dismiss"
      assert HealthDetections.dismiss_permission(%Detection{kind: :flapping}) == :"health_detection:dismiss"
    end

    test "dismisses one of the platform's own as dismiss/4 does", %{owner: owner, org: org, device: device} do
      detection = Fixtures.flapping_detection_fixture(device)

      assert {:ok, %Detection{end_reason: :dismissed, feedback: :not_a_problem}} =
               HealthDetections.dismiss_detection(scope(owner, org), detection, :not_a_problem, nil)
    end
  end

  describe "dismiss_all/4" do
    setup %{org: org, product: product, firmware: firmware, device: device} do
      product = product |> Product.anomalies_changeset(:on) |> Repo.update!()
      other = Fixtures.device_fixture(org, product, firmware)

      over =
        Fixtures.flapping_detection_fixture(device, %{
          kind: :threshold,
          key: "cpu_usage_percent",
          detector: "threshold",
          level: :unhealthy,
          latest: 96.0,
          metadata: %{"warning" => 80.0, "alert" => 90.0}
        })

      flapping = Fixtures.flapping_detection_fixture(device)

      alarm =
        Fixtures.flapping_detection_fixture(other, %{kind: :alarm, key: "Probe.Lost", detector: "alarm", latest: 1.0})

      {:ok, %{id: anomaly_id}} =
        Anomalies.suspect(product.id, %{
          device_id: other.id,
          key: "mem_used_mb",
          detector: "basic",
          detector_version: "1",
          started_at: DateTime.add(DateTime.utc_now(:second), -45, :minute),
          detected_at: DateTime.utc_now(:second),
          usual_low: 1180.0,
          typical: 1210.0,
          usual_high: 1240.0,
          latest: 1302.0,
          latest_at: DateTime.utc_now(:second),
          peak: 1302.0,
          last_outside_at: DateTime.utc_now(:second)
        })

      Status.update([device.id, other.id])

      %{product: product, other: other, over: over, flapping: flapping, alarm: alarm, anomaly_id: anomaly_id}
    end

    test "dismisses open ones of every kind together, each with its own Activity entry", context do
      %{owner: owner, org: org, device: device, other: other} = context
      %{over: over, flapping: flapping, alarm: alarm, anomaly_id: anomaly_id} = context
      assert Repo.get_by!(DeviceHealth, device_id: device.id).causes != []

      assert {:ok, dismissed} =
               HealthDetections.dismiss_all(
                 scope(owner, org),
                 [over.id, flapping.id, alarm.id, anomaly_id],
                 :not_a_problem,
                 " Bench units "
               )

      assert dismissed |> Enum.map(& &1.id) |> Enum.sort() == Enum.sort([over.id, flapping.id, alarm.id, anomaly_id])

      for id <- [over.id, flapping.id, alarm.id, anomaly_id] do
        assert %Detection{end_reason: :dismissed, feedback: :not_a_problem, note: "Bench units"} =
                 Repo.get!(Detection, id)
      end

      assert device_kinds(device) == [:flapping_dismissed, :threshold_dismissed]
      assert device_kinds(other) == [:alarm_dismissed, :anomaly_dismissed, :anomaly_suspected]
      assert Repo.get_by!(DeviceHealth, device_id: device.id).causes == []
    end

    test "leaves alone one that ended, and one the scope can't see", context do
      %{owner: owner, org: org, product: product, firmware: firmware, flapping: flapping, over: over} = context
      tagged = Fixtures.device_fixture(org, product, firmware, %{tags: ["support"]})
      shown = Fixtures.flapping_detection_fixture(tagged)

      ended =
        Fixtures.flapping_detection_fixture(tagged, %{ended_at: DateTime.utc_now(:second), end_reason: :recovered})

      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"], permissions: ["health_detection:dismiss"]})
      limited = Fixtures.user_fixture()
      {:ok, _} = Accounts.add_org_user(org, limited, %{org_role_id: role.id})

      assert {:ok, [%Detection{id: id}]} =
               HealthDetections.dismiss_all(scope(limited, org), [shown.id, ended.id, flapping.id], :expected, nil)

      assert id == shown.id
      assert %Detection{end_reason: :recovered} = Repo.reload!(ended)
      assert %Detection{ended_at: nil} = Repo.reload!(flapping)

      other_owner = Fixtures.user_fixture()
      other_org = Fixtures.org_fixture(other_owner, %{name: "elsewhere"})
      assert {:ok, []} = HealthDetections.dismiss_all(scope(other_owner, other_org), [over.id], :expected, nil)
      assert %Detection{ended_at: nil} = Repo.reload!(over)
    end

    test "dismisses none when the note is too long", %{owner: owner, org: org, over: over, anomaly_id: anomaly_id} do
      note = String.duplicate("a", Detection.note_max_length() + 1)

      assert {:error, %Ecto.Changeset{}} =
               HealthDetections.dismiss_all(scope(owner, org), [over.id, anomaly_id], :expected, note)

      assert %Detection{ended_at: nil} = Repo.reload!(over)
      assert %Detection{ended_at: nil} = Repo.get!(Detection, anomaly_id)
    end
  end

  test "a device moving to another product ends its open ones", %{owner: owner, org: org, device: device} do
    detection = Fixtures.flapping_detection_fixture(device)
    other = Fixtures.product_fixture(owner, org, %{name: "other"})

    {:ok, _moved} = Devices.move(device, other, owner)

    assert %Detection{end_reason: :moved} = Repo.reload!(detection)
  end

  describe "what a person sees" do
    setup %{org: org, product: product, firmware: firmware, device: device, now: now} do
      tagged = Fixtures.device_fixture(org, product, firmware, %{tags: ["support"]})

      cellular =
        Fixtures.flapping_detection_fixture(tagged, %{
          stage: :suspected,
          confirmed_at: nil,
          metadata: %{"drops" => [], "interface" => "cellular"}
        })

      %{
        tagged: tagged,
        confirmed: Fixtures.flapping_detection_fixture(device),
        suspected: cellular,
        recovered:
          Fixtures.flapping_detection_fixture(Fixtures.device_fixture(org, product, firmware), %{
            ended_at: DateTime.add(now, -2, :hour),
            end_reason: :recovered
          }),
        last_week:
          Fixtures.flapping_detection_fixture(Fixtures.device_fixture(org, product, firmware), %{
            ended_at: DateTime.add(now, -6, :day),
            end_reason: :recovered
          }),
        long_ago:
          Fixtures.flapping_detection_fixture(Fixtures.device_fixture(org, product, firmware), %{
            ended_at: DateTime.add(now, -40, :day),
            end_reason: :recovered
          })
      }
    end

    test "is every device's for a member who sees them all", %{owner: owner, org: org, product: product} = context do
      scope = scope(owner, org)

      assert HealthDetections.open_count(scope, product) == 2

      assert HealthDetections.open_device_ids(scope, product) ==
               MapSet.new([context.confirmed.device_id, context.suspected.device_id])
    end

    test "is only their devices' for a member limited to tagged devices", %{org: org, product: product} = context do
      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})
      limited = scope(member, org)

      assert HealthDetections.open_count(limited, product) == 1
      assert HealthDetections.open_device_ids(limited, product) == MapSet.new([context.suspected.device_id])
      assert HealthDetections.dismiss(limited, context.confirmed.id, :expected, nil) == {:error, :not_found}
    end

    test "leaves out deleted devices, and detections of other kinds",
         %{owner: owner, org: org, product: product} = context do
      {:ok, _deleted} = Devices.delete_device(context.tagged)
      assert HealthDetections.open_count(scope(owner, org), product) == 1

      Repo.update_all(where(Detection, id: ^context.confirmed.id), set: [kind: "anomaly"])
      assert HealthDetections.open_count(scope(owner, org), product) == 0
    end
  end
end
