defmodule NervesHub.Repo.AddProductIdToDeviceUpdateAttemptsTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Fixtures
  alias NervesHub.Repo

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

    %{device: Fixtures.device_fixture(org, product, firmware), firmware: firmware, org: org, user: user}
  end

  # As a node on the previous release does, through the view, which has no
  # product_id.
  test "an attempt inserted without a product gets its device's", %{device: device, firmware: firmware} do
    Repo.query!(
      """
      INSERT INTO inflight_updates (device_id, firmware_id, firmware_uuid, status, inserted_at, updated_at)
      VALUES ($1, $2, $3, 'requested', now(), now())
      """,
      [device.id, firmware.id, Ecto.UUID.dump!(firmware.uuid)]
    )

    assert [%DeviceUpdateAttempt{product_id: product_id}] = Repo.all(DeviceUpdateAttempt)
    assert product_id == device.product_id
  end

  test "an attempt inserted with a product keeps it", %{device: device, org: org, user: user} do
    other = Fixtures.product_fixture(user, org, %{name: "Other"})

    attempt = Repo.insert!(%DeviceUpdateAttempt{device_id: device.id, product_id: other.id, status: :failed})

    assert Repo.reload(attempt).product_id == other.id
  end
end
