defmodule NervesHub.HealthDetections.AlarmStatsTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections.AlarmRule
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.AlarmStats

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    devices = for _ <- 1..3, do: Fixtures.device_fixture(org, product, firmware)

    %{product: product, devices: devices}
  end

  defp alarm(device, name, attrs \\ %{}) do
    Fixtures.flapping_detection_fixture(
      device,
      Map.merge(%{kind: :alarm, detector: "alarm", key: name, latest: 1.0, metadata: %{"raised" => true}}, attrs)
    )
  end

  defp days_ago(days), do: DateTime.add(DateTime.utc_now(:second), -days, :day)

  describe "raised/2" do
    test "lists each name raised since, the most devices first", %{product: product, devices: [one, two, three]} do
      alarm(one, "Probe.BatteryLow")
      alarm(two, "Probe.BatteryLow", %{ended_at: days_ago(2), end_reason: :recovered})
      alarm(three, "disk_full")
      alarm(three, "mem_high", %{ended_at: days_ago(40), end_reason: :recovered})

      assert AlarmStats.raised(product, days_ago(30)) == [{"Probe.BatteryLow", 2}, {"disk_full", 1}]
    end

    test "leaves out a deleted device", %{product: product, devices: [one | _]} do
      alarm(one, "disk_full")
      one |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()

      assert AlarmStats.raised(product, days_ago(30)) == []
    end
  end

  describe "devices/3" do
    test "counts each device once in a group, and none for a group with no names", %{
      product: product,
      devices: [one, two, _three]
    } do
      alarm(one, "Probe.BatteryLow")
      alarm(one, "Probe.Timeout")
      alarm(two, "disk_full")

      assert AlarmStats.devices(product, days_ago(30), %{
               "Probe.*" => ["Probe.BatteryLow", "Probe.Timeout"],
               "mem_high" => ["mem_high"],
               default: []
             }) == %{"Probe.*" => 1, "mem_high" => 0, default: 0}
    end
  end

  describe "last_week/3" do
    test "counts devices with a confirmed alarm, and what each settings would make them", %{
      product: product,
      devices: [one, two, three]
    } do
      alarm(one, "Probe.Timeout")
      alarm(two, "disk_full", %{ended_at: days_ago(3), end_reason: :recovered})
      alarm(three, "mem_high", %{stage: :suspected, confirmed_at: nil})
      alarm(three, "old", %{ended_at: days_ago(9), end_reason: :recovered})

      nothing = %AlarmSettings{}

      probes_unhealthy = %AlarmSettings{
        default: :warning,
        rules: [%AlarmRule{pattern: "Probe.*", counts_as: :unhealthy}]
      }

      assert AlarmStats.last_week(product, [nothing, probes_unhealthy], DateTime.utc_now(:second)) == [
               %{confirmed: 2, warning: 0, unhealthy: 0},
               %{confirmed: 2, warning: 1, unhealthy: 1}
             ]
    end

    test "leaves out the names each settings ignores", %{product: product, devices: [one, two, _three]} do
      alarm(one, "disk_full")
      alarm(two, "Probe.Timeout")

      ignoring = %AlarmSettings{
        default: :warning,
        rules: [%AlarmRule{pattern: "disk_full", counts_as: :none, ignore: true}]
      }

      assert AlarmStats.last_week(product, [%AlarmSettings{default: :warning}, ignoring], DateTime.utc_now(:second)) ==
               [
                 %{confirmed: 2, warning: 2, unhealthy: 0},
                 %{confirmed: 1, warning: 1, unhealthy: 0}
               ]
    end

    test "counts nothing without alarms", %{product: product} do
      assert AlarmStats.last_week(product, [%AlarmSettings{}], DateTime.utc_now(:second)) == [
               %{confirmed: 0, warning: 0, unhealthy: 0}
             ]
    end
  end

  describe "what's raised now" do
    test "counts the devices with each name raised, and in each group, from device_alarms", %{
      product: product,
      devices: [one, two, three]
    } do
      Fixtures.device_alarms_fixture(one, %{"NervesHubLink.UpdateInProgress" => nil, "disk_full" => "/data"})
      Fixtures.device_alarms_fixture(two, %{"NervesHubLink.UpdateInProgress" => nil})
      Fixtures.device_alarms_fixture(three, %{"Probe.Timeout" => nil})

      # Ties go by the database's collation.
      assert [{"NervesHubLink.UpdateInProgress", 2} | rest] = AlarmStats.raised_now(product)
      assert Enum.sort(rest) == [{"Probe.Timeout", 1}, {"disk_full", 1}]

      assert AlarmStats.raising(product, %{
               updating: ["NervesHubLink.UpdateInProgress"],
               other: ["disk_full", "NervesHubLink.UpdateInProgress"],
               none: []
             }) == %{updating: 2, other: 2, none: 0}
    end

    test "counts the open detections by name, not the ended or dismissed", %{product: product, devices: [one, two, _]} do
      alarm(one, "disk_full")
      alarm(two, "disk_full")
      alarm(two, "mem_high", %{ended_at: days_ago(1), end_reason: :recovered})
      alarm(one, "mem_high", %{ended_at: days_ago(1), end_reason: :dismissed})

      assert AlarmStats.open_by_name(product) == %{"disk_full" => 2}
    end
  end
end
