defmodule NervesHub.Devices.ProductMetricKey do
  @moduledoc """
  A metric name a product's devices have reported, and the day one last did.

  Written only by `NervesHub.Devices.MetricKeys`, which explains what the rows
  are for and when they are written.
  """

  use Ecto.Schema

  alias NervesHub.Products.Product

  @type t :: %__MODULE__{}

  @primary_key false
  schema "product_metric_keys" do
    belongs_to(:product, Product, primary_key: true)

    field(:key, :string, primary_key: true)
    field(:last_reported_on, :date)
  end
end
