defmodule NervesHub.Repo.RenameDeviceAnomaliesToDeviceHealthDetectionsTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Fixtures
  alias NervesHub.Repo

  @moduletag :tmp_dir

  # As a node on the previous release raises one through the view, which has
  # no kind.
  @insert """
  INSERT INTO device_anomalies
    (org_id, product_id, device_id, key, detector, detector_version, started_at, detected_at,
     usual_low, typical, usual_high, latest, latest_at, peak, last_outside_at, inserted_at, updated_at)
  VALUES ($1, $2, $3, 'mem_used_mb', $4, '1', now(), now(), 1, 2, 3, 4, now(), 4, now(), now(), now())
  ON CONFLICT (device_id, key, detector) WHERE ended_at IS NULL DO NOTHING
  RETURNING id
  """

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

    %{device: Fixtures.device_fixture(org, product, firmware)}
  end

  defp insert_through_view(device, detector) do
    Repo.query!(@insert, [device.org_id, device.product_id, device.id, detector])
  end

  test "the peers detector's episode raised through the view is an outlier", %{device: device} do
    %{rows: [[id]]} = insert_through_view(device, "peers")

    assert %Anomaly{kind: :outlier, detector: "peers"} = Repo.get!(Anomaly, id)
  end

  test "any other detector's is an anomaly", %{device: device} do
    %{rows: [[id]]} = insert_through_view(device, "basic")

    assert %Anomaly{kind: :anomaly, detector: "basic"} = Repo.get!(Anomaly, id)
  end

  test "one already open raises nothing new through the view", %{device: device} do
    %{rows: [[_id]]} = insert_through_view(device, "basic")

    assert %{num_rows: 0} = insert_through_view(device, "basic")
    assert Repo.aggregate(Anomaly, :count) == 1
  end

  test "the view shows the previous release only the kinds it reads", %{device: device} do
    %{rows: [[id]]} = insert_through_view(device, "basic")
    _other = Fixtures.other_kind_detection_fixture(device)

    assert %{rows: [[^id]]} = Repo.query!("SELECT id FROM device_anomalies")

    assert %{num_rows: 1} =
             Repo.query!("UPDATE device_anomalies SET end_reason = 'recovered', ended_at = now() WHERE id = $1", [id])
  end
end
