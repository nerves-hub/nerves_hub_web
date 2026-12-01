defmodule NervesHub.Workers.DeleteEndedUpdateAttemptsTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.FirmwareUpdates
  alias NervesHub.Fixtures
  alias NervesHub.Workers.DeleteEndedUpdateAttempts

  @moduletag :tmp_dir

  test "deletes attempts that ended longer ago than the instance keeps them", %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)

    {:ok, old} = Fixtures.inflight_update(device, firmware)
    :ok = FirmwareUpdates.status_update("failed", device.id)

    {1, _} =
      DeviceUpdateAttempt
      |> where(id: ^old.id)
      |> update(set: [ended_at: fragment("now() - interval '366 days'")])
      |> Repo.update_all([])

    {:ok, recent} = Fixtures.inflight_update(device, firmware)
    :ok = FirmwareUpdates.status_update("failed", device.id)

    assert :ok = DeleteEndedUpdateAttempts.perform(%Oban.Job{id: 1, attempt: 1, args: %{}})

    assert is_nil(Repo.reload(old))
    assert Repo.reload(recent)
  end
end
