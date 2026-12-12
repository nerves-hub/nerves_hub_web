defmodule NervesHub.Workers.ComputeAnomalyBands do
  @moduledoc """
  Works out the basic anomaly detector's usual ranges
  (`NervesHub.Anomalies.BasicDetector.compute_bands/2`), at 03:00 and 15:00
  UTC, and for one product as it's switched on or put into preview
  (`NervesHub.Anomalies.switch/2`, `NervesHub.Anomalies.set_preview/2`), or
  its metrics are saved (`NervesHub.Anomalies.save_metrics/3`).

  Run by cron with no arguments, it queues one job per product whose anomalies
  aren't off, to work out that product's ranges, and none where the instance
  has anomalies off (`Anomalies.enabled?/0`). A product never has more than
  one such job waiting or running, however long ago it was queued. Only where
  analytics is on, since the ranges are read from and written to ClickHouse.

  A save queues a job with the product's new `metrics_version`, unique on
  both, so a save while a refresh is running still gets a run of its own.
  The cron's job for a product isn't queued while a save's is waiting.

  Each job reads its product's mode and metrics as it runs, and works out
  ranges with the product's current version, and only where the instance's
  setting lets the basic detector raise anomalies
  (`BasicDetector.raises_in?/1`). A save's job that finds the product saved
  again since does nothing: the newer save queued its own. Nothing else reads
  the ranges: the anomalies it has open elsewhere are judged against the
  ranges they kept.

  A ClickHouse error cancels the run rather than retrying it: the ranges from
  the last refresh stay, and the next refresh replaces them.
  """

  use Oban.Worker,
    queue: :anomalies,
    max_attempts: 1,
    unique: [period: :infinity, keys: [:product_id, :metrics_version], states: :incomplete]

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.BasicDetector

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"product_id" => product_id} = args}) do
    with {:ok, product} <- Anomalies.get_product(product_id),
         true <- BasicDetector.raises_in?(product.anomalies),
         false <- saved_since?(product, args) do
      case BasicDetector.compute_bands(product) do
        :ok -> :ok
        {:error, error} -> {:cancel, error}
      end
    else
      # Deleted since the job was queued, the detector can't raise there, or
      # a newer save queued its own job.
      _skipped -> :ok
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

  defp saved_since?(product, %{"metrics_version" => version}), do: product.anomaly_metrics_version > version
  defp saved_since?(_product, _args), do: false
end
