defmodule NervesHub.Workers.OpenAlarmDetections do
  @moduledoc """
  Opens an alarm detection for each alarm a product's devices have raised
  that has none, once a save of its alarm settings may have stopped
  ignoring one (`NervesHub.HealthDetections.AlarmDetector.open_raised/2`).

  Queued in the transaction that saved them, so it reads what they
  committed. A product has at most one job waiting, and one queued while
  another runs reads what the second save committed.
  """

  use Oban.Worker,
    queue: :health_detections,
    max_attempts: 3,
    unique: [period: :infinity, keys: [:product_id], states: [:available, :scheduled, :retryable]]

  alias NervesHub.HealthDetections.AlarmDetector

  @doc """
  Queues the job for `product_id` when its rules `changed?`, unless one is
  already waiting, for a `with` chain in the transaction that changed them.
  """
  @spec enqueue_if(pos_integer(), boolean()) :: :ok | {:error, term()}
  def enqueue_if(product_id, true) do
    with {:ok, _job} <- %{product_id: product_id} |> new() |> Oban.insert(), do: :ok
  end

  def enqueue_if(_product_id, false), do: :ok

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"product_id" => product_id}}) do
    {:ok, _opened} = AlarmDetector.open_raised(product_id)
    :ok
  end
end
