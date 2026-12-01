defmodule NervesHub.Workers.ExpireInflightUpdates do
  @moduledoc """
  Every 5 minutes, ends as `:expired` each update that has heard nothing from
  its device for 30 minutes, and records the outcome of each expired or
  abandoned update whose pause has passed without a late report reopening it.

  The work is done by `NervesHub.FirmwareUpdates.expire_inflight_updates/0` and
  `NervesHub.FirmwareUpdates.record_unanswered_outcomes/1`.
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

    _ = FirmwareUpdates.record_unanswered_outcomes(due_by: DateTime.utc_now(:second))

    :ok
  end

  def prod?() do
    Application.get_env(:nerves_hub, :deploy_env) == "prod"
  end
end
