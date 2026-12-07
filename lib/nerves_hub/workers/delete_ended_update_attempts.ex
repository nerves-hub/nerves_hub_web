defmodule NervesHub.Workers.DeleteEndedUpdateAttempts do
  @moduledoc """
  Deletes the firmware update attempts that ended more than
  `UPDATE_ATTEMPTS_DAYS_TO_KEEP` days ago.

  Runs hourly and keeps 365 days by default. An attempt still in progress is
  never deleted, however old. The work is done by
  `NervesHub.FirmwareUpdates.delete_ended_attempts/1`.
  """

  use Oban.Worker,
    queue: :cleanup,
    max_attempts: 1,
    unique: [states: [:available, :scheduled, :executing, :suspended, :retryable]]

  alias NervesHub.FirmwareUpdates

  require Logger

  @impl Oban.Worker
  def perform(_) do
    before = DateTime.add(DateTime.utc_now(), -days_to_keep(), :day)

    count = FirmwareUpdates.delete_ended_attempts(before)

    if count > 0 do
      Logger.info("Deleted #{count} ended update attempts")
    end

    :ok
  end

  defp days_to_keep(), do: Application.get_env(:nerves_hub, :update_attempts_days_to_keep, 365)
end
