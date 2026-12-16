defmodule NervesHub.Workers.CheckAlarms do
  @moduledoc """
  Confirms, ends and clears alarm detections as they fall due
  (`NervesHub.HealthDetections.AlarmDetector.check/1`), every minute.

  Raises and clears are recorded as they arrive, so this only moves on the
  ones that waited: a suspected alarm still raised once its product's
  `confirm_minutes` have passed, and an alarm that has stayed clear for its
  `clear_minutes`. One run settles every product, since what's due across
  them all is a short list. Alarms are kept in PostgreSQL, so this runs with
  analytics off too.
  """

  use Oban.Worker,
    queue: :health_detections,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias NervesHub.HealthDetections.AlarmDetector

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    {:ok, _counts} = AlarmDetector.check()
    :ok
  end
end
