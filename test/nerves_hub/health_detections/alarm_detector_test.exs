migration = Path.expand("../../../priv/repo/migrations/20261216183512_add_alarm_detections.exs", __DIR__)

# `mix test` runs pending migrations first, which may have loaded it already.
Code.ensure_loaded?(NervesHub.Repo.Migrations.AddAlarmDetections) || Code.require_file(migration)

defmodule NervesHub.HealthDetections.AlarmDetectorTest do
  use NervesHub.DataCase, async: true

  import ExUnit.CaptureLog

  alias NervesHub.Accounts.Scope
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices
  alias NervesHub.Devices.Alarms
  alias NervesHub.Devices.DeviceAlarm
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.AlarmDetector
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.Products.Notification
  alias NervesHub.Products.Product
  alias NervesHub.Repo.Migrations.AddAlarmDetections
  alias NervesHub.Workers.OpenAlarmDetections

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    owner = Fixtures.user_fixture()
    org = Fixtures.org_fixture(owner)
    product = Fixtures.product_fixture(owner, org)
    org_key = Fixtures.org_key_fixture(org, owner, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)
    info = %DeviceInfo{device_id: device.id, product_id: product.id, org_id: org.id}

    %{owner: owner, org: org, product: product, device: device, info: info, now: DateTime.utc_now(:second)}
  end

  defp ago(now, minutes), do: DateTime.add(now, -minutes, :minute)
  defp later(now, minutes), do: DateTime.add(now, minutes, :minute)

  defp alarms(device) do
    Detection
    |> where([f], f.device_id == ^device.id and f.kind == :alarm)
    |> order_by([f], asc: f.id)
    |> Repo.all()
  end

  defp limit_notifications(product_id) do
    Notification
    |> where([n], n.product_id == ^product_id and n.kind == :alarm_names_limit)
    |> Repo.all()
  end

  defp scope(user, org), do: user |> Repo.reload!() |> Scope.for_user() |> Scope.put_org(org)

  # Changes the rules without saving them, as a node on an earlier release
  # sees them, or a save made while a raise was on its way.
  defp change_rules(product, rules) do
    product
    |> Repo.reload!()
    |> Product.alarms_changeset(%{
      rules: Enum.map(rules, fn {pattern, level} -> %{pattern: pattern, counts_as: level} end)
    })
    |> Repo.update!()
  end

  defp count_as(product, owner, rules, default \\ :none) do
    {:ok, product} =
      HealthDetections.save_alarms(
        product,
        %{default: default, rules: Enum.map(rules, fn {pattern, level} -> %{pattern: pattern, counts_as: level} end)},
        owner
      )

    product
  end

  describe "raising" do
    test "opens a suspected detection from when the alarm was raised", %{device: device, info: info, now: now} do
      :ok = Alarms.raise_alarm(info, "Elixir.SoilProbe.SensorTimeout", "no reading", ago(now, 2))

      assert [
               %Detection{
                 kind: :alarm,
                 key: "SoilProbe.SensorTimeout",
                 detector: "alarm",
                 stage: :suspected,
                 latest: 1.0,
                 ended_at: nil
               } = detection
             ] = alarms(device)

      assert detection.started_at == ago(now, 2)
      assert Detection.raised?(detection)
      assert Detection.description(detection) == "no reading"
      assert Detection.edges(detection) == [{ago(now, 2), :raised}]
    end

    test "opens one confirmed already when it was raised long enough ago", %{device: device, info: info, now: now} do
      :ok = Alarms.sync(info, %{"BatteryLow" => "3.1 V"}, ago(now, 30))

      assert [%Detection{stage: :confirmed} = detection] = alarms(device)
      assert detection.confirmed_at == ago(now, 20)
    end

    test "confirms at once with no minutes to wait", context do
      %{owner: owner, product: product, device: device, info: info, now: now} = context
      {:ok, _product} = HealthDetections.save_alarms(product, %{confirm_minutes: 0}, owner)

      :ok = Alarms.raise_alarm(info, "BatteryLow", nil, now)

      assert [%Detection{stage: :confirmed, confirmed_at: ^now}] = alarms(device)
    end

    test "carries an episode on through a gap, and its third raise confirms it", context do
      %{device: device, info: info, now: now} = context

      :ok = Alarms.raise_alarm(info, "PumpStalled", nil, ago(now, 6))
      :ok = Alarms.clear_alarm(info, "PumpStalled", ago(now, 5))
      :ok = Alarms.raise_alarm(info, "PumpStalled", nil, ago(now, 4))

      assert [%Detection{stage: :suspected, latest: 2.0}] = alarms(device)

      :ok = Alarms.clear_alarm(info, "PumpStalled", ago(now, 3))
      :ok = Alarms.raise_alarm(info, "PumpStalled", nil, ago(now, 2))

      assert [%Detection{stage: :confirmed, latest: 3.0, ended_at: nil} = detection] = alarms(device)
      assert detection.confirmed_at == ago(now, 2)
      assert length(Detection.edges(detection)) == 5
    end

    test "starts a new episode once the last has been clear long enough", context do
      %{device: device, info: info, now: now} = context

      :ok = Alarms.raise_alarm(info, "PumpStalled", nil, ago(now, 40))
      :ok = Alarms.clear_alarm(info, "PumpStalled", ago(now, 30))
      :ok = Alarms.raise_alarm(info, "PumpStalled", nil, ago(now, 1))

      assert [first, second] = alarms(device)
      assert first.end_reason == :recovered
      assert first.ended_at == ago(now, 15)
      assert second.ended_at == nil and second.started_at == ago(now, 1)
    end

    test "opens no more names for a device than its limit, counting those made in the last day", context do
      %{device: device, info: info, now: now} = context
      max = AlarmDetector.max_names_per_device()
      names = Map.new(1..(max + 1), &{"Probe.#{&1}", nil})

      assert capture_log(fn -> :ok = Alarms.sync(info, names) end) =~ "not opening 1 more"
      assert length(alarms(device)) == max
      assert Repo.aggregate(where(DeviceAlarm, device_id: ^device.id), :count) == max + 1

      # The product is told, naming the one that opened nothing.
      assert [%Notification{level: :warning, occurrence_count: 1, metadata: metadata}] =
               limit_notifications(device.product_id)

      assert %{"identifier" => identifier, "alarm" => alarm, "max_names" => ^max} = metadata
      assert identifier == device.identifier
      assert Map.has_key?(names, alarm) and alarm not in Enum.map(alarms(device), & &1.key)

      # Ended, they still count for the day they started.
      :ok = Alarms.sync(info, %{})
      assert {:ok, %{ended: ^max}} = AlarmDetector.check(later(now, 20))

      capture_log(fn -> :ok = Alarms.raise_alarm(info, "Probe.New", nil) end)
      assert length(alarms(device)) == max

      # Told once a minute at most, however many it refuses.
      assert [%Notification{occurrence_count: 1}] = limit_notifications(device.product_id)
    end

    test "counts one made today toward the limit however long ago the device says it raised it", context do
      %{device: device, info: info, now: now} = context
      max = AlarmDetector.max_names_per_device()
      long_ago = ago(now, 25 * 60)

      for index <- 1..max do
        :ok = Alarms.raise_alarm(info, "Probe.#{index}", nil, long_ago)
        :ok = Alarms.clear_alarm(info, "Probe.#{index}", DateTime.add(long_ago, 1, :second))
      end

      assert {:ok, %{ended: ^max}} = AlarmDetector.check(now)

      assert capture_log(fn -> :ok = Alarms.raise_alarm(info, "Probe.New", nil, long_ago) end) =~
               "not opening 1 more"

      assert length(alarms(device)) == max
      assert [%Notification{metadata: %{"alarm" => "Probe.New"}}] = limit_notifications(device.product_id)
    end

    test "counts names toward the limit, so one that keeps coming back leaves room for new ones", context do
      %{device: device, info: info, now: now} = context
      max = AlarmDetector.max_names_per_device()
      episodes = AlarmDetector.max_episodes_per_day()
      :ok = Alarms.sync(info, Map.new(1..(max - 2), &{"Probe.#{&1}", nil}))
      come_back(info, "PumpStalled", now)
      assert length(alarms(device)) == max - 2 + episodes

      :ok = Alarms.raise_alarm(info, "Probe.New", nil)
      assert length(alarms(device)) == max - 1 + episodes

      assert capture_log(fn -> :ok = Alarms.raise_alarm(info, "Probe.Newer", nil) end) =~ "not opening 1 more"
      assert length(alarms(device)) == max - 1 + episodes
    end

    test "carries an alarm on once it has opened its episodes for the day", %{device: device, info: info, now: now} do
      episodes = AlarmDetector.max_episodes_per_day()
      come_back(info, "PumpStalled", now)
      assert [%Detection{ended_at: nil} = open | ended] = device |> alarms() |> Enum.reverse()
      assert length(ended) == episodes - 1

      # Back before the check ended it: the open one carries on.
      :ok = Alarms.raise_alarm(info, "PumpStalled", nil, ago(now, 5))
      assert [%Detection{id: id, ended_at: nil} = carried | _ended] = device |> alarms() |> Enum.reverse()
      assert id == open.id and Detection.raised?(carried)
      assert length(alarms(device)) == episodes

      # Back after it: the one the check ended reopens.
      :ok = Alarms.clear_alarm(info, "PumpStalled", ago(now, 4))
      assert {:ok, %{ended: 1}} = AlarmDetector.check(later(now, 20))
      :ok = Alarms.raise_alarm(info, "PumpStalled", "again", now)

      assert [%Detection{id: ^id, ended_at: nil, end_reason: nil} = reopened | _ended] =
               device |> alarms() |> Enum.reverse()

      assert Detection.raised?(reopened) and Detection.description(reopened) == "again"
      assert length(alarms(device)) == episodes
    end

    test "never stamps a raise later than now", %{device: device, info: info, now: now} do
      :ok = Alarms.raise_alarm(info, "Ahead", nil, later(now, 30))

      assert [%Detection{started_at: started_at}] = alarms(device)
      refute DateTime.after?(started_at, DateTime.utc_now())
    end
  end

  describe "check/1" do
    test "confirms one still raised once its minutes have passed", %{device: device, info: info, now: now} do
      :ok = Alarms.raise_alarm(info, "BatteryLow", nil, ago(now, 2))

      assert {:ok, %{confirmed: 0}} = AlarmDetector.check(now)
      assert {:ok, %{confirmed: 1}} = AlarmDetector.check(later(now, 10))

      assert [%Detection{stage: :confirmed} = detection] = alarms(device)
      assert detection.confirmed_at == later(now, 8)
    end

    test "ends one once its alarm has stayed clear, stamped when it was due", context do
      %{device: device, info: info, now: now} = context

      :ok = Alarms.raise_alarm(info, "BatteryLow", nil, ago(now, 3))
      :ok = Alarms.clear_alarm(info, "BatteryLow", ago(now, 2))

      assert {:ok, %{ended: 0}} = AlarmDetector.check(now)
      assert {:ok, %{ended: 1}} = AlarmDetector.check(later(now, 20))

      assert [%Detection{end_reason: :recovered} = detection] = alarms(device)
      assert detection.ended_at == later(now, 13)
      refute Detection.raised?(detection)
    end

    test "clears one whose alarm left device_alarms without telling it, and ends it after", context do
      %{device: device, info: info, now: now} = context
      :ok = Alarms.raise_alarm(info, "BatteryLow", nil, ago(now, 30))

      # As a node on an earlier release clears it.
      {1, _deleted} = Repo.delete_all(where(DeviceAlarm, device_id: ^device.id))

      assert {:ok, %{gone: 1, ended: 0}} = AlarmDetector.check(now)
      assert [%Detection{ended_at: nil} = detection] = alarms(device)
      refute Detection.raised?(detection)
      assert List.last(Detection.edges(detection)) == {now, :cleared}

      assert {:ok, %{gone: 0, ended: 0}} = AlarmDetector.check(later(now, 14))
      assert {:ok, %{ended: 1}} = AlarmDetector.check(later(now, 15))
    end

    test "confirms one that clears after its minutes but before the check reached it", context do
      %{device: device, info: info, now: now} = context
      {:ok, []} = AlarmDetector.record(info, [{"BatteryLow", nil, now}], [], now)
      assert [%Detection{stage: :suspected}] = alarms(device)

      cleared_at = DateTime.add(now, 10 * 60 + 30, :second)
      {:ok, []} = AlarmDetector.record(info, [], [{"BatteryLow", cleared_at}], cleared_at)

      assert [%Detection{stage: :confirmed} = detection] = alarms(device)
      assert detection.confirmed_at == later(now, 10)
      refute Detection.raised?(detection)
    end

    test "leaves one that clears before its minutes suspected", %{device: device, info: info, now: now} do
      {:ok, []} = AlarmDetector.record(info, [{"BatteryLow", nil, now}], [], now)
      {:ok, []} = AlarmDetector.record(info, [], [{"BatteryLow", later(now, 5)}], later(now, 5))

      assert [%Detection{stage: :suspected, confirmed_at: nil}] = alarms(device)
    end

    test "confirms one whose alarm went from device_alarms after its minutes", context do
      %{device: device, info: info, now: now} = context
      # Opened with no row in device_alarms, as if a node on an earlier
      # release had cleared it since.
      {:ok, []} = AlarmDetector.record(info, [{"BatteryLow", nil, now}], [], now)

      assert {:ok, %{gone: 1, confirmed: 1}} = AlarmDetector.check(later(now, 11))
      assert [%Detection{stage: :confirmed} = detection] = alarms(device)
      assert detection.confirmed_at == later(now, 10)
    end

    test "leaves an alarm raised on a device that went offline open", %{device: device, info: info, now: now} do
      :ok = Alarms.raise_alarm(info, "BatteryLow", nil, ago(now, 30))

      assert {:ok, %{ended: 0}} = AlarmDetector.check(later(now, 600))
      assert [%Detection{ended_at: nil, stage: :confirmed}] = alarms(device)
    end
  end

  describe "health status" do
    test "a confirmed alarm counts as its rule says", context do
      %{owner: owner, product: product, device: device, info: info, now: now} = context
      count_as(product, owner, [{"SoilProbe.SensorTimeout", :unhealthy}, {"SoilProbe.*", :warning}])

      :ok = Alarms.sync(info, %{"SoilProbe.BatteryLow" => nil}, ago(now, 20))

      assert %DeviceHealth{status: :warning, causes: [%{"kind" => "alarm", "key" => "SoilProbe.BatteryLow"}]} =
               Repo.get_by(DeviceHealth, device_id: device.id)

      :ok = Alarms.sync(info, %{"SoilProbe.BatteryLow" => nil, "SoilProbe.SensorTimeout" => nil}, ago(now, 20))

      assert %DeviceHealth{status: :unhealthy, causes: [_, _]} = Repo.get_by(DeviceHealth, device_id: device.id)
    end

    test "a suspected alarm and one no rule counts don't", context do
      %{owner: owner, product: product, device: device, info: info, now: now} = context
      count_as(product, owner, [{"BatteryLow", :unhealthy}])

      :ok = Alarms.raise_alarm(info, "BatteryLow", nil, now)
      :ok = Alarms.raise_alarm(info, "disk_almost_full", nil, ago(now, 60))

      assert Repo.get_by(DeviceHealth, device_id: device.id) == nil

      {:ok, _counts} = AlarmDetector.check(later(now, 10))

      assert %DeviceHealth{status: :unhealthy, causes: [%{"key" => "BatteryLow"}]} =
               Repo.get_by(DeviceHealth, device_id: device.id)
    end

    test "keeps counting through a gap, and stops when it ends", context do
      %{owner: owner, product: product, device: device, info: info, now: now} = context
      count_as(product, owner, [], :warning)

      :ok = Alarms.raise_alarm(info, "BatteryLow", nil, ago(now, 30))
      :ok = Alarms.clear_alarm(info, "BatteryLow", ago(now, 5))

      assert %DeviceHealth{status: :warning} = Repo.get_by(DeviceHealth, device_id: device.id)

      {:ok, %{ended: 1}} = AlarmDetector.check(later(now, 10))

      assert %DeviceHealth{status: :unknown, causes: []} = Repo.get_by(DeviceHealth, device_id: device.id)
    end
  end

  describe "dismissing" do
    test "ends the detection, not the alarm, and keeps the alarm quiet until it stays clear", context do
      %{owner: owner, org: org, product: product, device: device, info: info, now: now} = context
      count_as(product, owner, [{"BatteryLow", :warning}])

      :ok = Alarms.raise_alarm(info, "BatteryLow", nil, ago(now, 30))
      [detection] = alarms(device)

      assert {:ok, %Detection{end_reason: :dismissed}} =
               HealthDetections.dismiss(scope(owner, org), detection.id, :expected, "Swapping batteries")

      assert [%DeviceAlarm{alarm: "BatteryLow"}] = Repo.all(where(DeviceAlarm, device_id: ^device.id))
      assert %DeviceHealth{status: :unknown} = Repo.get_by(DeviceHealth, device_id: device.id)

      assert [entry] = Repo.all(where(AuditLog, resource_id: ^device.id, kind: :alarm_dismissed))
      assert entry.description =~ "dismissed the \"BatteryLow\" alarm on device #{device.identifier}"

      # Raised again while quiet: nothing new opens, and the dismissed row keeps
      # the edges.
      :ok = Alarms.clear_alarm(info, "BatteryLow", ago(now, 20))
      :ok = Alarms.raise_alarm(info, "BatteryLow", nil, ago(now, 10))
      assert [%Detection{end_reason: :dismissed, cleared_at: nil}] = alarms(device)

      :ok = Alarms.clear_alarm(info, "BatteryLow", ago(now, 5))
      assert {:ok, %{cleared: 0}} = AlarmDetector.check(now)
      assert {:ok, %{cleared: 1}} = AlarmDetector.check(later(now, 10))

      :ok = Alarms.raise_alarm(info, "BatteryLow", nil, later(now, 11))
      assert [%Detection{cleared_at: %DateTime{}}, %Detection{ended_at: nil}] = alarms(device)
    end

    test "a raise after the alarm has stayed clear, before the check, opens a new one", context do
      %{owner: owner, org: org, device: device, info: info, now: now} = context

      :ok = Alarms.raise_alarm(info, "BatteryLow", nil, ago(now, 60))
      [detection] = alarms(device)
      {:ok, _dismissed} = HealthDetections.dismiss(scope(owner, org), detection.id, :expected, nil)

      :ok = Alarms.clear_alarm(info, "BatteryLow", ago(now, 40))
      :ok = Alarms.raise_alarm(info, "BatteryLow", nil, ago(now, 10))

      assert [%Detection{end_reason: :dismissed} = quiet, %Detection{ended_at: nil} = open] = alarms(device)
      assert quiet.cleared_at == ago(now, 25)
      assert open.started_at == ago(now, 10)
    end
  end

  describe "the migration's backfill" do
    test "opens one for each alarm raised, up to a device's limit, with its description cut", context do
      %{device: device, now: now} = context
      max = AlarmDetector.max_names_per_device()
      long = String.duplicate("a", 1_200)

      rows =
        for index <- 1..(max + 1) do
          %{
            device_id: device.id,
            product_id: device.product_id,
            alarm: "Probe.#{index}",
            description: if(index == 1, do: long),
            raised_at: %{DateTime.add(ago(now, 200), index, :second) | microsecond: {0, 6}}
          }
        end

      {inserted, _rows} = Repo.insert_all(DeviceAlarm, rows)
      assert inserted == max + 1

      assert AddAlarmDetections.backfill(Repo) == max
      assert [first | _rest] = alarms(device)
      assert %Detection{key: "Probe.1", stage: :confirmed} = first
      assert String.length(Detection.description(first)) == 1_000
      refute Enum.any?(alarms(device), &(&1.key == "Probe.#{max + 1}"))
    end
  end

  # As many episodes of `name` as it opens in a day, one every half hour up
  # to half an hour ago, the latest still open and clear.
  defp come_back(info, name, now) do
    for minutes <- (AlarmDetector.max_episodes_per_day() * 30)..30//-30 do
      :ok = Alarms.raise_alarm(info, name, nil, ago(now, minutes))
      :ok = Alarms.clear_alarm(info, name, ago(now, minutes - 1))
    end
  end

  describe "moving a device" do
    test "tells the new product about the alarms past its limit", context do
      %{owner: owner, org: org, product: product, device: device, info: info} = context
      new_product = Fixtures.product_fixture(owner, org, %{name: "Elsewhere"})
      max = AlarmDetector.max_names_per_device()

      capture_log(fn -> :ok = Alarms.sync(info, Map.new(1..(max + 1), &{"Probe.#{&1}", nil})) end)
      assert [_told] = limit_notifications(product.id)

      capture_log(fn -> {:ok, _moved} = Devices.move(device, new_product, owner) end)

      assert [%Notification{metadata: %{"identifier" => identifier, "max_names" => ^max}}] =
               limit_notifications(new_product.id)

      assert identifier == device.identifier
    end

    test "ends its alarms there and opens them in the new product", context do
      %{owner: owner, org: org, device: device, info: info, now: now} = context
      new_product = Fixtures.product_fixture(owner, org, %{name: "Elsewhere"})

      :ok = Alarms.raise_alarm(info, "BatteryLow", "3.1 V", ago(now, 30))

      {:ok, _moved} = Devices.move(device, new_product, owner)

      assert [moved, reopened] = alarms(device)
      assert moved.end_reason == :moved
      assert reopened.product_id == new_product.id and reopened.ended_at == nil
      assert Detection.description(reopened) == "3.1 V"
      assert [%DeviceAlarm{product_id: product_id}] = Repo.all(where(DeviceAlarm, device_id: ^device.id))
      assert product_id == new_product.id
    end

    test "reopens every alarm, however many the device opened today", context do
      %{owner: owner, org: org, device: device, info: info} = context
      new_product = Fixtures.product_fixture(owner, org, %{name: "Elsewhere"})
      max = AlarmDetector.max_names_per_device()
      :ok = Alarms.sync(info, Map.new(1..max, &{"Probe.#{&1}", nil}))

      {:ok, _moved} = Devices.move(device, new_product, owner)

      assert device |> alarms() |> Enum.count(&(&1.product_id == new_product.id and is_nil(&1.ended_at))) == max
    end

    test "an alarm past its episodes for the day opens one in the new product, leaving the old one there", context do
      %{owner: owner, org: org, product: product, device: device, info: info, now: now} = context
      new_product = Fixtures.product_fixture(owner, org, %{name: "Elsewhere"})

      come_back(info, "PumpStalled", now)
      assert {:ok, %{ended: 1}} = AlarmDetector.check(now)
      assert [%Detection{end_reason: :recovered} = left | _ended] = device |> alarms() |> Enum.reverse()

      {:ok, _moved} = Devices.move(device, new_product, owner)
      :ok = Alarms.raise_alarm(%{info | product_id: new_product.id}, "PumpStalled", nil, now)

      assert [%Detection{} = opened, %Detection{id: id} = kept | _ended] = device |> alarms() |> Enum.reverse()
      assert opened.product_id == new_product.id and opened.ended_at == nil and Detection.raised?(opened)
      assert id == left.id and kept.product_id == product.id and kept.end_reason == :recovered
      assert length(alarms(device)) == AlarmDetector.max_episodes_per_day() + 1
    end
  end

  describe "ignoring" do
    test "an alarm the product ignores opens nothing, and leaves room for other names", context do
      %{device: device, info: info, now: now} = context
      max = AlarmDetector.max_names_per_device()

      :ok = Alarms.raise_alarm(info, "Elixir.NervesHubLink.UpdateInProgress", nil, ago(now, 30))
      assert alarms(device) == []

      assert [%DeviceAlarm{alarm: "NervesHubLink.UpdateInProgress"}] =
               Repo.all(where(DeviceAlarm, device_id: ^device.id))

      names = 1..max |> Map.new(&{"Probe.#{&1}", nil}) |> Map.put("NervesHubLink.UpdateInProgress", nil)
      refute capture_log(fn -> :ok = Alarms.sync(info, names) end) =~ "not opening"
      assert length(alarms(device)) == max
      assert limit_notifications(device.product_id) == []
    end

    test "a clear of a name ignored since its detection opened ends it, and its status with it", context do
      %{owner: owner, product: product, device: device, info: info, now: now} = context
      count_as(product, owner, [{"BatteryLow", :warning}])

      :ok = Alarms.raise_alarm(info, "BatteryLow", nil, ago(now, 30))
      assert %DeviceHealth{status: :warning} = Repo.get_by(DeviceHealth, device_id: device.id)

      change_rules(product, [{"BatteryLow", :ignore}])
      :ok = Alarms.clear_alarm(info, "BatteryLow", ago(now, 1))

      assert [%Detection{end_reason: :switched_off, ended_at: %DateTime{}}] = alarms(device)
      assert %DeviceHealth{status: :unknown, causes: []} = Repo.get_by(DeviceHealth, device_id: device.id)
    end

    test "the check ends the open ones of an ignored name and clears the dismissed ones", context do
      %{owner: owner, org: org, product: product, device: device, info: info, now: now} = context
      count_as(product, owner, [{"NervesHubLink.UpdateInProgress", :warning}, {"disk_full", :none}])

      :ok = Alarms.raise_alarm(info, "NervesHubLink.UpdateInProgress", nil, ago(now, 30))
      :ok = Alarms.raise_alarm(info, "disk_full", nil, ago(now, 30))
      [_updating, disk_full] = alarms(device)
      {:ok, _dismissed} = HealthDetections.dismiss(scope(owner, org), disk_full.id, :expected, nil)
      assert %DeviceHealth{status: :warning} = Repo.get_by(DeviceHealth, device_id: device.id)

      # A node on an earlier release opened them, or the save came after.
      change_rules(product, [{"disk_full", :ignore}])

      assert {:ok, %{ignored: 2, cleared: 0, gone: 0}} = AlarmDetector.check(now)

      assert [
               %Detection{end_reason: :switched_off, ended_at: ^now},
               %Detection{end_reason: :dismissed, cleared_at: ^now}
             ] =
               alarms(device)

      assert %DeviceHealth{status: :unknown} = Repo.get_by(DeviceHealth, device_id: device.id)
      assert {:ok, %{ignored: 0}} = AlarmDetector.check(later(now, 1))
    end

    test "saving rules that ignore a name ends its open detections and clears the dismissed ones", context do
      %{owner: owner, org: org, product: product, device: device, info: info, now: now} = context
      product = count_as(product, owner, [{"BatteryLow", :warning}])

      :ok = Alarms.raise_alarm(info, "BatteryLow", nil, ago(now, 30))
      :ok = Alarms.raise_alarm(info, "disk_full", nil, ago(now, 30))
      [_battery, disk_full] = alarms(device)
      {:ok, _dismissed} = HealthDetections.dismiss(scope(owner, org), disk_full.id, :expected, nil)

      count_as(product, owner, [{"BatteryLow", :ignore}, {"disk_*", :ignore}])

      assert [%Detection{end_reason: :switched_off}, %Detection{end_reason: :dismissed, cleared_at: %DateTime{}}] =
               alarms(device)

      assert %DeviceHealth{status: :unknown} = Repo.get_by(DeviceHealth, device_id: device.id)
      assert_enqueued(worker: OpenAlarmDetections, args: %{product_id: product.id})

      # Raised again, nothing opens.
      :ok = Alarms.raise_alarm(info, "disk_full", nil, now)
      assert length(alarms(device)) == 2
    end

    test "no longer ignoring a name opens one for each device with it raised, from when it was raised", context do
      %{owner: owner, product: product, device: device, info: info, now: now} = context
      product = count_as(product, owner, [{"BatteryLow", :ignore}], :warning)

      :ok = Alarms.raise_alarm(info, "BatteryLow", "3.1 V", ago(now, 30))
      :ok = Alarms.raise_alarm(info, "NervesHubLink.UpdateInProgress", nil, ago(now, 30))
      assert alarms(device) == []

      count_as(product, owner, [], :warning)
      assert_enqueued(worker: OpenAlarmDetections, args: %{product_id: product.id})
      assert :ok = perform_job(OpenAlarmDetections, %{product_id: product.id})

      assert [%Detection{key: "BatteryLow", stage: :confirmed, ended_at: nil} = opened] = alarms(device)
      assert opened.started_at == ago(now, 30)
      assert opened.confirmed_at == ago(now, 20)
      assert Detection.description(opened) == "3.1 V"
      assert %DeviceHealth{status: :warning} = Repo.get_by(DeviceHealth, device_id: device.id)

      # Run again, it finds nothing left to open.
      assert {:ok, 0} = AlarmDetector.open_raised(product.id)
    end

    test "a move opens nothing in the new product for an alarm it ignores", context do
      %{owner: owner, org: org, device: device, info: info} = context
      new_product = Fixtures.product_fixture(owner, org, %{name: "Elsewhere"})
      :ok = Alarms.sync(info, %{"BatteryLow" => nil, "NervesHubLink.UpdateInProgress" => nil})

      {:ok, _moved} = Devices.move(device, new_product, owner)

      assert [%Detection{product_id: product_id, key: "BatteryLow"}] = Enum.filter(alarms(device), &is_nil(&1.ended_at))
      assert product_id == new_product.id
    end
  end
end
