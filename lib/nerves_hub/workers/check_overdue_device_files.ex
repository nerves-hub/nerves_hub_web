defmodule NervesHub.Workers.CheckOverdueDeviceFiles do
  @moduledoc """
  Settles the uploads that have had long enough, for devices that sent a file and
  went quiet before saying so (`NervesHub.DeviceFiles.check_overdue/0`).

  Runs every five minutes.
  """
  use Oban.Worker,
    queue: :device_files,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias NervesHub.DeviceFiles

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    %{unanswered: unanswered} = DeviceFiles.check_overdue()

    if unanswered > 0 do
      Logger.warning("Storage didn't answer for #{unanswered} device files that are due to be checked")
    end

    :ok
  end
end
