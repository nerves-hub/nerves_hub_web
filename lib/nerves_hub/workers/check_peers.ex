defmodule NervesHub.Workers.CheckPeers do
  @moduledoc """
  Compares devices with their peers (`NervesHub.Anomalies.PeersDetector.check/2`)
  once an hour, at minute 10, so the analytics buffer has written out the
  hour that just ended.

  Run by cron with no arguments, it queues one job per product whose anomalies
  aren't off, to check that product, and none where the instance has anomalies
  off (`Anomalies.enabled?/0`). A product never has more than one job waiting
  or running, however long ago it was queued, so checks that fall behind don't
  pile up. Where the platform has no outliers (`Outliers.available?/0`, which
  needs analytics, since the readings are in ClickHouse), it queues none and,
  while anomalies are on, ends each product's open peers episodes itself, so
  none comes back from before once they're on again.

  A ClickHouse error cancels the run rather than retrying it: the next hour's
  check reads the same day and covers it, and an outage isn't an error worth
  reporting for every product.
  """

  use Oban.Worker,
    queue: :anomalies,
    max_attempts: 1,
    unique: [period: :infinity, keys: [:product_id], states: :incomplete]

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.PeersDetector
  alias NervesHub.Insights.Outliers

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"product_id" => product_id}}) do
    case PeersDetector.check(product_id) do
      {:ok, _counts} -> :ok
      # Deleted since the job was queued.
      {:error, :not_found} -> :ok
      {:error, error} -> {:cancel, error}
    end
  end

  def perform(%Oban.Job{}) do
    if Outliers.available?() do
      # One at a time: `Oban.insert_all/1` ignores `unique` on the basic
      # engine, and a product's job still waiting from the last run would
      # get another behind it.
      Enum.each(Anomalies.judged_product_ids(), fn product_id ->
        {:ok, _job} = Oban.insert(new(%{product_id: product_id}))
      end)
    else
      Enum.each(Anomalies.judged_product_ids(), fn product_id ->
        with {:ok, product} <- Anomalies.get_product(product_id), do: Anomalies.end_peers(product)
      end)
    end
  end
end
