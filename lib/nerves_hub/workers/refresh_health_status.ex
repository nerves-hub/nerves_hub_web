defmodule NervesHub.Workers.RefreshHealthStatus do
  @moduledoc """
  Works out again the health status of a product's devices after something
  changed what counts in it (`NervesHub.HealthDetections.Status`).

  Queued when its health status settings are saved, its anomalies or
  outliers are switched on or off, or saving its anomaly metrics ends
  anomalies on metrics it no longer watches. Only the devices whose status
  could change are read: those with a detection open, or one counting
  toward their status. They're done 500 at a time, each batch in a
  transaction of its own. A product has at most one job waiting, and one
  queued while another runs reads what the first committed.
  """

  use Oban.Worker,
    queue: :health_detections,
    max_attempts: 3,
    unique: [period: :infinity, keys: [:product_id], states: [:available, :scheduled, :retryable]]

  alias NervesHub.HealthDetections.Status

  @chunk 500

  @doc "Queues a refresh of `product_id`'s devices, unless one is already waiting."
  @spec enqueue(pos_integer()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(product_id), do: %{product_id: product_id} |> new() |> Oban.insert()

  @doc """
  Queues a refresh of `product_id`'s devices when what counts in it
  `changed?`, for a `with` chain in the transaction that changed it.
  """
  @spec enqueue_if(pos_integer(), boolean()) :: :ok | {:error, term()}
  def enqueue_if(product_id, true) do
    with {:ok, _job} <- enqueue(product_id), do: :ok
  end

  def enqueue_if(_product_id, false), do: :ok

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"product_id" => product_id}}) do
    product_id
    |> Status.product_device_ids()
    |> Enum.chunk_every(@chunk)
    |> Enum.each(&Status.refresh/1)
  end
end
