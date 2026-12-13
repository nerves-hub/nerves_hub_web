migration = Path.expand("../../../priv/repo/migrations/20261213193512_add_threshold_detections.exs", __DIR__)

# `mix test` runs pending migrations first, which may have loaded it already.
Code.ensure_loaded?(NervesHub.Repo.Migrations.AddThresholdDetections) || Code.require_file(migration)

defmodule NervesHub.HealthDetections.ThresholdDetectorTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts.Scope
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Devices.Health
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.ThresholdDetector
  alias NervesHub.Repo.Migrations.AddThresholdDetections

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    owner = Fixtures.user_fixture()
    org = Fixtures.org_fixture(owner)
    product = Fixtures.product_fixture(owner, org)
    org_key = Fixtures.org_key_fixture(org, owner, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)

    %{
      owner: owner,
      org: org,
      product: product,
      firmware: firmware,
      device: device,
      info: info(device),
      now: DateTime.truncate(DateTime.utc_now(), :second)
    }
  end

  defp info(device), do: %{device_id: device.id, product_id: device.product_id, org_id: device.org_id}

  defp breach(level, warning \\ 80.0, alert \\ 90.0),
    do: %{level: level, direction: :up, warning: warning, alert: alert}

  defp judge(info, judged, at) do
    changes = ThresholdDetector.changes(info, judged)
    :ok = ThresholdDetector.write(info, changes, at)
    changes
  end

  defp open(device) do
    Detection
    |> where([f], f.device_id == ^device.id and f.kind == :threshold and is_nil(f.ended_at))
    |> order_by([f], f.key)
    |> Repo.all()
  end

  describe "changes/2 and write/3" do
    test "open one for each metric over a threshold, confirmed at its level", %{info: info, device: device, now: now} do
      judge(info, %{"cpu_usage_percent" => breach(:warning), "mem_used_percent" => :healthy, "fps" => :unknown}, now)

      assert [detection] = open(device)

      assert %Detection{
               key: "cpu_usage_percent",
               detector: "threshold",
               direction: :up,
               stage: :confirmed,
               level: :warning,
               started_at: ^now,
               confirmed_at: ^now,
               metadata: %{"warning" => 80.0, "alert" => 90.0}
             } = detection

      assert Detection.levels(detection) == [{now, :warning}]
    end

    test "change nothing for the same verdict", %{info: info, now: now} do
      judged = %{"cpu_usage_percent" => breach(:warning), "mem_used_percent" => :healthy}
      judge(info, judged, now)

      assert ThresholdDetector.changes(info, judged) == []
    end

    test "move a level on the same row, and keep each change", %{info: info, device: device, now: now} do
      judge(info, %{"cpu_usage_percent" => breach(:warning)}, now)
      judge(info, %{"cpu_usage_percent" => breach(:unhealthy)}, DateTime.add(now, 60))
      judge(info, %{"cpu_usage_percent" => breach(:warning)}, DateTime.add(now, 120))

      assert [%Detection{level: :warning, started_at: ^now} = detection] = open(device)
      assert detection.latest_at == DateTime.add(now, 120)

      assert Detection.levels(detection) == [
               {now, :warning},
               {DateTime.add(now, 60), :unhealthy},
               {DateTime.add(now, 120), :warning}
             ]
    end

    test "take new thresholds without a new level", %{info: info, device: device, now: now} do
      judge(info, %{"cpu_usage_percent" => breach(:warning)}, now)
      judge(info, %{"cpu_usage_percent" => breach(:warning, 70.0, 85.0)}, DateTime.add(now, 60))

      assert [%Detection{metadata: %{"warning" => 70.0, "alert" => 85.0}} = detection] = open(device)
      assert Detection.levels(detection) == [{now, :warning}]
    end

    test "keep the last 100 level changes", %{info: info, device: device, now: now} do
      for minute <- 0..104 do
        level = if rem(minute, 2) == 0, do: :warning, else: :unhealthy
        judge(info, %{"cpu_usage_percent" => breach(level)}, DateTime.add(now, minute * 60))
      end

      assert [detection] = open(device)
      levels = Detection.levels(detection)
      assert length(levels) == 100
      assert List.last(levels) == {DateTime.add(now, 104 * 60), :warning}
    end

    test "end one back under, without readings, or out of the profile", %{info: info, device: device, now: now} do
      judge(
        info,
        %{"cpu_usage_percent" => breach(:warning), "fps" => breach(:unhealthy), "load_15min" => breach(:warning)},
        now
      )

      later = DateTime.add(now, 60)
      judge(info, %{"cpu_usage_percent" => :healthy, "fps" => :unknown}, later)

      assert open(device) == []

      ended =
        Detection
        |> where(device_id: ^device.id)
        |> Repo.all()
        |> Map.new(&{&1.key, {&1.end_reason, &1.ended_at, &1.level}})

      assert ended == %{
               "cpu_usage_percent" => {:recovered, later, :warning},
               "fps" => {:offline, later, :unhealthy},
               "load_15min" => {:switched_off, later, :warning}
             }

      # Over again is a new detection.
      judge(info, %{"cpu_usage_percent" => breach(:warning)}, DateTime.add(now, 120))
      assert [%Detection{key: "cpu_usage_percent"} = reopened] = open(device)
      assert reopened.started_at == DateTime.add(now, 120)
    end

    test "end one left open in another product as moved, and open it here", context do
      %{owner: owner, org: org, device: device, info: info, now: now} = context
      other = Fixtures.product_fixture(owner, org, %{name: "Other"})
      judge(%{info | product_id: other.id}, %{"cpu_usage_percent" => breach(:warning)}, now)

      judge(info, %{"cpu_usage_percent" => breach(:warning)}, DateTime.add(now, 60))

      assert [%Detection{product_id: product_id}] = open(device)
      assert product_id == info.product_id
      assert Repo.get_by!(Detection, product_id: other.id).end_reason == :moved
    end
  end

  describe "beside flapping connections" do
    test "a move ends them", %{owner: owner, org: org, device: device, info: info, now: now} do
      judge(info, %{"cpu_usage_percent" => breach(:warning)}, now)

      {:ok, 1} = HealthDetections.end_for_move(device, Fixtures.product_fixture(owner, org, %{name: "Other"}))

      assert open(device) == []
    end

    test "aren't listed or counted as flapping connections", context do
      %{owner: owner, org: org, product: product, device: device, info: info, now: now} = context
      judge(info, %{"cpu_usage_percent" => breach(:warning)}, now)
      scope = owner |> Repo.reload!() |> Scope.for_user() |> Scope.put_org(org)

      assert HealthDetections.open_count(scope, product) == 0
      assert HealthDetections.list_open(scope, product, nil) == []
      assert HealthDetections.open_device_ids(scope, product) == MapSet.new()
      assert [_open] = open(device)
    end
  end

  describe "compare/0" do
    defp save_health(device, status, reasons) do
      {:ok, _saved} =
        Health.save_device_health(%{"device_id" => device.id, "status" => status, "status_reasons" => reasons})
    end

    defp reasons(warning, unhealthy \\ %{}), do: %{warning: warning, unhealthy: unhealthy}

    test "counts each device's stored status beside its detections, leaving Disconnects out", context do
      %{org: org, product: product, firmware: firmware, device: same, now: now} = context
      device = fn -> Fixtures.device_fixture(org, product, firmware) end

      # Over the same threshold in both.
      save_health(same, :warning, reasons(%{"cpu_usage_percent" => %{value: 100}}))
      judge(info(same), %{"cpu_usage_percent" => breach(:warning)}, now)

      # Raised by Disconnects alone: healthy once it's gone, and no detection.
      disconnects = device.()
      save_health(disconnects, :unhealthy, reasons(%{}, %{"disconnects" => %{value: 6}}))

      # Raised by Disconnects from warning, which a metric with a detection gives.
      both = device.()
      save_health(both, :unhealthy, reasons(%{"mem_used_percent" => %{value: 80}}, %{"disconnects" => %{value: 6}}))
      judge(info(both), %{"mem_used_percent" => breach(:warning)}, now)

      # Over a threshold with no detection.
      missing = device.()
      save_health(missing, :warning, reasons(%{"cpu_usage_percent" => %{value: 100}}))

      # A detection on a healthy device.
      extra = device.()
      save_health(extra, :healthy, nil)
      judge(info(extra), %{"fps" => breach(:unhealthy)}, now)

      # Healthy with nothing open isn't counted.
      save_health(device.(), :healthy, nil)

      assert %{total: total, products: [row], examples: examples} = ThresholdDetector.compare()

      assert total == %{not_healthy: 4, same: 3, different: 2, disconnects: 2}
      assert %{product_id: product_id, product_name: product_name, org_name: org_name, counts: ^total} = row
      assert {product_id, product_name, org_name} == {product.id, product.name, org.name}

      assert Enum.sort_by(examples, & &1.device_id) == [
               %{
                 device_id: missing.id,
                 identifier: missing.identifier,
                 product_name: product.name,
                 org_name: org.name,
                 status: :warning,
                 stored: :warning,
                 detected: nil,
                 keys: []
               },
               %{
                 device_id: extra.id,
                 identifier: extra.identifier,
                 product_name: product.name,
                 org_name: org.name,
                 status: nil,
                 stored: nil,
                 detected: :unhealthy,
                 keys: ["fps"]
               }
             ]
    end

    test "is empty with nothing to compare" do
      assert ThresholdDetector.compare() == %{
               total: %{not_healthy: 0, same: 0, different: 0, disconnects: 0},
               products: [],
               examples: []
             }
    end
  end

  describe "the migration's backfill" do
    test "opens one for each threshold a stored status names, but not Disconnects", context do
      %{org: org, product: product, firmware: firmware, device: device} = context

      {:ok, _saved} =
        Health.save_device_health(%{
          "device_id" => device.id,
          "status" => :unhealthy,
          "status_reasons" => %{
            warning: %{"cpu_usage_percent" => %{value: 100, operator: :gte}},
            unhealthy: %{"fps" => %{value: 100, operator: :lte}, "disconnects" => %{value: 6}}
          }
        })

      healthy = Fixtures.device_fixture(org, product, firmware)
      {:ok, _saved} = Health.save_device_health(%{"device_id" => healthy.id, "status" => :healthy})

      assert AddThresholdDetections.backfill(Repo) == 2

      saved_at = Repo.get_by!(DeviceHealth, device_id: device.id).updated_at
      started_at = DateTime.truncate(saved_at, :second)

      assert [cpu, fps] = open(device)
      assert %Detection{key: "cpu_usage_percent", level: :warning, direction: :up, stage: :confirmed} = cpu
      assert %Detection{key: "fps", level: :unhealthy, direction: :down, detector: "threshold"} = fps
      assert cpu.started_at == started_at
      assert Detection.levels(fps) == [{started_at, :unhealthy}]
      assert open(healthy) == []

      # Run again, it opens nothing beside what's open.
      assert AddThresholdDetections.backfill(Repo) == 0
    end
  end
end
