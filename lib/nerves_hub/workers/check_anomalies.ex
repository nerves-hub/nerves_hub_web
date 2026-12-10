defmodule NervesHub.Workers.CheckAnomalies do
  @moduledoc """
  Checks devices against the basic anomaly detector's usual ranges
  (`NervesHub.Anomalies.BasicDetector.check/2`), at minutes 5, 20, 35 and 50,
  so the analytics buffer has written out the quarter-hour that just ended.

  Run by cron with no arguments, it queues one job per product whose
  anomalies aren't off, and each of those checks one product. Only where
  analytics is on, since the readings are in ClickHouse.

  A ClickHouse error cancels the run rather than retrying it: the next
  quarter-hour's check reads the same two hours and covers it, and an outage
  isn't an error worth reporting for every product.
  """

  use Oban.Worker,
    queue: :anomalies,
    max_attempts: 1,
    unique: [keys: [:product_id], states: :incomplete]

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
    _jobs =
      if Application.get_env(:nerves_hub, :analytics_enabled) do
        Anomalies.judged_products()
        |> Enum.map(&new(%{product_id: &1.id}))
        |> Oban.insert_all()
      end

    :ok
  end
end
