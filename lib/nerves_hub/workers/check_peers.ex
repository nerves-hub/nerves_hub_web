defmodule NervesHub.Workers.CheckPeers do
  @moduledoc """
  Compares devices with their peers (`NervesHub.Anomalies.PeersDetector.check/2`)
  once an hour, at minute 10, so the analytics buffer has written out the
  hour that just ended.

  Run by cron with no arguments, it queues one job per product whose
  anomalies aren't off, and each of those checks one product. Only where
  analytics is on, since the readings are in ClickHouse.

  A ClickHouse error cancels the run rather than retrying it: the next hour's
  check reads the same day and covers it, and an outage isn't an error worth
  reporting for every product.
  """

  use Oban.Worker,
    queue: :anomalies,
    max_attempts: 1,
    unique: [keys: [:product_id], states: :incomplete]

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.PeersDetector

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"product_id" => product_id}}) do
    case PeersDetector.check(product_id) do
      {:ok, _counts} -> :ok
      {:error, :not_found} -> {:cancel, :not_found}
      {:error, error} -> {:cancel, error}
    end
  end

  def perform(%Oban.Job{}) do
    _jobs =
      if Application.get_env(:nerves_hub, :analytics_enabled) do
        Anomalies.judged_product_ids()
        |> Enum.map(&new(%{product_id: &1}))
        |> Oban.insert_all()
      end

    :ok
  end
end
