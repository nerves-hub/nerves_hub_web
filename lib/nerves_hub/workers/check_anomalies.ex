defmodule NervesHub.Workers.CheckAnomalies do
  @moduledoc """
  Checks devices against the basic anomaly detector's usual ranges
  (`NervesHub.Anomalies.BasicDetector.check/3`), at minutes 5, 20, 35 and 50,
  so the analytics buffer has written out the quarter-hour that just ended.

  Run by cron with no arguments, it queues one job per product whose anomalies
  aren't off, to check that product, and none where the instance has anomalies
  off (`Anomalies.enabled?/0`). A product never has more than one job waiting
  or running, however long ago it was queued, so checks that fall behind don't
  pile up. Only where analytics is on, since the readings are in ClickHouse.

  Each job reads its product's mode as it runs, and raises anomalies only
  where the instance's setting lets the basic detector
  (`BasicDetector.raises_in?/1`). Elsewhere it still judges the anomalies the
  detector already has open there, until they end, and does nothing once
  there are none.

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
    case Anomalies.get_product(product_id) do
      {:ok, product} ->
        case BasicDetector.check(product.id, DateTime.utc_now(), raise: BasicDetector.raises_in?(product.anomalies)) do
          {:ok, _counts} -> :ok
          {:error, error} -> {:cancel, error}
        end

      # Deleted since the job was queued.
      {:error, :not_found} ->
        :ok
    end
  end

  def perform(%Oban.Job{}) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      # One at a time: `Oban.insert_all/1` ignores `unique` on the basic
      # engine, and a product's job still waiting from the last run would
      # get another behind it.
      Enum.each(Anomalies.judged_product_ids(), fn product_id ->
        {:ok, _job} = Oban.insert(new(%{product_id: product_id}))
      end)
    end

    :ok
  end
end
