defmodule NervesHub.Workers.AnomalyWorkersTest do
  use NervesHub.DataCase, async: true
  use Mimic

  alias NervesHub.AnalyticsRepo
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Fixtures
  alias NervesHub.Insights.Outliers
  alias NervesHub.Products.Product
  alias NervesHub.Workers.CheckAnomalies
  alias NervesHub.Workers.CheckPeers
  alias NervesHub.Workers.ComputeAnomalyBands

  setup do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)

    products =
      for mode <- [:off, :preview, :on], into: %{} do
        product = Fixtures.product_fixture(user, org, %{name: "#{mode}"})
        {mode, product |> Product.anomalies_changeset(mode) |> Repo.update!()}
      end

    %{products: products}
  end

  describe "CheckPeers" do
    test "queues a job for each product that isn't off", %{products: products} do
      assert :ok = perform_job(CheckPeers, %{})

      assert_enqueued(worker: CheckPeers, args: %{product_id: products.preview.id})
      assert_enqueued(worker: CheckPeers, args: %{product_id: products.on.id})
      refute_enqueued(worker: CheckPeers, args: %{product_id: products.off.id})
    end

    test "queues no second job for a product while its first is waiting, however long", %{products: products} do
      assert :ok = perform_job(CheckPeers, %{})

      # A run that's still working through every product's job when the next
      # one is due. (Both runs would otherwise share the transaction's `now()`
      # as `scheduled_at`, and a unique index would hide a second.)
      an_hour_ago = DateTime.add(DateTime.utc_now(), -1, :hour)
      Repo.update_all(Oban.Job, set: [inserted_at: an_hour_ago, scheduled_at: an_hour_ago])
      assert :ok = perform_job(CheckPeers, %{})

      assert [_one] = all_enqueued(worker: CheckPeers, args: %{product_id: products.on.id})
    end

    @tag :tmp_dir
    test "with no outliers on the platform, queues nothing and ends the open episodes", %{
      products: products,
      tmp_dir: tmp_dir
    } do
      product = Repo.preload(products.on, :org)
      user = Fixtures.user_fixture()
      org_key = Fixtures.org_key_fixture(product.org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(product.org, product, firmware)
      {:ok, %{id: id}} = Anomalies.suspect(product.id, peers_episode(device, firmware))

      stub(Outliers, :available?, fn -> false end)

      assert :ok = perform_job(CheckPeers, %{})

      refute_enqueued(worker: CheckPeers)
      assert %Anomaly{end_reason: :switched_off} = Repo.get!(Anomaly, id)
    end

    @tag :tmp_dir
    test "cancels a run ClickHouse fails", %{products: products, tmp_dir: tmp_dir} do
      product = Repo.preload(products.on, :org)
      user = Fixtures.user_fixture()
      org_key = Fixtures.org_key_fixture(product.org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      for _ <- 1..10, do: Fixtures.device_fixture(product.org, product, firmware)

      stub(AnalyticsRepo, :all, fn _query -> raise Ch.Error, message: "down" end)
      stub(AnalyticsRepo, :all, fn _query, _opts -> raise Ch.Error, message: "down" end)

      assert {:cancel, %Ch.Error{}} = perform_job(CheckPeers, %{product_id: product.id})
    end

    test "does nothing for a product deleted since its job was queued" do
      assert :ok = perform_job(CheckPeers, %{product_id: -1})
    end
  end

  for worker <- [CheckAnomalies, ComputeAnomalyBands] do
    describe "#{inspect(worker)}" do
      test "queues a job for each product that isn't off", %{products: products} do
        assert :ok = perform_job(unquote(worker), %{})

        assert_enqueued(worker: unquote(worker), args: %{product_id: products.preview.id})
        assert_enqueued(worker: unquote(worker), args: %{product_id: products.on.id})
        refute_enqueued(worker: unquote(worker), args: %{product_id: products.off.id})
      end

      test "queues no second job for a product while its first is waiting, however long", %{products: products} do
        assert :ok = perform_job(unquote(worker), %{})

        # A run that's still working through every product's job when the
        # next one is due. (Both runs would otherwise share the transaction's
        # `now()` as `scheduled_at`, and a unique index would hide a second.)
        an_hour_ago = DateTime.add(DateTime.utc_now(), -1, :hour)
        Repo.update_all(Oban.Job, set: [inserted_at: an_hour_ago, scheduled_at: an_hour_ago])
        assert :ok = perform_job(unquote(worker), %{})

        assert [_one] = all_enqueued(worker: unquote(worker), args: %{product_id: products.on.id})
      end

      test "cancels a run ClickHouse fails", %{products: products} do
        stub(AnalyticsRepo, :query, fn _sql, _params, _opts -> {:error, %Ch.Error{message: "down"}} end)

        assert {:cancel, %Ch.Error{}} = perform_job(unquote(worker), %{product_id: products.on.id})
      end
    end
  end

  describe "ComputeAnomalyBands after a save" do
    setup %{products: products} do
      user = Fixtures.user_fixture()
      %{product: products.on, user: user}
    end

    test "does nothing once a newer save has queued its own", %{product: product, user: user} do
      {:ok, product} =
        Anomalies.save_metrics(product, [%{key: "cpu_usage_percent", resolution: 1.0, min_change: 5.0}], user)

      {:ok, product} =
        Anomalies.save_metrics(product, [%{key: "cpu_usage_percent", resolution: 1.0, min_change: 9.0}], user)

      reject(&AnalyticsRepo.query/3)
      assert :ok = perform_job(ComputeAnomalyBands, %{product_id: product.id, metrics_version: 1})
    end

    test "works out the ranges for the save it was queued by", %{product: product, user: user} do
      {:ok, product} =
        Anomalies.save_metrics(product, [%{key: "cpu_usage_percent", resolution: 1.0, min_change: 5.0}], user)

      expect(AnalyticsRepo, :query, fn _sql, params, _opts ->
        assert List.last(params) == 1
        {:ok, %{rows: []}}
      end)

      assert :ok = perform_job(ComputeAnomalyBands, %{product_id: product.id, metrics_version: 1})
    end

    test "the cron's job isn't queued while a save's job is waiting", %{product: product, user: user} do
      {:ok, product} =
        Anomalies.save_metrics(product, [%{key: "cpu_usage_percent", resolution: 1.0, min_change: 5.0}], user)

      assert :ok = perform_job(ComputeAnomalyBands, %{})

      assert [%{args: %{"metrics_version" => 1}}] =
               all_enqueued(worker: ComputeAnomalyBands, args: %{product_id: product.id})
    end
  end

  defp peers_episode(device, firmware) do
    now = DateTime.utc_now(:second)

    %{
      device_id: device.id,
      key: "cpu_temp",
      direction: :up,
      detector: "peers",
      detector_version: "1",
      started_at: DateTime.add(now, -3, :hour),
      detected_at: DateTime.add(now, -3, :hour),
      usual_low: 40.0,
      typical: 46.0,
      usual_high: 52.0,
      latest: 70.0,
      latest_at: DateTime.add(now, -1, :hour),
      peak: 70.0,
      last_outside_at: DateTime.add(now, -1, :hour),
      firmware_uuid: firmware.uuid,
      metadata: %{"family" => "temperature", "group_devices" => 13}
    }
  end
end
