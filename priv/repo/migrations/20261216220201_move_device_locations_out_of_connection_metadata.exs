defmodule NervesHub.Repo.Migrations.MoveDeviceLocationsOutOfConnectionMetadata do
  @moduledoc """
  Copies the location each connection row holds in its metadata into
  `latest_device_locations`, then takes it out of the metadata, so devices
  that stay connected through the deploy keep their location.

  A location is copied as of when its connection was established, which is
  when the geo extension asks for it, and through the same
  `latest_device_locations_record/4` the trigger uses, which never writes over
  a newer row. A location a node on the previous release writes while this
  runs is moved by the trigger, so it isn't lost between the copy and the
  clean-up.

  Devices are taken a batch at a time, each statement committing on its own,
  so a connection row is locked only for its own batch's clean-up rather than
  for the whole copy. A run cut short does the rest when it runs again.

  It reads and writes tables by name, through this migration's repo, and uses
  no application module, so it keeps working as the code changes.
  """
  use Ecto.Migration

  @disable_ddl_transaction true

  @batch_size 1000

  @timeout to_timeout(minute: 1)

  def up() do
    move_after(0)
  end

  def down(), do: :ok

  defp move_after(device_id) do
    %{rows: [[last_device_id]]} =
      repo().query!(
        """
        SELECT max(device_id) FROM (
          SELECT device_id FROM latest_device_connections
          WHERE device_id > $1
          ORDER BY device_id
          LIMIT $2
        ) AS batch
        """,
        [device_id, @batch_size],
        timeout: @timeout
      )

    if last_device_id do
      repo().query!(
        """
        SELECT latest_device_locations_record(device_id, id, metadata -> 'location', established_at)
        FROM latest_device_connections
        WHERE device_id > $1 AND device_id <= $2
          AND jsonb_typeof(metadata -> 'location') = 'object'
        """,
        [device_id, last_device_id],
        timeout: @timeout
      )

      repo().query!(
        """
        UPDATE latest_device_connections
        SET metadata = metadata - 'location'
        WHERE device_id > $1 AND device_id <= $2
          AND metadata ? 'location'
        """,
        [device_id, last_device_id],
        timeout: @timeout
      )

      move_after(last_device_id)
    else
      :ok
    end
  end
end
