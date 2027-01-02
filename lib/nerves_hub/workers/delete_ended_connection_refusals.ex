defmodule NervesHub.Workers.DeleteEndedConnectionRefusals do
  @moduledoc """
  Deletes the records of refused connections that stopped over a day ago.

  Runs hourly. One that names a device is kept while its notification is up, so
  the device can take it back by connecting, and one that names none takes its
  notification with it. The work is done by
  `NervesHub.Devices.ConnectionRefusals.delete_ended/1`.
  """

  use Oban.Worker,
    queue: :cleanup,
    max_attempts: 1,
    unique: [states: [:available, :scheduled, :executing, :suspended, :retryable]]

  alias NervesHub.Devices.ConnectionRefusals

  @impl Oban.Worker
  def perform(_), do: ConnectionRefusals.delete_ended()
end
