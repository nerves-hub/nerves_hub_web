defmodule NervesHub.Workers.ComputeAnomalyBands do
  @moduledoc """
  Works out the basic anomaly detector's usual ranges
  (`NervesHub.Anomalies.BasicDetector.compute_bands/2`), at 03:00 and 15:00
  UTC, and for one product as it's switched on or put into preview
  (`NervesHub.Anomalies.switch/2`, `NervesHub.Anomalies.set_preview/2`).

  Run by cron with no arguments, it queues one job per product whose
  anomalies aren't off, and each of those works out one product's ranges.
  Only where analytics is on, since the ranges are read from and written to
  ClickHouse.

  A ClickHouse error cancels the run rather than retrying it: the ranges from
  the last refresh stay, and the next refresh replaces them.
  """

  use Oban.Worker,
    queue: :anomalies,
    max_attempts: 1,
    unique: [keys: [:product_id], states: :incomplete]

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.BasicDetector

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"product_id" => product_id}}) do
    case BasicDetector.compute_bands(product_id) do
      :ok -> :ok
      {:error, error} -> {:cancel, error}
    end
  end

  def perform(%Oban.Job{}) do
    _jobs =
      if Application.get_env(:nerves_hub, :analytics_enabled) do
        Anomalies.judged_products()
        |> Enum.map(&new(%{product_id: &1.id}))
        |> Oban.insert_all()
      end

    :ok
  end
end
