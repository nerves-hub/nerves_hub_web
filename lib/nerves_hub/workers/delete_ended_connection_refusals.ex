defmodule NervesHub.Workers.DeleteEndedConnectionRefusals do
  @moduledoc """
  Deletes the records of devices that stopped being refused a connection
  without ever connecting.

  Runs hourly. One whose notification is still up is kept, so the device can
  take it back by connecting. The work is done by
  `NervesHub.Devices.ConnectionRefusals.delete_ended/1`.
  """

  use Oban.Worker,
    queue: :cleanup,
    max_attempts: 1,
    unique: [states: [:available, :scheduled, :executing, :suspended, :retryable]]

  alias NervesHub.Devices.ConnectionRefusals

  @impl Oban.Worker
  def perform(_) do
    _ = ConnectionRefusals.delete_ended()
    :ok
  end
end
