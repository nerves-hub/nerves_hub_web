defmodule NervesHub.HealthDetectionsTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.Devices
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.FlappingDetector
  alias NervesHub.HealthDetections.FlappingSettings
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

      assert %{confirmed: 1, suspected: 1, ended_day: 1, ended_month: 2} =
               HealthDetections.counts(scope, product, nil, context.now)

      assert HealthDetections.open_interfaces(scope, product) == [{"cellular", 1}, {"wifi", 1}]

      assert [confirmed, suspected] = HealthDetections.list_open(scope, product, nil)
      assert {confirmed.id, suspected.id} == {context.confirmed.id, context.suspected.id}
      assert confirmed.device.id == context.device.id

      assert [%{id: id}] = HealthDetections.list_open(scope, product, "cellular")
      assert id == context.suspected.id

      since = DateTime.add(context.now, -30, :day)
      assert [first, second] = HealthDetections.list_ended(scope, product, nil, since, 1, 25)
      assert {first.id, second.id} == {context.recovered.id, context.last_week.id}
      assert [_one] = HealthDetections.list_ended(scope, product, nil, since, 2, 1)
    end

    test "is only their devices' for a member limited to tagged devices", %{org: org, product: product} = context do
      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})
      limited = scope(member, org)

      assert HealthDetections.open_count(limited, product) == 1
      assert [%{id: id}] = HealthDetections.list_open(limited, product, nil)
      assert id == context.suspected.id
      assert %{confirmed: 0, suspected: 1, ended_month: 0} = HealthDetections.counts(limited, product, nil, context.now)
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
