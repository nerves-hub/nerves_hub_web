defmodule NervesHub.HealthDetections.OverviewTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Scope
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.AlarmRule
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.HealthStatusSettings
  alias NervesHub.HealthDetections.Overview
  alias NervesHub.HealthDetections.Status

  @moduletag :tmp_dir

  @kinds [:threshold, :flapping, :anomaly, :outlier]

  # Four devices: one Unhealthy from a threshold, one Warning from a
  # flapping connection, one Healthy with a flapping connection not
  # confirmed yet, and one that never reported.
  setup %{tmp_dir: tmp_dir} do
    owner = Fixtures.user_fixture()
    org = Fixtures.org_fixture(owner)
    product = Fixtures.product_fixture(owner, org)
    org_key = Fixtures.org_key_fixture(org, owner, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

    [hot, flapping, quiet, silent] =
      for name <- ~w(hot flapping quiet silent) do
        Fixtures.device_fixture(org, product, firmware, %{identifier: "#{name}-#{System.unique_integer([:positive])}"})
      end

    over = threshold(hot, "cpu_usage_percent", :unhealthy)
    confirmed = Fixtures.flapping_detection_fixture(flapping)
    Status.update([hot.id, flapping.id])

    {:ok, _} = Fixtures.device_health_fixture(%{"device_id" => quiet.id, "status" => :healthy, "status_reasons" => %{}})
    suspected = Fixtures.flapping_detection_fixture(quiet, %{stage: :suspected, confirmed_at: nil})

    silent |> Ecto.Changeset.change(status: :registered) |> Repo.update!()

    %{
      owner: owner,
      org: org,
      product: product,
      hot: hot,
      flapping: flapping,
      quiet: quiet,
      silent: silent,
      over: over,
      confirmed: confirmed,
      suspected: suspected,
      scope: scope(owner, org, product)
    }
  end

  defp scope(user, org, product),
    do: user |> Repo.reload!() |> Scope.for_user() |> Scope.put_org(org) |> Map.put(:product, product)

  defp threshold(device, key, level, attrs \\ %{}) do
    Fixtures.flapping_detection_fixture(
      device,
      Map.merge(
        %{
          kind: :threshold,
          key: key,
          detector: "threshold",
          level: level,
          metadata: %{"warning" => 80.0, "alert" => 90.0}
        },
        attrs
      )
    )
  end

  describe "counts/3" do
    test "puts each device under one status, and says what drives the ones that aren't healthy", context do
      assert Overview.counts(context.scope, context.product, @kinds) == %{
               total: 4,
               unhealthy: 1,
               warning: 1,
               healthy: 1,
               unknown: 1,
               registered: 1,
               drivers: %{unhealthy: %{threshold: 1}, warning: %{flapping: 1}},
               quiet: 1
             }
    end

    test "counts a healthy device's open detection only for the kinds the member may see", context do
      assert %{quiet: 0} = Overview.counts(context.scope, context.product, [:threshold])
    end

    test "leaves out a deleted device", %{scope: scope, product: product, silent: silent} do
      silent |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()

      assert %{total: 3, unknown: 0, registered: 0} = Overview.counts(scope, product, @kinds)
    end

    test "counts only the devices a tag-limited member sees", context do
      %{org: org, product: product, hot: hot} = context
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      limited = Fixtures.user_fixture()
      {:ok, _} = Accounts.add_org_user(org, limited, %{org_role_id: role.id})
      hot |> Device.changeset(%{tags: ["support"]}) |> Repo.update!()

      assert %{total: 1, unhealthy: 1, warning: 0, healthy: 0, unknown: 0, drivers: %{warning: %{}}} =
               Overview.counts(scope(limited, org, product), product, @kinds)
    end
  end

  describe "drivers/3" do
    test "lists each kind and metric open, the most devices counted first, then the most not counted", context do
      assert [
               %{
                 kind: :flapping,
                 key: "connection",
                 thresholds: nil,
                 unhealthy: 0,
                 warning: 1,
                 suspected: 1,
                 not_counted: 1
               },
               %{
                 kind: :threshold,
                 key: "cpu_usage_percent",
                 direction: :up,
                 thresholds: {80, 90},
                 unhealthy: 1,
                 warning: 0,
                 suspected: 0,
                 not_counted: 0
               }
             ] = Overview.drivers(context.scope, context.product, @kinds)

      threshold(context.quiet, "cpu_usage_percent", :warning)
      Status.update([context.quiet.id])

      assert [%{kind: :threshold, unhealthy: 1, warning: 1}, %{kind: :flapping}] =
               Overview.drivers(context.scope, context.product, @kinds)
    end

    test "says thresholds differ when health profiles judge a metric differently", context do
      threshold(context.flapping, "cpu_usage_percent", :warning, %{metadata: %{"warning" => 70.0, "alert" => 95.0}})

      assert %{thresholds: :mixed} =
               context.scope
               |> Overview.drivers(context.product, @kinds)
               |> Enum.find(&(&1.kind == :threshold))
    end

    test "counts every open one of a kind that counts for nothing as not counted", context do
      {:ok, product} =
        HealthDetections.save_health_status(context.product, %{"flapping" => "none"}, context.owner)

      # Saving queues each device's status to be worked out again.
      Status.update([context.flapping.id])

      assert %{kind: :flapping, unhealthy: 0, warning: 0, suspected: 0, not_counted: 2} =
               context.scope
               |> Overview.drivers(product, @kinds)
               |> Enum.find(&(&1.kind == :flapping))
    end

    test "counts every open outlier as not counted while the product's anomalies are off", context do
      {:ok, product} =
        HealthDetections.save_health_status(context.product, %{"outlier" => "warning"}, context.owner)

      Fixtures.flapping_detection_fixture(context.quiet, %{
        kind: :outlier,
        detector: "outliers",
        key: "cpu_usage_percent"
      })

      assert %{kind: :outlier, warning: 0, suspected: 0, not_counted: 1} =
               context.scope
               |> Overview.drivers(product, @kinds)
               |> Enum.find(&(&1.kind == :outlier))
    end

    test "leaves out the kinds the member may not see", context do
      assert [%{kind: :threshold}] = Overview.drivers(context.scope, context.product, [:threshold])
    end

    test "lists each alarm that counts by its name, and rolls up those that don't", context do
      {:ok, product} =
        HealthDetections.save_alarms(
          context.product,
          %{confirm_minutes: 0, rules: [%{pattern: "Probe.*", counts_as: :unhealthy}]},
          context.owner
        )

      Fixtures.device_alarms_fixture(context.quiet, %{"Probe.Timeout" => "no answer", "disk_full" => "/data"})
      Fixtures.device_alarms_fixture(context.flapping, %{"Probe.Timeout" => "no answer", "mem_high" => "92%"})
      Fixtures.device_alarms_fixture(context.hot, %{"disk_full" => "/data"})

      drivers = Overview.drivers(context.scope, product, [:alarm])

      assert [
               %{
                 kind: :alarm,
                 key: "Probe.Timeout",
                 names: ["Probe.Timeout"],
                 rule: %AlarmRule{pattern: "Probe.*"},
                 unhealthy: 2,
                 warning: 0,
                 not_counted: 0
               },
               %{kind: :alarm, key: nil, names: ["disk_full", "mem_high"], rule: nil, unhealthy: 0, not_counted: 3}
             ] = drivers

      assert %{drivers: %{unhealthy: %{alarm: 2}}} = Overview.counts(context.scope, product, @kinds ++ [:alarm])
    end
  end

  describe "longest/3" do
    test "lists Unhealthy then Warning, each with what else is open", context do
      %{scope: scope, product: product, hot: hot, flapping: flapping} = context
      extra = Fixtures.flapping_detection_fixture(hot, %{key: "other", stage: :suspected, confirmed_at: nil})

      assert [
               %{device: %Device{id: hot_id}, also_open: [%{id: extra_id}]},
               %{device: %Device{id: flapping_id}, also_open: []}
             ] = Overview.longest(scope, product, @kinds)

      assert {hot_id, flapping_id, extra_id} == {hot.id, flapping.id, extra.id}
    end

    test "puts the one at its status longest first", context do
      %{scope: scope, product: product, flapping: flapping, quiet: quiet} = context
      Fixtures.flapping_detection_fixture(quiet, %{key: "other"})
      Status.update([quiet.id])

      Repo.update_all(
        from(h in DeviceHealth, where: h.device_id == ^quiet.id),
        set: [status_since: DateTime.add(DateTime.utc_now(), -1, :day)]
      )

      assert [_hot, %{device: %{id: first}}, %{device: %{id: second}}] = Overview.longest(scope, product, @kinds)
      assert {first, second} == {quiet.id, flapping.id}
    end
  end

  describe "counts_as/3" do
    test "is what an alarm's rule says, and nothing for the alarms rolled into one" do
      settings = %HealthStatusSettings{
        alarms: %AlarmSettings{default: :warning, rules: [%AlarmRule{pattern: "Probe.*", counts_as: :unhealthy}]}
      }

      assert Overview.counts_as(settings, :alarm, "Probe.Timeout") == :unhealthy
      assert Overview.counts_as(settings, :alarm, "disk_full") == :warning
      assert Overview.counts_as(settings, :alarm, nil) == :none
      assert Overview.counts_as(%HealthStatusSettings{}, :alarm, "disk_full") == :none
      assert Overview.counts_as(settings, :flapping, nil) == :warning
    end
  end

  describe "counts_as/2" do
    test "is a threshold's levels, or what a kind counts as once confirmed" do
      settings = %HealthStatusSettings{}

      assert Overview.counts_as(settings, :threshold) == [:warning, :unhealthy]
      assert Overview.counts_as(%{settings | threshold_alert: :warning}, :threshold) == [:warning]
      assert Overview.counts_as(settings, :flapping) == :warning
      assert Overview.counts_as(settings, :anomaly) == :none
    end
  end
end
