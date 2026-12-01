defmodule NervesHub.Devices.UpdateHistoryBackfillTest do
  # Not async: these tests read and write the AnalyticsRepo (ClickHouse), which
  # does not support concurrent writes.
  use NervesHub.DataCase, async: false
  use AssertEventually, timeout: 2000, interval: 50

  import Ecto.Query

  alias NervesHub.AnalyticsRepo
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.DeviceUpdateHistory
  alias NervesHub.Devices.UpdateHistoryBackfill
  alias NervesHub.Fixtures
  alias NervesHub.Repo
  alias NervesHub.Workers.BackfillUpdateAttempts

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)
    deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user})

    AnalyticsRepo.query!("TRUNCATE TABLE device_update_history")
    on_exit(fn -> AnalyticsRepo.query!("TRUNCATE TABLE device_update_history") end)

    now = DateTime.utc_now()

    %{
      device: device,
      deployment_group: deployment_group,
      firmware: firmware,
      product: product,
      since: DateTime.add(now, -30, :day),
      before: DateTime.add(now, -1, :day),
      now: now
    }
  end

  defp history!(rows) do
    rows =
      for row <- rows do
        Map.merge(
          %{
            org_id: 1,
            deployment_id: 0,
            source_firmware_uuid: "",
            target_firmware_uuid: "",
            reason: "",
            duration_seconds: 0,
            update_id: ""
          },
          row
        )
      end

    {count, _} = AnalyticsRepo.insert_all(DeviceUpdateHistory, rows)
    assert_eventually(AnalyticsRepo.aggregate(DeviceUpdateHistory, :count) == count)
  end

  defp row(device, status, at, attrs \\ %{}) do
    Map.merge(
      %{
        timestamp: DateTime.add(at, 0, :microsecond),
        product_id: device.product_id,
        device_id: device.id,
        status: status
      },
      attrs
    )
  end

  defp attempts(device),
    do: Repo.all(from(a in DeviceUpdateAttempt, where: a.device_id == ^device.id, order_by: a.ended_at))

  describe "copy_from_clickhouse/2" do
    test "copies each outcome from before the table kept them as an ended attempt", context do
      %{device: device, deployment_group: deployment_group, firmware: firmware, since: since, before: before} = context
      source = Ecto.UUID.generate()
      at = DateTime.add(before, -3, :day) |> DateTime.truncate(:second)

      history!([
        row(device, "succeeded", at, %{
          deployment_id: deployment_group.id,
          source_firmware_uuid: source,
          target_firmware_uuid: firmware.uuid,
          duration_seconds: 250
        }),
        row(device, "failed", DateTime.add(at, -1, :day), %{reason: "fwup error", target_firmware_uuid: firmware.uuid}),
        # Too old, and after the table began keeping them.
        row(device, "failed", DateTime.add(since, -1, :day)),
        row(device, "failed", DateTime.add(before, 1, :hour))
      ])

      assert UpdateHistoryBackfill.copy_from_clickhouse(since, before) == 2

      assert [failed, succeeded] = attempts(device)

      assert %{status: :failed, reason: "fwup error", deployment_id: nil, firmware_id: firmware_id} = failed
      assert firmware_id == firmware.id
      assert failed.inserted_at == DateTime.to_naive(failed.ended_at)

      assert %{
               status: :succeeded,
               ended_at: ^at,
               recorded_at: ^at,
               source_firmware_uuid: ^source,
               product_id: product_id,
               deployment_id: deployment_id
             } = succeeded

      assert product_id == device.product_id
      assert deployment_id == deployment_group.id
      assert NaiveDateTime.diff(DateTime.to_naive(at), succeeded.inserted_at) == 250
    end

    test "copies nothing twice", %{device: device, since: since, before: before} do
      history!([row(device, "failed", DateTime.add(before, -2, :day))])

      assert UpdateHistoryBackfill.copy_from_clickhouse(since, before) == 1
      assert UpdateHistoryBackfill.copy_from_clickhouse(since, before) == 0
      assert [_attempt] = attempts(device)
    end

    test "leaves out a device that has gone, and empties a deployment group or firmware that has", context do
      %{device: device, since: since, before: before} = context
      at = DateTime.add(before, -2, :day)

      history!([
        row(device, "failed", at, %{device_id: device.id + 1_000_000}),
        row(device, "expired", at, %{deployment_id: 999_999, target_firmware_uuid: Ecto.UUID.generate()})
      ])

      assert UpdateHistoryBackfill.copy_from_clickhouse(since, before) == 1
      assert [%{status: :expired, deployment_id: nil, firmware_id: nil, firmware_uuid: uuid}] = attempts(device)
      refute is_nil(uuid)
    end

    # The previous release left some outcomes on their rows, which the
    # migration ended.
    test "skips an outcome the table already kept", %{device: device, since: since, before: before} do
      at = before |> DateTime.add(-2, :day) |> DateTime.truncate(:second)
      Fixtures.ended_update_attempt(device, :rescheduled, DateTime.add(at, 20))

      history!([row(device, "rescheduled", at), row(device, "rescheduled", DateTime.add(at, 1, :hour))])

      assert UpdateHistoryBackfill.copy_from_clickhouse(since, before) == 1
      assert length(attempts(device)) == 2
    end
  end

  describe "fill_products/0" do
    test "gives an attempt without a product its device's", %{device: device} do
      attempt = Fixtures.ended_update_attempt(device, :failed)
      {1, _} = Repo.update_all(where(DeviceUpdateAttempt, id: ^attempt.id), set: [product_id: nil])

      assert UpdateHistoryBackfill.fill_products() == 1
      assert Repo.reload(attempt).product_id == device.product_id
    end
  end

  describe "the worker" do
    test "copies until the time it's given", %{device: device, before: before} do
      history!([row(device, "failed", DateTime.add(before, -2, :day)), row(device, "failed", DateTime.add(before, 1))])

      assert :ok = perform_job(BackfillUpdateAttempts, %{"before" => DateTime.to_iso8601(before)})
      assert [_attempt] = attempts(device)
    end

    test "copies until the table began keeping attempts", %{device: device} do
      kept_since = UpdateHistoryBackfill.kept_since()
      refute is_nil(kept_since)

      history!([row(device, "failed", DateTime.add(kept_since, -1, :hour))])

      assert :ok = perform_job(BackfillUpdateAttempts, %{})
      assert [_attempt] = attempts(device)
    end

    # The table has every outcome from then on, so a copy would count one
    # twice.
    test "never copies past when the table began keeping attempts", %{device: device, now: now} do
      kept_since = UpdateHistoryBackfill.kept_since()

      history!([
        row(device, "failed", DateTime.add(kept_since, -1, :hour)),
        row(device, "failed", DateTime.add(kept_since, 1))
      ])

      assert :ok = perform_job(BackfillUpdateAttempts, %{"before" => DateTime.to_iso8601(DateTime.add(now, 1, :hour))})
      assert [_attempt] = attempts(device)
    end
  end
end
