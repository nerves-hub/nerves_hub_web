defmodule NervesHub.HealthDetections.AlarmListTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections.AlarmList
  alias NervesHub.HealthDetections.AlarmRule
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.Detection

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    owner = Fixtures.user_fixture()
    org = Fixtures.org_fixture(owner)
    product = Fixtures.product_fixture(owner, org)
    org_key = Fixtures.org_key_fixture(org, owner, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    [one, two, three] = for _ <- 1..3, do: Fixtures.device_fixture(org, product, firmware)

    %{owner: owner, org: org, product: product, one: one, two: two, three: three, scope: scope(owner, org, product)}
  end

  defp scope(user, org, product),
    do: user |> Repo.reload!() |> Scope.for_user() |> Scope.put_org(org) |> Map.put(:product, product)

  defp alarm(device, name, attrs \\ %{}) do
    Fixtures.flapping_detection_fixture(
      device,
      Map.merge(%{kind: :alarm, detector: "alarm", key: name, latest: 1.0, metadata: %{"raised" => true}}, attrs)
    )
  end

  defp ago(minutes), do: DateTime.add(DateTime.utc_now(:second), -minutes, :minute)

  @settings %AlarmSettings{
    default: :warning,
    rules: [%AlarmRule{pattern: "Probe.*", counts_as: :unhealthy}, %AlarmRule{pattern: "noisy", counts_as: :none}]
  }

  describe "counts/5" do
    test "counts the open and ended, and the devices the confirmed ones make Unhealthy and Warning", context do
      %{scope: scope, product: product, one: one, two: two, three: three} = context

      alarm(one, "Probe.Timeout")
      alarm(one, "disk_full")
      alarm(two, "disk_full")
      alarm(two, "noisy")
      alarm(three, "Probe.Timeout", %{stage: :suspected, confirmed_at: nil})
      alarm(three, "old", %{ended_at: ago(60), end_reason: :recovered})
      alarm(three, "older", %{ended_at: ago(3 * 24 * 60), end_reason: :recovered})
      alarm(three, "oldest", %{ended_at: ago(40 * 24 * 60), end_reason: :recovered})

      assert AlarmList.counts(scope, product, nil, @settings, DateTime.utc_now(:second)) == %{
               confirmed: 4,
               suspected: 1,
               devices: 3,
               unhealthy: 1,
               warning: 1,
               ended_day: 1,
               ended_month: 2
             }

      assert %{confirmed: 2, suspected: 0, devices: 2, unhealthy: 0, warning: 2} =
               AlarmList.counts(scope, product, "disk_full", @settings, DateTime.utc_now(:second))
    end

    test "counts only the devices a tag-limited member sees", context do
      %{org: org, product: product, one: one, two: two} = context
      {:ok, one} = NervesHub.Devices.update_device(one, %{tags: ["support"]})

      alarm(one, "disk_full")
      alarm(two, "disk_full")

      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      limited = Fixtures.user_fixture()
      {:ok, _} = Accounts.add_org_user(org, limited, %{org_role_id: role.id})

      assert %{confirmed: 1, devices: 1} =
               AlarmList.counts(scope(limited, org, product), product, nil, @settings, DateTime.utc_now(:second))

      assert AlarmList.open_count(scope(limited, org, product), product) == 1
      assert AlarmList.open_count(context.scope, product) == 2
    end
  end

  describe "names/3" do
    test "lists the names open or ended since, the most open first", context do
      %{scope: scope, product: product, one: one, two: two} = context

      alarm(one, "disk_full")
      alarm(two, "disk_full")
      alarm(one, "Probe.Timeout")
      alarm(two, "old", %{ended_at: ago(60), end_reason: :recovered})
      alarm(two, "oldest", %{ended_at: ago(40 * 24 * 60), end_reason: :recovered})

      assert AlarmList.names(scope, product, ago(30 * 24 * 60)) == [
               {"disk_full", 2},
               {"Probe.Timeout", 1},
               {"old", 0}
             ]
    end
  end

  describe "list_open/4" do
    test "lists the confirmed by what they count as then the longest confirmed, then the suspected", context do
      %{scope: scope, product: product, one: one, two: two, three: three} = context

      noisy = alarm(one, "noisy", %{confirmed_at: ago(300)})
      warning = alarm(two, "disk_full", %{confirmed_at: ago(200)})
      older_warning = alarm(three, "mem_high", %{confirmed_at: ago(400)})
      unhealthy = alarm(one, "Probe.Timeout", %{confirmed_at: ago(10)})
      suspected = alarm(two, "Probe.Timeout", %{stage: :suspected, confirmed_at: nil})
      alarm(three, "old", %{ended_at: ago(60), end_reason: :recovered})

      assert Enum.map(AlarmList.list_open(scope, product, nil, @settings), & &1.id) ==
               [unhealthy.id, older_warning.id, warning.id, noisy.id, suspected.id]

      assert [%{id: id, device: %{id: device_id}}] = AlarmList.list_open(scope, product, "disk_full", @settings)
      assert {id, device_id} == {warning.id, two.id}
    end

    test "puts one that counts for most first even when 500 were confirmed before it", context do
      %{scope: scope, product: product, one: one} = context
      now = NaiveDateTime.utc_now(:second)

      rows =
        for index <- 1..500 do
          at = DateTime.add(ago(600), index, :second)

          %{
            org_id: one.org_id,
            product_id: one.product_id,
            device_id: one.id,
            kind: :alarm,
            key: "disk.#{index}",
            direction: :up,
            detector: "alarm",
            detector_version: "1",
            stage: :confirmed,
            started_at: at,
            detected_at: at,
            confirmed_at: at,
            latest: 1.0,
            latest_at: at,
            last_outside_at: at,
            metadata: %{"raised" => true},
            inserted_at: now,
            updated_at: now
          }
        end

      {500, _rows} = Repo.insert_all(Detection, rows)
      unhealthy = alarm(one, "Probe.Timeout", %{confirmed_at: ago(1)})

      assert [first | _rest] = open = AlarmList.list_open(scope, product, nil, @settings)
      assert first.id == unhealthy.id
      assert length(open) == 500
    end
  end

  describe "list_ended/6" do
    test "pages the ended since, newest first, with who dismissed each", context do
      %{scope: scope, owner: owner, product: product, one: one} = context

      recovered = alarm(one, "disk_full", %{ended_at: ago(30), end_reason: :recovered})

      dismissed =
        alarm(one, "mem_high", %{
          ended_at: ago(10),
          end_reason: :dismissed,
          feedback: :expected,
          feedback_by_id: owner.id
        })

      alarm(one, "open")
      alarm(one, "oldest", %{ended_at: ago(40 * 24 * 60), end_reason: :recovered})

      since = ago(30 * 24 * 60)

      assert [first, second] = AlarmList.list_ended(scope, product, nil, since, 1, 25)
      assert {first.id, first.feedback_by.id, second.id} == {dismissed.id, owner.id, recovered.id}
      assert [%{id: id}] = AlarmList.list_ended(scope, product, nil, since, 2, 1)
      assert id == recovered.id
      assert [] = AlarmList.list_ended(scope, product, "open", since, 1, 25)
    end
  end
end
