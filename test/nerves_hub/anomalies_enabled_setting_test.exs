defmodule NervesHub.AnomaliesEnabledSettingTest do
  # Changes `:anomalies_enabled`, which the whole node reads, so it can't run
  # beside other tests.
  use NervesHub.DataCase, async: false

  alias NervesHub.Accounts.Scope
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.BasicDetector
  alias NervesHub.Devices
  alias NervesHub.Devices.DeviceFiltering
  alias NervesHub.Fixtures
  alias NervesHub.Products.Product
  alias NervesHub.Workers.CheckAnomalies
  alias NervesHub.Workers.CheckPeers
  alias NervesHub.Workers.ComputeAnomalyBands

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    previous = Application.fetch_env(:nerves_hub, :anomalies_enabled)

    on_exit(fn ->
      case previous do
        {:ok, setting} -> Application.put_env(:nerves_hub, :anomalies_enabled, setting)
        :error -> Application.delete_env(:nerves_hub, :anomalies_enabled)
      end
    end)

    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)

    products =
      for mode <- [:off, :preview, :on], into: %{} do
        product = Fixtures.product_fixture(user, org, %{name: "#{mode}"})
        {mode, product |> Product.anomalies_changeset(mode) |> Repo.update!()}
      end

    firmware = Fixtures.firmware_fixture(org_key, products.on, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, products.on, firmware)

    %{user: user, products: products, device: device}
  end

  defp put_setting(setting), do: Application.put_env(:nerves_hub, :anomalies_enabled, setting)

  defp attrs(device) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    %{
      device_id: device.id,
      key: "mem_used_mb",
      detector: "external",
      detector_version: "1",
      started_at: DateTime.add(now, -45, :minute),
      detected_at: now,
      usual_low: 1180.0,
      typical: 1210.0,
      usual_high: 1240.0,
      latest: 1302.0,
      latest_at: DateTime.add(now, -15, :minute),
      peak: 1302.0,
      last_outside_at: DateTime.add(now, -15, :minute),
      firmware_uuid: nil
    }
  end

  test "is on unless the instance turns it off" do
    Application.delete_env(:nerves_hub, :anomalies_enabled)
    assert Anomalies.enabled?()

    put_setting(false)
    refute Anomalies.enabled?()
  end

  test "off, nobody sees anomalies in any product, and on again they're back", %{user: user, products: products} do
    admin = %Scope{user: %{user | server_role: :admin}}
    member = %Scope{user: user}

    put_setting(false)

    for product <- Map.values(products), scope <- [admin, member] do
      refute Anomalies.visible?(scope, product)
    end

    put_setting(true)

    assert Anomalies.visible?(member, products.on)
    assert Anomalies.visible?(admin, products.preview)
  end

  test "off, no product is judged and a detector can't raise one", %{products: products, device: device} do
    put_setting(false)

    assert Anomalies.judged_product_ids() == []
    assert {:error, :off} = Anomalies.suspect(products.on.id, attrs(device))

    put_setting(true)

    assert Anomalies.judged_product_ids() == Enum.sort([products.preview.id, products.on.id])
    assert {:ok, %{detector: "external"}} = Anomalies.suspect(products.on.id, attrs(device))
  end

  test "off, no product can be switched on or put in preview, but one can be taken out", %{products: products} do
    put_setting(false)

    assert {:error, :disabled} = Anomalies.switch(products.off, :on)
    assert {:error, :disabled} = Anomalies.set_preview(products.off, :preview)
    assert Repo.reload(products.off).anomalies == :off

    assert {:ok, %Product{anomalies: :off}} = Anomalies.switch(products.on, :off)
    assert {:ok, %Product{anomalies: :off}} = Anomalies.set_preview(products.preview, :off)
  end

  test "off, the devices list counts no device for its anomalies", %{user: user, products: products, device: device} do
    {:ok, _} = Anomalies.suspect(products.on.id, attrs(device))
    counts = fn -> Devices.state_counts(products.on, user, %{filters: DeviceFiltering.default_filters()}) end

    assert %{"attention" => 1, "anomaly" => 1} = counts.()
    assert Devices.attention_count(products.on, user) == 1

    put_setting(false)

    assert %{"attention" => 0, "anomaly" => 0} = counts.()
    assert Devices.attention_count(products.on, user) == 0
    assert DeviceFiltering.viewer(%{user | server_role: :admin}, products.on.org_id).anomaly_modes == []
  end

  test "off, the basic detector raises nowhere, whatever its own setting" do
    put_setting(false)

    refute BasicDetector.raises_in?(:on)
    refute BasicDetector.raises_in?(:preview)
  end

  test "off, the anomaly jobs queue nothing", %{products: products} do
    put_setting(false)

    for worker <- [CheckAnomalies, ComputeAnomalyBands, CheckPeers] do
      assert :ok = perform_job(worker, %{})

      for {_mode, product} <- products do
        refute_enqueued(worker: worker, args: %{product_id: product.id})
      end
    end
  end
end
