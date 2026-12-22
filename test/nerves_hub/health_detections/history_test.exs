defmodule NervesHub.HealthDetections.HistoryTest do
  # Not async: statuses are read from the AnalyticsRepo (ClickHouse).
  use NervesHub.DataCase, async: false

  import Ecto.Query, only: [where: 2]

  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections.History
  alias NervesHub.ManagedDeployments.DeploymentRelease

  @moduletag :tmp_dir

  # Midday, so each day's bounds are well clear of the rows below. Yesterday's
  # rather than a fixed day's: ClickHouse keeps health history for 90 days, and
  # can drop an older row as it's written.
  @now Date.utc_today() |> Date.add(-1) |> DateTime.new!(~T[12:00:00.000000])

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

    devices =
      for _ <- 1..3, do: Fixtures.device_fixture(org, product, firmware)

    %{user: user, org: org, org_key: org_key, product: product, firmware: firmware, devices: devices}
  end

  # Counting back from the day of `@now`.
  defp day(days_ago), do: @now |> DateTime.to_date() |> Date.add(-days_ago)
  defp at(days_ago, hour), do: DateTime.new!(day(days_ago), Time.new!(hour, 0, 0, {0, 6}))

  describe "statuses/4" do
    test "counts each device at its worst each day, and over the period", %{product: product, devices: [a, b, _c]} do
      Fixtures.health_history_fixture([
        # Warning from before the period, Unhealthy for a day, then healthy again.
        {a, "warning", at(7, 12)},
        {a, "unhealthy", at(5, 6)},
        {a, "healthy", at(4, 6)},
        # Warning since yesterday morning.
        {b, "warning", at(1, 10)}
      ])

      assert {:ok, statuses} = History.statuses(product, 7, "Etc/UTC", @now)

      assert Enum.map(statuses.days, &{&1.date, &1.unhealthy, &1.warning}) == [
               {day(6), 0, 1},
               {day(5), 1, 0},
               {day(4), 1, 0},
               {day(3), 0, 0},
               {day(2), 0, 0},
               {day(1), 0, 1},
               {day(0), 0, 1}
             ]

      assert %{unhealthy: 1, warning: 1} = statuses

      # From leaving healthy seven days ago to healthy again four days ago.
      assert statuses.median_seconds == DateTime.diff(at(4, 6), at(7, 12))
    end

    test "counts a device held Unhealthy or Warning since before the history's 90 days", context do
      %{product: product, devices: [a, b, _c]} = context

      # Nothing is left in the history for either.
      {:ok, _} = Fixtures.device_health_fixture(%{"device_id" => a.id, "status" => :warning, "status_reasons" => %{}})
      {:ok, _} = Fixtures.device_health_fixture(%{"device_id" => b.id, "status" => :healthy, "status_reasons" => %{}})

      assert {:ok, statuses} = History.statuses(product, 7, "Etc/UTC", @now)
      assert Enum.map(statuses.days, &{&1.unhealthy, &1.warning}) == List.duplicate({0, 1}, 7)
      assert %{unhealthy: 0, warning: 1} = statuses
    end

    test "goes by the history for a device that has any", %{product: product, devices: [a | _devices]} do
      {:ok, _} = Fixtures.device_health_fixture(%{"device_id" => a.id, "status" => :unhealthy, "status_reasons" => %{}})
      Fixtures.health_history_fixture([{a, "unhealthy", at(1, 10)}])

      assert {:ok, statuses} = History.statuses(product, 7, "Etc/UTC", @now)
      assert Enum.map(statuses.days, & &1.unhealthy) == [0, 0, 0, 0, 0, 1, 1]
    end

    test "puts a day in the member's time zone", %{product: product, devices: [a | _devices]} do
      # 11pm three days ago in UTC is around midday two days ago in Auckland.
      Fixtures.health_history_fixture([{a, "unhealthy", at(3, 23)}, {a, "healthy", at(2, 1)}])

      assert {:ok, %{days: days}} = History.statuses(product, 7, "Pacific/Auckland", @now)

      assert for(%{unhealthy: 1} = day <- days, do: {day.date, day.unhealthy}) == [{day(2), 1}]
    end

    test "has no median without a device back to healthy", %{product: product, devices: [a | _devices]} do
      Fixtures.health_history_fixture([{a, "warning", at(1, 10)}])

      assert {:ok, %{median_seconds: nil}} = History.statuses(product, 7, "Etc/UTC", @now)
    end

    test "says so where analytics is off", %{product: product} do
      Application.put_env(:nerves_hub, :analytics_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :analytics_enabled, true) end)

      assert History.statuses(product, 7, "Etc/UTC", @now) == {:error, :analytics_off}
      assert History.changes(product, DateTime.add(@now, -1, :day), @now) == {:error, :analytics_off}
    end
  end

  describe "changes/3" do
    test "is how many became each status, less those that stopped", %{product: product, devices: [a, b, c]} do
      Fixtures.health_history_fixture([
        {a, "unhealthy", at(0, 8)},
        {b, "warning", at(2, 0)},
        {b, "healthy", at(0, 9)},
        # Before the day began, so no change within it.
        {c, "warning", at(1, 10)}
      ])

      assert History.changes(product, DateTime.add(@now, -1, :day), @now) == {:ok, %{unhealthy: 1, warning: -1}}
    end
  end

  describe "detections/5" do
    setup %{devices: [a, b, c]} do
      now = DateTime.utc_now(:second)
      ago = &DateTime.add(now, -&1, :day)

      threshold = fn device, attrs ->
        Fixtures.flapping_detection_fixture(
          device,
          Map.merge(%{kind: :threshold, key: "cpu_usage_percent", detector: "threshold", level: :warning}, attrs)
        )
      end

      # Opened two days ago, still open, once Unhealthy.
      threshold.(a, %{started_at: ago.(2), metadata: %{"levels" => [[0, "warning"], [1, "unhealthy"]]}})
      # Opened before the period, dismissed in it as an expected change.
      threshold.(b, %{
        key: "mem_used_percent",
        started_at: ago.(10),
        ended_at: ago.(1),
        end_reason: :dismissed,
        feedback: :expected
      })

      # A flapping connection on cellular that recovered, and one not
      # confirmed yet, which made nothing worse.
      Fixtures.flapping_detection_fixture(c, %{
        started_at: ago.(1),
        ended_at: now,
        end_reason: :recovered,
        metadata: %{"interface" => "cellular"}
      })

      Fixtures.flapping_detection_fixture(a, %{started_at: ago.(1), stage: :suspected, confirmed_at: nil})

      %{now: now}
    end

    test "counts what each detector opened, ended and made worse", %{product: product, now: now} do
      assert %{threshold: threshold, flapping: flapping} =
               History.detections(product, [:threshold, :flapping], 7, "Etc/UTC", now)

      assert %{
               opened: 1,
               opened_before: 1,
               still_open: 1,
               ended: 1,
               dismissed: 1,
               expected: 1,
               made: %{unhealthy: 1, warning: 1},
               top: nil
             } = threshold

      assert %{opened: 2, opened_before: 0, still_open: 1, ended: 1, dismissed: 0, made: %{unhealthy: 0, warning: 1}} =
               flapping

      assert flapping.top == "cellular"
      assert length(flapping.per_day) == 7
      assert Enum.sum(flapping.per_day) == 2
      assert Enum.sum(threshold.dismissed_per_day) == 1
    end

    test "counts a kind that counts for nothing as making nothing worse", %{product: product, user: user, now: now} do
      {:ok, product} = NervesHub.HealthDetections.save_health_status(product, %{"flapping" => "none"}, user)

      assert %{flapping: %{made: %{unhealthy: 0, warning: 0}}} =
               History.detections(product, [:flapping], 7, "Etc/UTC", now)
    end

    test "counts an outlier as making nothing worse while the product's anomalies are off", context do
      %{product: product, user: user, devices: [_a, b, _c], now: now} = context
      {:ok, product} = NervesHub.HealthDetections.save_health_status(product, %{"outlier" => "warning"}, user)

      Fixtures.flapping_detection_fixture(b, %{
        kind: :outlier,
        detector: "outliers",
        key: "cpu_usage_percent",
        started_at: DateTime.add(now, -1, :day)
      })

      assert %{outlier: %{opened: 1, made: %{unhealthy: 0, warning: 0}}} =
               History.detections(product, [:outlier], 7, "Etc/UTC", now)
    end

    test "leaves out the kinds not asked for", %{product: product, now: now} do
      assert Map.keys(History.detections(product, [:threshold], 7, "Etc/UTC", now)) == [:threshold]
    end
  end

  describe "release/2" do
    test "is the version first sent out in the period, the latest if more than one was", context do
      %{user: user, org_key: org_key, product: product, firmware: firmware, tmp_dir: tmp_dir} = context
      newer = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "1.1.0"})

      released = fn firmware, at ->
        group = Fixtures.deployment_group_fixture(firmware, %{user: user})

        Repo.update_all(where(DeploymentRelease, deployment_group_id: ^group.id),
          set: [inserted_at: DateTime.to_naive(at) |> NaiveDateTime.truncate(:second)]
        )
      end

      released.(firmware, at(12, 12))
      assert History.release(product, at(6, 0)) == nil

      released.(newer, at(2, 12))
      assert History.release(product, at(6, 0)) == %{version: newer.version, at: DateTime.truncate(at(2, 12), :second)}
    end
  end
end
