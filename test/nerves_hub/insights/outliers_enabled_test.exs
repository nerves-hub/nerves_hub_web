defmodule NervesHub.Insights.OutliersEnabledTest do
  # Not async: some tests turn outliers or analytics off for the whole node.
  use NervesHub.DataCase, async: false

  alias NervesHub.Fixtures
  alias NervesHub.Insights.Outliers
  alias NervesHub.Products
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  setup do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)

    %{org: org, product: Fixtures.product_fixture(user, org)}
  end

  test "a new product has outliers on", %{product: product} do
    assert product.outliers_enabled
    assert Outliers.enabled_on_platform?()
    assert Outliers.enabled?(product)
  end

  # Existing products get the column's default, not the schema's.
  test "a product saved without the setting has it on", %{org: org} do
    now = DateTime.utc_now(:second)

    {1, [%{id: id}]} =
      Repo.insert_all("products", [%{name: "older", org_id: org.id, inserted_at: now, updated_at: now}],
        returning: [:id]
      )

    assert Repo.get!(Product, id).outliers_enabled
  end

  test "a product can turn them off for itself", %{product: product} do
    {:ok, product} = Products.update_product(product, %{outliers_enabled: false})

    refute Outliers.enabled?(product)
  end

  describe "with outliers off for the platform" do
    setup do
      Application.put_env(:nerves_hub, :outliers_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :outliers_enabled, true) end)
    end

    test "no product has them, whatever its own setting", %{product: product} do
      refute Outliers.enabled_on_platform?()
      assert product.outliers_enabled
      refute Outliers.enabled?(product)
    end
  end

  describe "without analytics" do
    setup do
      Application.put_env(:nerves_hub, :analytics_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :analytics_enabled, true) end)
    end

    test "no product has them, since there is nothing to find them in", %{product: product} do
      assert Outliers.enabled_on_platform?()
      refute Outliers.enabled?(product)
    end
  end
end
