defmodule NervesHub.Anomalies.RangeRun do
  @moduledoc """
  When a detector last worked out a product's usual ranges, and with which
  version of the product's metrics (`products.anomaly_metrics_version`).

  One row per product and detector, written by
  `NervesHub.Anomalies.record_ranges/3` after each run. A row never goes back
  to an older version, so a run that began before a save and finished after
  it doesn't make the save look undone.
  """
  use Ecto.Schema

  alias NervesHub.Products.Product

  @type t :: %__MODULE__{}

  schema "anomaly_range_runs" do
    belongs_to(:product, Product)
    field(:detector, :string)
    field(:metrics_version, :integer)
    field(:ran_at, :utc_datetime)
  end
end
