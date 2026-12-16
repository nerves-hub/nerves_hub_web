defmodule NervesHub.Workers.CheckFlapping do
  @moduledoc """
  Looks for flapping connections (`NervesHub.HealthDetections.FlappingDetector.check/2`)
  every five minutes.

  Run by cron with no arguments, it queues one job per product that has
  flapping on and devices (`HealthDetections.flapping_product_ids/0`), and
  none where analytics is off (`HealthDetections.available?/0`), since drops
  are read from connection history. A product never has more than one job
  waiting or running, however long ago it was queued, so checks that fall
  behind don't pile up.

  A ClickHouse error cancels the run rather than retrying it: the next check
  reads the same window and covers it, and an outage isn't an error worth
  reporting for every product.
  """

  use Oban.Worker,
    queue: :health_detections,
    max_attempts: 1,
    unique: [period: :infinity, keys: [:product_id], states: :incomplete]

  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.FlappingDetector
  alias NervesHub.Workers.PerProduct

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"product_id" => product_id}}) do
    case FlappingDetector.check(product_id) do
      {:ok, _counts} -> :ok
      # Deleted since the job was queued.
      {:error, :not_found} -> :ok
      {:error, error} -> {:cancel, error}
    end
  end

  def perform(%Oban.Job{}) do
    if HealthDetections.available?() do
      PerProduct.queue(__MODULE__, HealthDetections.flapping_product_ids())
    else
      :ok
    end
  end
end
