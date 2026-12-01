defmodule NervesHub.Workers.ExpireInflightUpdates do
  @moduledoc """
  Every 5 minutes, ends as `:expired` each update that has heard nothing from
  its device for 30 minutes.

  The work is done by `NervesHub.FirmwareUpdates.expire_inflight_updates/0`.
  """

  use Oban.Worker,
    queue: :cleanup,
    max_attempts: 1

  alias NervesHub.FirmwareUpdates

  require Logger

  @impl Oban.Worker
  def perform(_) do
    count = FirmwareUpdates.expire_inflight_updates()

    if count > 0 && prod?() do
      Logger.info("Expired #{count} inflight updates")
    end

    :ok
  end

  def prod?() do
    Application.get_env(:nerves_hub, :deploy_env) == "prod"
  end
end
