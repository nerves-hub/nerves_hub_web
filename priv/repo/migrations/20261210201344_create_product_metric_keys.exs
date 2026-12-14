defmodule NervesHub.Repo.Migrations.CreateProductMetricKeys do
  use Ecto.Migration

  def change() do
    # The metric names a product's devices have reported in the last 30 days,
    # besides the default set, so `NervesHub.Devices.MetricKeys` can hold a
    # product to a limit on how many it has without asking ClickHouse.
    #
    # One row per product and name. A product whose devices report only the
    # default names has none, and one whose firmware reports a stable set has
    # each row written about once a day.
    #
    # No backfill. A product's names are counted from the first report after
    # this ships.
    create table(:product_metric_keys, primary_key: false) do
      # The primary key leads with the product, which is how every query
      # reaches this table, so it is also the foreign key's index.
      add(:product_id, references(:products, on_delete: :delete_all), primary_key: true, null: false)
      add(:key, :text, primary_key: true, null: false)

      # The day a device in the product last reported the name, by the
      # server's clock. A name holds its place for 30 days after this, as long
      # as ClickHouse keeps its readings.
      add(:last_reported_on, :date, null: false)
    end
  end
end
