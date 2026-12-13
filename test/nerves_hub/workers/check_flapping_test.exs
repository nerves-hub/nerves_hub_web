defmodule NervesHub.Workers.CheckFlappingTest do
  use NervesHub.DataCase, async: true
  use Mimic

  alias NervesHub.Devices.Connections
  alias NervesHub.Fixtures
  alias NervesHub.HealthDetections
  alias NervesHub.Workers.CheckFlapping

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    owner = Fixtures.user_fixture()
    org = Fixtures.org_fixture(owner)
    on = Fixtures.product_fixture(owner, org, %{name: "on"})
    off = Fixtures.product_fixture(owner, org, %{name: "off"})
    {:ok, off} = HealthDetections.save_flapping(off, %{enabled: false}, owner)
    org_key = Fixtures.org_key_fixture(org, owner, tmp_dir)

    for product <- [on, off] do
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      Fixtures.device_fixture(org, product, firmware)
    end

    %{on: on, off: off}
  end

  test "queues a job for each product with flapping on", %{on: on, off: off} do
    assert :ok = perform_job(CheckFlapping, %{})

    assert_enqueued(worker: CheckFlapping, args: %{product_id: on.id})
    refute_enqueued(worker: CheckFlapping, args: %{product_id: off.id})
  end

  test "queues nothing where analytics is off" do
    stub(HealthDetections, :available?, fn -> false end)

    assert :ok = perform_job(CheckFlapping, %{})
    refute_enqueued(worker: CheckFlapping)
  end

  test "cancels a check ClickHouse doesn't answer", %{on: on} do
    stub(Connections, :unplanned_drops, fn _product, _from, _until -> raise Ch.Error, message: "down" end)

    assert {:cancel, %Ch.Error{}} = perform_job(CheckFlapping, %{product_id: on.id})
  end

  test "checks a product, and lets go of one deleted since it was queued", %{on: on} do
    assert :ok = perform_job(CheckFlapping, %{product_id: on.id})

    Repo.update!(Ecto.Changeset.change(on, deleted_at: DateTime.utc_now(:second)))
    assert :ok = perform_job(CheckFlapping, %{product_id: on.id})
  end
end
