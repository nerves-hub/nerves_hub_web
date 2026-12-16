defmodule NervesHub.Workers.CheckUpdateFailures do
  @moduledoc """
  Ends, every five minutes, the failing updates detections whose device has
  nothing left to take.

  A device has nothing left to take when its group's release is the firmware
  it runs, or when it left the group that sent the failing update
  (`NervesHub.HealthDetections.UpdateFailureDetector.reset_settled/1`).
  Everything else about failing updates moves as each update's outcome is
  recorded, so this only reads the open ones.
  """

  use Oban.Worker,
    queue: :health_detections,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias NervesHub.HealthDetections.UpdateFailureDetector

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    _ended = UpdateFailureDetector.reset_settled()
    :ok
  end
end
