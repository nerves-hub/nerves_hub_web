defmodule NervesHub.Workers.BasicAnomalyDetectorSettingTest do
  # Changes `:basic_anomaly_detector`, which the whole node reads, so it can't
  # run beside other tests. Every ClickHouse query is scoped to the test's own
  # products, so readings other tests leave never reach them.
  use NervesHub.DataCase, async: false
  use Mimic

  alias NervesHub.AnalyticsRepo
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Anomalies.BasicDetector
  alias NervesHub.Fixtures
  alias NervesHub.Products.Product
  alias NervesHub.Workers.CheckAnomalies
  alias NervesHub.Workers.ComputeAnomalyBands

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    previous = Application.fetch_env(:nerves_hub, :basic_anomaly_detector)

    on_exit(fn ->
      case previous do
        {:ok, setting} -> Application.put_env(:nerves_hub, :basic_anomaly_detector, setting)
        :error -> Application.delete_env(:nerves_hub, :basic_anomaly_detector)
      end
    end)

    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)

    products =
      for mode <- [:preview, :on], into: %{} do
        product = Fixtures.product_fixture(user, org, %{name: "#{mode}"})
        firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
        product = product |> Product.anomalies_changeset(mode) |> Repo.update!()
        {mode, %{product: product, firmware: firmware, device: Fixtures.device_fixture(org, product, firmware)}}
      end

    seconds = System.os_time(:second)
    until = DateTime.from_unix!(seconds - rem(seconds, 900))

    %{org: org, products: products, until: until}
  end

  defp put_setting(setting), do: Application.put_env(:nerves_hub, :basic_anomaly_detector, setting)

  defp open_count(product) do
    Anomaly |> where(product_id: ^product.id) |> where([a], is_nil(a.ended_at)) |> Repo.aggregate(:count)
  end

  defp band_count(product) do
    %{rows: [[count]]} =
      AnalyticsRepo.query!("SELECT count() FROM anomaly_bands FINAL WHERE product_id = {$0:UInt64}", [product.id])

    count
  end

  describe "BasicDetector.raises_in?/1" do
    test "follows the setting, and never raises in a product that's off" do
      for {setting, preview, on} <- [{:on, true, true}, {:preview, true, false}, {:off, false, false}] do
        put_setting(setting)

        refute BasicDetector.raises_in?(:off)
        assert BasicDetector.raises_in?(:preview) == preview
        assert BasicDetector.raises_in?(:on) == on
      end
    end
  end

  describe "CheckAnomalies" do
    for {setting, where, open} <- [
          {:on, "products on and in preview", [preview: 1, on: 1]},
          {:preview, "products in preview only", [preview: 1, on: 0]},
          {:off, "no product", [preview: 0, on: 0]}
        ] do
      test "with #{setting}, raises anomalies in #{where}", %{products: products, until: until} do
        for {_mode, %{product: product, firmware: firmware, device: device}} <- products do
          # A day steady at about 1,000 MB, worked out into a range, then a
          # step up to 1,200 MB for the last hour.
          Fixtures.quarter_metrics_fixture(device, firmware.uuid, DateTime.add(until, -2, :hour), 120, fn quarter ->
            %{"mem_used_mb" => 1000 + rem(quarter, 4) * 20}
          end)

          :ok = BasicDetector.compute_bands(product.id, DateTime.add(until, -2, :hour))

          Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 8, fn quarter ->
            %{"mem_used_mb" => if(quarter <= 4, do: 1200, else: 1020)}
          end)
        end

        put_setting(unquote(setting))

        for {mode, %{product: product}} <- products do
          assert :ok = perform_job(CheckAnomalies, %{product_id: product.id})
          assert open_count(product) == Keyword.fetch!(unquote(open), mode)
        end
      end
    end

    test "still ends the basic detector's open anomalies where it can't raise", context do
      %{org: org, products: %{on: %{product: product, firmware: firmware}}, until: until} = context
      [recovers, resets, goes_quiet] = for _ <- 1..3, do: Fixtures.device_fixture(org, product, firmware)

      for device <- [recovers, resets, goes_quiet] do
        {:ok, _} =
          Anomalies.suspect(product.id, %{
            device_id: device.id,
            key: "mem_used_mb",
            detector: BasicDetector.detector(),
            detector_version: BasicDetector.version(),
            started_at: DateTime.add(until, -3, :hour),
            detected_at: DateTime.add(until, -3, :hour),
            usual_low: 1000.0,
            typical: 1020.0,
            usual_high: 1060.0,
            latest: 1200.0,
            latest_at: DateTime.add(until, -2, :hour),
            peak: 1200.0,
            last_outside_at: DateTime.add(until, -2, :hour),
            firmware_uuid: firmware.uuid
          })
      end

      # Back inside its range for the last two hours, on other firmware, and
      # nothing at all.
      Fixtures.quarter_metrics_fixture(recovers, firmware.uuid, until, 8, %{"mem_used_mb" => 1020})
      Fixtures.quarter_metrics_fixture(resets, Ecto.UUID.generate(), until, 8, %{"mem_used_mb" => 1200})

      put_setting(:off)
      assert :ok = perform_job(CheckAnomalies, %{product_id: product.id})

      end_reasons =
        Anomaly
        |> where(product_id: ^product.id)
        |> select([a], {a.device_id, a.end_reason})
        |> Repo.all()
        |> Map.new()

      assert end_reasons == %{recovers.id => :recovered, resets.id => :reset, goes_quiet.id => :offline}
    end

    test "reads nothing from ClickHouse where it can't raise and has nothing open", %{products: products} do
      reject(&AnalyticsRepo.query/3)
      put_setting(:preview)

      assert :ok = perform_job(CheckAnomalies, %{product_id: products.on.product.id})
    end
  end

  describe "ComputeAnomalyBands" do
    for {setting, where, bands} <- [
          {:on, "products on and in preview", [preview: 1, on: 1]},
          {:preview, "products in preview only", [preview: 1, on: 0]},
          {:off, "no product", [preview: 0, on: 0]}
        ] do
      test "with #{setting}, works out ranges in #{where}", %{products: products, until: until} do
        for {_mode, %{firmware: firmware, device: device}} <- products do
          Fixtures.quarter_metrics_fixture(device, firmware.uuid, until, 120, %{"mem_used_mb" => 1000})
        end

        put_setting(unquote(setting))

        for {mode, %{product: product}} <- products do
          assert :ok = perform_job(ComputeAnomalyBands, %{product_id: product.id})
          assert band_count(product) == Keyword.fetch!(unquote(bands), mode)
        end
      end
    end
  end
end
