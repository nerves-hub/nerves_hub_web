defmodule NervesHub.Workers.CheckAnomalies do
  @moduledoc """
  Checks devices against the basic anomaly detector's usual ranges
  (`NervesHub.Anomalies.BasicDetector.check/2`), at minutes 5, 20, 35 and 50,
  so the analytics buffer has written out the quarter-hour that just ended.

  Run by cron with no arguments, it queues one job per product whose
  anomalies aren't off, and each of those checks one product. A product never
  has more than one job waiting or running, however long ago it was queued,
  so checks that fall behind don't pile up. Only where analytics is on, since
  the readings are in ClickHouse.

  A ClickHouse error cancels the run rather than retrying it: the next
  quarter-hour's check reads the same two hours and covers it, and an outage
  isn't an error worth reporting for every product.
  """

  use Oban.Worker,
    queue: :anomalies,
    max_attempts: 1,
    unique: [period: :infinity, keys: [:product_id], states: :incomplete]

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.BasicDetector

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"product_id" => product_id}}) do
    case BasicDetector.check(product_id) do
      {:ok, _counts} -> :ok
      {:error, error} -> {:cancel, error}
    end
  end

  def perform(%Oban.Job{}) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      # One at a time: `Oban.insert_all/1` ignores `unique` on the basic
      # engine, and a product's job still waiting from the last run would
      # get another behind it.
      Enum.each(Anomalies.judged_products(), fn product ->
        {:ok, _job} = Oban.insert(new(%{product_id: product.id}))
      end)
    end

    :ok
  end
end
