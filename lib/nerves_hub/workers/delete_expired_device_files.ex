defmodule NervesHub.Workers.DeleteExpiredDeviceFiles do
  @moduledoc """
  Deletes the device files and records that have been kept for long enough
  (`NervesHub.DeviceFiles.delete_expired/0`). Runs hourly.
  """
  use Oban.Worker,
    queue: :cleanup,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias NervesHub.DeviceFiles

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    %{files: files, records: records} = DeviceFiles.delete_expired()

    if files + records > 0 do
      Logger.info("Deleted #{files} device files and #{records} records of files that failed or were refused")
    end

    :ok
  end
end
