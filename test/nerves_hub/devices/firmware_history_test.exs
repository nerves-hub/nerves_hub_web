defmodule NervesHub.Devices.FirmwareHistoryTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Devices.DeviceFirmwares
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.FirmwareHistory
  alias NervesHub.Fixtures
  alias NervesHub.Repo

  @start ~U[2026-11-20 12:00:00Z]

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user})
    device = Fixtures.device_fixture(org, product, firmware)

    %{device: device, firmware: firmware, deployment_group: deployment_group, org: org, user: user}
  end

  defp page(device, page \\ 1, page_size \\ 25), do: FirmwareHistory.page(device, page, page_size, "Etc/UTC")

  defp entries(device), do: device |> page() |> elem(0)

  defp at(minutes), do: DateTime.add(@start, minutes, :minute)

  defp attempt(device, status, minutes, opts) do
    Fixtures.update_attempt(
      device,
      status,
      Keyword.merge([started_at: at(minutes), ended_at: at(minutes + 2)], opts)
    )
  end

  defp install(device, uuid, minutes, opts \\ []) do
    metadata = %{
      Map.from_struct(device.firmware_metadata)
      | uuid: uuid,
        version: Keyword.get(opts, :version, "9.9.9")
    }

    {:ok, install} =
      DeviceFirmwares.add_reported_firmware(
        device,
        metadata,
        Keyword.get(opts, :validation, :validated),
        Keyword.get(opts, :revert?, false)
      )

    install
    |> Ecto.Changeset.change(inserted_at: DateTime.add(at(minutes), 0, :microsecond), update_id: opts[:update_id])
    |> Repo.update!()
  end

  defp other_firmware(), do: %{id: nil, uuid: Ecto.UUID.generate()}

  # As if the attempt was made before the device moved here from `product`.
  defp made_in(attempt, product), do: attempt |> Ecto.Changeset.change(product_id: product.id) |> Repo.update!()

  test "a device with no history has no entries and no pages", %{device: device} do
    assert {[], %{total_count: 0, total_pages: 0, current_page: 1}} = page(device)
  end

  describe "installs" do
    test "an install goes inside the attempt that names it", %{device: device, firmware: firmware} do
      attempt = attempt(device, :succeeded, 0, firmware: firmware)
      install = install(device, firmware.uuid, 30, update_id: attempt.uuid)

      assert [entry] = entries(device)
      assert entry.kind == :attempt
      assert entry.key == "attempt-#{attempt.id}"
      assert entry.status == :succeeded
      assert entry.duration == 120
      assert entry.target == %{uuid: firmware.uuid, version: firmware.version, available?: true}
      assert entry.install.id == install.id
      assert entry.install.running?
      assert entry.install.validation == :validated
    end

    test "an install from before attempts were named goes inside the success just before it", %{
      device: device,
      firmware: firmware
    } do
      attempt = attempt(device, :succeeded, 0, firmware: firmware)
      install = install(device, firmware.uuid, 5)

      assert [%{kind: :attempt, key: key, install: %{id: id}}] = entries(device)
      assert key == "attempt-#{attempt.id}"
      assert id == install.id
    end

    test "an install of other firmware after a success stays an entry of its own", %{
      device: device,
      firmware: firmware
    } do
      attempt(device, :succeeded, 0, firmware: firmware)
      install = install(device, Ecto.UUID.generate(), 5)

      assert [%{kind: :install, install: %{id: id}, first?: true}, %{kind: :attempt, install: nil}] = entries(device)
      assert id == install.id
    end

    test "an install after something else stays an entry of its own", %{device: device, firmware: firmware} do
      attempt(device, :succeeded, 0, firmware: firmware)
      attempt(device, :failed, 10, firmware: other_firmware())
      install(device, firmware.uuid, 20)

      assert [%{kind: :install}, %{kind: :attempt, status: :failed}, %{kind: :attempt, install: nil}] =
               entries(device)
    end

    test "marks the device's first install, and which it fell back from", %{device: device, firmware: firmware} do
      first = install(device, Ecto.UUID.generate(), 0, version: "1.0.0")
      later = install(device, Ecto.UUID.generate(), 60, version: "1.1.0")
      install(device, firmware.uuid, 120, revert?: true)

      assert [reverted_to, later_entry, first_entry] = entries(device)

      assert reverted_to.install.revert_detected?
      assert reverted_to.install.running?
      refute reverted_to.first?

      assert later_entry.install.id == later.id
      assert later_entry.install.reverted_after == 3600
      refute later_entry.install.running?
      assert later_entry.install.firmware == %{uuid: later.firmware_metadata.uuid, version: "1.1.0", available?: false}

      assert first_entry.install.id == first.id
      assert first_entry.first?
      assert first_entry.install.reverted_after == nil
    end
  end

  describe "runs" do
    test "three failures in a row at the same firmware are one run, with reschedules inside", %{
      device: device,
      deployment_group: deployment_group
    } do
      target = other_firmware()
      source = Ecto.UUID.generate()

      first = attempt(device, :failed, 0, firmware: target, reason: "disk full")
      attempt(device, :rescheduled, 10, firmware: target)
      attempt(device, :expired, 20, firmware: target)
      attempt(device, :failed, 30, firmware: target, reason: "disk full")

      attempt(device, :rescheduled, 40,
        firmware: target,
        deployment_group: deployment_group,
        source_firmware_uuid: source
      )

      assert [run] = entries(device)
      assert run.kind == :run
      assert run.key == "run-#{first.id}"
      assert run.at == at(40)
      assert run.first_at == at(0)
      assert run.target == %{uuid: target.uuid, version: nil, available?: false}
      assert run.source.uuid == source
      assert run.deployment_group == %{id: deployment_group.id, name: deployment_group.name}
      assert run.failures == 3
      assert run.attempts == 5
      assert run.counts == [failed: 2, expired: 1, rescheduled: 2]

      assert [
               %{status: :failed, reason: "disk full", count: 2, last_at: last_failure},
               %{status: :expired, reason: nil, count: 1},
               %{status: :rescheduled, reason: nil, count: 2}
             ] = run.reasons

      assert last_failure == at(30)

      assert run.bars == %{
               first_day: ~D[2026-11-20],
               last_day: ~D[2026-11-20],
               days_per_bar: 1,
               bars: [%{failed: 2, ignored: 0, expired: 1, abandoned: 0, rescheduled: 2}]
             }
    end

    test "two failures stay separate", %{device: device} do
      target = other_firmware()

      attempt(device, :failed, 0, firmware: target)
      attempt(device, :failed, 10, firmware: target)

      assert [%{kind: :attempt, status: :failed}, %{kind: :attempt, status: :failed}] = entries(device)
    end

    test "a success, an install or other firmware ends a run", %{device: device, firmware: firmware} do
      target = other_firmware()

      for minutes <- [0, 10, 20], do: attempt(device, :failed, minutes, firmware: target)
      attempt(device, :failed, 30, firmware: other_firmware())
      for minutes <- [40, 50, 60], do: attempt(device, :ignored, minutes, firmware: target)
      install(device, Ecto.UUID.generate(), 70)
      for minutes <- [80, 90, 100], do: attempt(device, :abandoned, minutes, firmware: target)
      attempt(device, :succeeded, 110, firmware: firmware)

      assert [
               %{kind: :attempt, status: :succeeded},
               %{kind: :run, failures: 3, counts: [abandoned: 3]},
               %{kind: :install},
               %{kind: :run, failures: 3, counts: [ignored: 3]},
               %{kind: :attempt, status: :failed},
               %{kind: :run, failures: 3, counts: [failed: 3]}
             ] = entries(device)
    end

    test "a run's chart has a bar a day, or every few days for a long run", %{device: device} do
      target = other_firmware()

      attempt(device, :failed, 0, firmware: target)
      attempt(device, :failed, 2 * 24 * 60, firmware: target)
      attempt(device, :expired, 2 * 24 * 60 + 5, firmware: target)

      assert [%{bars: bars}] = entries(device)
      assert bars.first_day == ~D[2026-11-20]
      assert bars.last_day == ~D[2026-11-22]
      assert bars.days_per_bar == 1

      assert Enum.map(bars.bars, &Map.take(&1, [:failed, :expired])) == [
               %{failed: 1, expired: 0},
               %{failed: 0, expired: 0},
               %{failed: 1, expired: 1}
             ]

      for days <- 3..44, do: attempt(device, :failed, days * 24 * 60, firmware: target)

      assert [%{bars: bars}] = entries(device)
      assert bars.days_per_bar == 2
      assert length(bars.bars) == 23
      assert bars |> Map.fetch!(:bars) |> Enum.map(& &1.failed) |> Enum.sum() == 44
    end

    test "a run's days are the viewer's", %{device: device} do
      target = other_firmware()

      for minutes <- [0, 10, 20], do: attempt(device, :failed, minutes, firmware: target)

      {[%{bars: bars}], _pager} = FirmwareHistory.page(device, 1, 25, "Pacific/Auckland")
      assert bars.first_day == ~D[2026-11-21]
    end

    test "lists a run's attempts, newest first, a few at a time", %{device: device} do
      target = other_firmware()

      attempts =
        for minutes <- 0..9 do
          if rem(minutes, 3) == 0,
            do: attempt(device, :failed, minutes * 10, firmware: target, reason: "disk full"),
            else: attempt(device, :failed, minutes * 10, firmware: target)
        end

      assert [%{range: range, reasons: [no_reason, disk_full]}] = entries(device)
      assert %{reason: "disk full", count: 4} = disk_full
      assert %{reason: nil, count: 6} = no_reason

      assert {listed, 10} = FirmwareHistory.run_attempts(range, nil, 3)
      assert Enum.map(listed, & &1.id) == attempts |> Enum.reverse() |> Enum.take(3) |> Enum.map(& &1.id)
      assert [%{status: :failed, at: last_at, duration: 120} | _] = listed
      assert last_at == at(90)

      assert {listed, 4} = FirmwareHistory.run_attempts(range, disk_full, 25)
      assert Enum.all?(listed, &(&1.reason == "disk full"))

      assert {listed, 6} = FirmwareHistory.run_attempts(range, no_reason, 25)
      assert Enum.all?(listed, &is_nil(&1.reason))
    end

    test "a run's attempts leave out one made in another product", %{device: device, org: org, user: user} do
      other = Fixtures.product_fixture(user, org, %{name: "Other"})
      target = other_firmware()

      [_, moved | _] = for minutes <- [0, 10, 20, 30], do: attempt(device, :failed, minutes, firmware: target)
      made_in(moved, other)

      assert [%{range: range}] = entries(device)
      assert {_listed, 3} = FirmwareHistory.run_attempts(range, nil, 25)
    end

    test "a run lists an attempt a node on the previous release ended without ended_at", %{device: device} do
      target = other_firmware()

      [_, _, unstamped] = for minutes <- [0, 10, 20], do: attempt(device, :failed, minutes, firmware: target)
      Repo.update!(Ecto.Changeset.change(unstamped, ended_at: nil))

      assert [%{range: range, attempts: 3, reasons: [%{count: 3} = reason]}] = entries(device)
      assert {_listed, 3} = FirmwareHistory.run_attempts(range, nil, 25)
      assert {_listed, 3} = FirmwareHistory.run_attempts(range, reason, 25)
    end

    test "a run keeps its key as new failures join it", %{device: device} do
      target = other_firmware()

      [first | _] = for minutes <- [0, 10, 20], do: attempt(device, :failed, minutes, firmware: target)
      assert [%{key: key}] = entries(device)
      assert key == "run-#{first.id}"

      attempt(device, :failed, 30, firmware: target)
      assert [%{key: ^key, attempts: 4}] = entries(device)
    end

    test "a run's attempts are only its own", %{device: device, firmware: firmware} do
      target = other_firmware()

      for minutes <- [0, 10, 20], do: attempt(device, :failed, minutes, firmware: target)
      attempt(device, :succeeded, 30, firmware: firmware)
      for minutes <- [40, 50, 60, 70], do: attempt(device, :failed, minutes, firmware: target)

      assert [%{range: newer}, _success, %{range: older}] = entries(device)
      assert {_listed, 4} = FirmwareHistory.run_attempts(newer, nil, 25)
      assert {_listed, 3} = FirmwareHistory.run_attempts(older, nil, 25)
    end
  end

  describe "attempts" do
    test "leaves out attempts made while the device was in another product", context do
      %{device: device, firmware: firmware, org: org, user: user} = context
      other = Fixtures.product_fixture(user, org, %{name: "Other"})

      device |> attempt(:failed, 0, firmware: firmware) |> made_in(other)
      attempt(device, :succeeded, 10, firmware: firmware)

      assert [%{status: :succeeded}] = entries(device)
    end

    test "an update in progress is the newest entry", %{device: device, firmware: firmware} do
      attempt(device, :succeeded, 0, firmware: firmware)

      in_progress =
        Repo.insert!(%DeviceUpdateAttempt{
          device_id: device.id,
          product_id: device.product_id,
          firmware_id: firmware.id,
          firmware_uuid: firmware.uuid,
          status: :downloading,
          progress: 42,
          inserted_at: at(10) |> DateTime.to_naive() |> NaiveDateTime.truncate(:second)
        })

      assert [%{key: key, status: :downloading, progress: 42, ended_at: nil, duration: nil}, _success] =
               entries(device)

      assert key == "attempt-#{in_progress.id}"
    end

    test "marks a success that went quiet before it was picked back up", %{device: device, firmware: firmware} do
      attempt = attempt(device, :succeeded, 0, firmware: firmware)

      attempt
      |> Ecto.Changeset.change(recorded_at: at(1) |> DateTime.truncate(:second))
      |> Repo.update!()

      attempt(device, :succeeded, 10, firmware: firmware)

      assert [%{picked_back_up?: false}, %{picked_back_up?: true}] = entries(device)
    end
  end

  test "pages the timeline", %{device: device} do
    for minutes <- 1..30, do: install(device, Ecto.UUID.generate(), minutes)

    assert {entries, %{current_page: 1, page_size: 25, total_count: 30, total_pages: 2}} = page(device)
    assert length(entries) == 25
    assert DateTime.compare(hd(entries).at, at(30)) == :eq

    assert {entries, %{current_page: 2, total_pages: 2}} = page(device, 2)
    assert length(entries) == 5
    assert DateTime.compare(List.last(entries).at, at(1)) == :eq
    assert List.last(entries).first?

    assert {entries, %{total_pages: 3}} = page(device, 1, 10)
    assert length(entries) == 10
  end
end
