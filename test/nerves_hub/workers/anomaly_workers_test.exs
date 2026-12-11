defmodule NervesHub.Workers.AnomalyWorkersTest do
  use NervesHub.DataCase, async: true
  use Mimic

  alias NervesHub.AnalyticsRepo
  alias NervesHub.Fixtures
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

    test "cancels a run for a product that's gone" do
      assert {:cancel, :not_found} = perform_job(CheckPeers, %{product_id: -1})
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

      test "cancels a run ClickHouse fails", %{products: products} do
        stub(AnalyticsRepo, :query, fn _sql, _params, _opts -> {:error, %Ch.Error{message: "down"}} end)

        assert {:cancel, %Ch.Error{}} = perform_job(unquote(worker), %{product_id: products.on.id})
      end
    end
  end
end
