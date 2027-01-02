defmodule NervesHub.Workers.DeleteDeviceFiles do
  @moduledoc """
  Deletes what storage has for device files whose records are gone, or whose
  upload failed (`NervesHub.DeviceFiles`).

  Takes many keys, since a device that's permanently deleted may have thousands.
  One with nothing under it is fine, so a retry starts over from the first.
  """
  use Oban.Worker,
    queue: :delete_file,
    max_attempts: 10

  alias NervesHub.Uploads

  @keys_per_job 100

  @doc "How many keys one job deletes."
  def keys_per_job(), do: @keys_per_job

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"keys" => keys}}) do
    Enum.reduce_while(keys, :ok, fn key, :ok ->
      case Uploads.delete(key) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end
end
