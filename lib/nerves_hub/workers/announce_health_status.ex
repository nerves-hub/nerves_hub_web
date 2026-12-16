defmodule NervesHub.Workers.AnnounceHealthStatus do
  @moduledoc """
  Announces health status changes saved in a transaction that can't
  announce them itself once it commits
  (`NervesHub.HealthDetections.Status.announce_after_commit/1`).

  A firmware update's outcome is recorded inside its callers' transactions,
  some nested in others, so whoever records it doesn't know when the
  outermost one commits. The job is queued in that transaction, so it runs
  only once it has committed and never for one rolled back. It carries each
  change as it was saved, and announces it as `Status.announce/1` would
  have. Not retried: a second run would record the change twice.
  """

  use Oban.Worker, queue: :health_status, max_attempts: 1

  alias NervesHub.HealthDetections.Status

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"changes" => changes}}) when is_list(changes) do
    changes
    |> Enum.map(&Status.change_from_args/1)
    |> Status.announce()
  end
end
