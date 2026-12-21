defmodule NervesHub.ManagedDeployments.ReleaseStatsTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Devices.UpdateStat
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.ManagedDeployments.ReleaseStats

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    old = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.0", dir: tmp_dir})
    new = Fixtures.firmware_fixture(org_key, product, %{version: "2.0.0", dir: tmp_dir})
    deployment_group = Fixtures.deployment_group_fixture(old, %{user: user})

    {:ok, _} = ManagedDeployments.create_deployment_release(deployment_group, new, nil, user, %{}, broadcast: false)

    now = DateTime.utc_now()
    first_from = DateTime.add(now, -3, :day)
    second_from = DateTime.add(now, -1, :day)

    [first, second] =
      for {number, at} <- [{1, first_from}, {2, second_from}] do
        {1, [release]} =
          DeploymentRelease
          |> where(deployment_group_id: ^deployment_group.id, number: ^number)
          |> select([r], r)
          |> Repo.update_all(set: [inserted_at: DateTime.to_naive(DateTime.truncate(at, :second))])

        Repo.preload(release, :firmware)
      end

    devices = for _ <- 1..3, do: Fixtures.device_fixture(org, product, old)

    %{
      deployment_group: deployment_group,
      user: user,
      product: product,
      old: old,
      new: new,
      first: first,
      second: second,
      devices: devices,
      now: now
    }
  end

  defp stat!(device, deployment_group, attrs) do
    {at, attrs} = Map.pop!(attrs, :at)

    %UpdateStat{}
    |> Ecto.Changeset.change(
      Map.merge(
        %{
          device_id: device.id,
          product_id: device.product_id,
          deployment_id: deployment_group.id,
          type: "fwup_full",
          update_bytes: 0,
          saved_bytes: 0,
          inserted_at: DateTime.to_naive(DateTime.truncate(at, :second)),
          updated_at: DateTime.to_naive(DateTime.truncate(at, :second))
        },
        attrs
      )
    )
    |> Repo.insert!()
  end

  describe "windows/1" do
    test "runs each release until the next one, newest first", %{first: first, second: second} do
      assert [newest, oldest] = ReleaseStats.windows([first, second])

      assert newest.release.id == second.id
      assert newest.to == nil
      assert oldest.release.id == first.id
      assert oldest.to == newest.from
    end
  end

  describe "downloads_by_release/1 and downloads_by_source/2" do
    test "count each release's updates inside its window", context do
      %{deployment_group: deployment_group, devices: [a, b, c], old: old, new: new, now: now} = context

      stat!(a, deployment_group, %{target_firmware_uuid: old.uuid, update_bytes: 100, at: DateTime.add(now, -2, :day)})

      stat!(b, deployment_group, %{
        target_firmware_uuid: new.uuid,
        source_firmware_uuid: old.uuid,
        type: "fwup_delta",
        update_bytes: 10,
        saved_bytes: 90,
        at: now
      })

      stat!(c, deployment_group, %{target_firmware_uuid: new.uuid, update_bytes: 100, at: now})

      # the old firmware again, but after the first release was replaced
      stat!(c, deployment_group, %{target_firmware_uuid: old.uuid, update_bytes: 100, at: now})

      downloads = ReleaseStats.downloads_by_release(deployment_group)

      assert %{updated: 1, downloaded: 100, saved: 0} = downloads[context.first.id]
      assert %{updated: 2, downloaded: 110, saved: 90} = downloads[context.second.id]

      [_, newest] = ReleaseStats.windows([context.first, context.second]) |> Enum.reverse()

      assert newest |> then(&ReleaseStats.downloads_by_source(deployment_group, &1)) |> Enum.sort_by(& &1.delta?) == [
               %{source_uuid: nil, delta?: false, updated: 1, downloaded: 100, saved: 0},
               %{source_uuid: old.uuid, delta?: true, updated: 1, downloaded: 10, saved: 90}
             ]
    end
  end

  describe "kept?/2" do
    test "says whether a release's first update ended after the history began", %{now: now} do
      began = now

      assert ReleaseStats.kept?(began, nil)
      assert ReleaseStats.kept?(nil, %{first_at: nil})
      refute ReleaseStats.kept?(nil, %{first_at: now})
      assert ReleaseStats.kept?(began, %{first_at: DateTime.add(now, 1, :day)})
      # written a moment apart in the same transaction
      assert ReleaseStats.kept?(began, %{first_at: DateTime.add(now, -1)})
      refute ReleaseStats.kept?(began, %{first_at: DateTime.add(now, -1, :day)})
    end
  end

  test "total duration is unavailable without a successful attempt", context do
    %{deployment_group: group, devices: [device | _], new: new, now: now} = context
    [window] = ReleaseStats.windows([context.second])

    Fixtures.update_attempt(device, :failed,
      deployment_group: group,
      firmware: new,
      started_at: DateTime.add(now, -300),
      ended_at: now
    )

    assert is_nil(ReleaseStats.release_detail(group, window, [], now).total_duration)
  end

  describe "from the update history" do
    setup context do
      %{deployment_group: deployment_group, devices: [a, b, c], old: old, new: new, now: now} = context

      attempt = fn device, status, opts ->
        Fixtures.update_attempt(device, status, Keyword.put(opts, :deployment_group, deployment_group))
      end

      # The first release: one success.
      attempt.(a, :succeeded,
        firmware: old,
        ended_at: DateTime.add(now, -2, :day),
        started_at: DateTime.add(now, -2, :day) |> DateTime.add(-100)
      )

      # The second: a delta that took 3 minutes, a full update that took 11, a
      # device that failed then took it, and a reschedule.
      attempt.(a, :succeeded,
        source_firmware_uuid: old.uuid,
        firmware: new,
        ended_at: DateTime.add(now, -60),
        started_at: DateTime.add(now, -240)
      )

      attempt.(b, :failed, firmware: new, reason: "fwup error", ended_at: DateTime.add(now, -20, :hour))

      attempt.(b, :succeeded,
        firmware: new,
        ended_at: DateTime.add(now, -30),
        started_at: DateTime.add(now, -690)
      )

      attempt.(c, :abandoned, firmware: new, ended_at: DateTime.add(now, -10, :hour))
      attempt.(c, :rescheduled, firmware: new, ended_at: DateTime.add(now, -9, :hour))

      # Another group's, and one still in progress, neither of which is counted.
      other_group = Fixtures.deployment_group_fixture(new, %{user: context.user, name: "other"})

      Fixtures.update_attempt(c, :failed,
        deployment_group: other_group,
        firmware: new,
        started_at: DateTime.add(now, -23, :hour),
        ended_at: DateTime.add(now, -22, :hour)
      )

      {:ok, _in_progress} = Fixtures.inflight_update(a, deployment_group)

      :ok
    end

    test "history_began/1 finds the first outcome and the first duration", %{
      deployment_group: deployment_group,
      now: now
    } do
      assert %{outcomes: outcomes, durations: durations} = ReleaseStats.history_began(deployment_group)

      # PostgreSQL keeps when an attempt ended to the second.
      first = now |> DateTime.add(-2, :day) |> DateTime.truncate(:second)

      assert outcomes == first
      assert durations == first
    end

    # Only a success's duration is counted.
    test "history_began/1 dates durations from the first timed success", context do
      %{deployment_group: deployment_group, devices: [a | _], new: new, now: now} = context
      failed_at = now |> DateTime.add(-3, :day) |> DateTime.truncate(:second)

      Fixtures.update_attempt(a, :failed,
        deployment_group: deployment_group,
        firmware: new,
        ended_at: failed_at,
        started_at: DateTime.add(failed_at, -300)
      )

      assert %{outcomes: ^failed_at, durations: durations} = ReleaseStats.history_began(deployment_group)
      assert durations == now |> DateTime.add(-2, :day) |> DateTime.truncate(:second)
    end

    test "outcomes_by_release/2 counts each release's attempts inside its window", context do
      windows = ReleaseStats.windows([context.first, context.second])

      assert %{releases: releases, median: median} = ReleaseStats.outcomes_by_release(context.deployment_group, windows)

      assert releases[context.first.id] == %{succeeded: 1, failed: 0, rescheduled: 0, median: 100}
      assert releases[context.second.id] == %{succeeded: 2, failed: 2, rescheduled: 1, median: 180}
      assert median == 180
    end

    test "total duration runs from the first send through the last success in each release", context do
      %{deployment_group: group, devices: [_, _, device], new: new, now: now} = context
      [newest, oldest] = ReleaseStats.windows([context.first, context.second])

      # This device failed before the two overlapping updates and again after both succeeded.
      for {start, finish} <- [{-75_000, -74_000}, {-20, 0}] do
        Fixtures.update_attempt(device, :failed,
          deployment_group: group,
          firmware: new,
          started_at: DateTime.add(now, start),
          ended_at: DateTime.add(now, finish)
        )
      end

      assert ReleaseStats.release_detail(group, oldest, [], now).total_duration == 100

      detail = ReleaseStats.release_detail(group, newest, [context.old.uuid], now)
      assert detail.total_duration == 75_000 - 30
      assert detail.durations.median == 180
      assert detail.durations.p90 == 660
    end

    test "release_detail/4 explains one release", context do
      %{deployment_group: deployment_group, old: old, now: now} = context
      [newest, _] = ReleaseStats.windows([context.first, context.second])

      detail = ReleaseStats.release_detail(deployment_group, newest, [old.uuid], now)

      assert detail.attempts == %{succeeded: 2, failed: 2, rescheduled: 1}
      assert detail.failed_devices == 2
      assert detail.recovered_devices == 1

      assert detail.timeline.bucket_seconds == 3600
      assert Enum.sum(for {_bucket, ok, _failed} <- detail.timeline.buckets, do: ok) == 2
      assert Enum.sum(for {_bucket, _ok, failed} <- detail.timeline.buckets, do: failed) == 2

      assert detail.durations.buckets == %{1 => %{delta: 1, full: 0}, 5 => %{delta: 0, full: 1}}
      assert detail.durations.delta_median == 180
      assert detail.durations.full_median == 660

      assert [
               %{status: :abandoned, reason: nil, count: 1},
               %{status: :failed, reason: "fwup error", count: 1}
             ] = Enum.sort_by(detail.reasons, & &1.status)

      assert %{succeeded: 1, failed: 0, median: 180} = Enum.find(detail.sources, &(&1.uuid == old.uuid))
      assert %{succeeded: 1, failed: 2, median: 660} = Enum.find(detail.sources, &is_nil(&1.uuid))
    end
  end
end
