defmodule NervesHub.Workers.AnomalyWorkersTest do
  use NervesHub.DataCase, async: true
  use Mimic

  alias NervesHub.AnalyticsRepo
  alias NervesHub.Fixtures
  alias NervesHub.Products.Product
  alias NervesHub.Workers.CheckAnomalies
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
