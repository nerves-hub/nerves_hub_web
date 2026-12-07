defmodule NervesHub.Repo.Migrations.RenameInflightUpdatesToDeviceUpdateAttempts do
  @moduledoc """
  `inflight_updates` becomes `device_update_attempts`, and an attempt's row
  outlives its update.

  A device can now have many rows, one per attempt, so the unique index on
  `device_id` only covers the attempts still in progress: a device has at most
  one of those, which is what makes the row a lock. A plain index on
  `device_id` covers the rest, for deleting a device and reading its history.

  Nodes still on the previous release keep reading and writing
  `inflight_updates` until they are replaced, so it stays, as a view of the
  attempts in progress. That is all those nodes ever saw, and what they delete
  through it can only be an attempt in progress. The next release drops it.

  A row can already hold an outcome, which the previous release wrote without
  deleting the row and left for its expiry job. That job no longer reaches it,
  so it ends here, at its last update, for retention to delete in time.
  """
  use Ecto.Migration

  # `NervesHub.Devices.DeviceUpdateAttempt.active_statuses/0`, written out so
  # the migration does not change with the code.
  @active "('requested', 'received', 'started', 'downloading', 'updating', 'completed')"

  @old_columns "id, device_id, deployment_id, firmware_id, firmware_uuid, status, priority_queue, progress, inserted_at, updated_at"

  def up() do
    execute("ALTER TABLE inflight_updates RENAME TO device_update_attempts")
    execute("ALTER SEQUENCE inflight_updates_id_seq RENAME TO device_update_attempts_id_seq")
    execute("ALTER INDEX inflight_updates_pkey RENAME TO device_update_attempts_pkey")
    execute("ALTER INDEX inflight_updates_deployment_id_index RENAME TO device_update_attempts_deployment_id_index")

    for column <- ~w(deployment_id device_id firmware_id) do
      execute(
        "ALTER TABLE device_update_attempts RENAME CONSTRAINT inflight_updates_#{column}_fkey TO device_update_attempts_#{column}_fkey"
      )
    end

    alter table(:device_update_attempts) do
      # The default is for rows the previous release inserts through the view;
      # this release writes a UUIDv7.
      add(:uuid, :uuid, null: false, default: fragment("gen_random_uuid()"))
      add(:ended_at, :utc_datetime)
      add(:reason, :text)
      add(:source_firmware_uuid, :uuid)
    end

    execute("UPDATE device_update_attempts SET ended_at = updated_at WHERE status NOT IN #{@active}")

    drop(index(:device_update_attempts, [:device_id], name: :inflight_updates_device_id_index))

    create(
      unique_index(:device_update_attempts, [:device_id],
        name: :device_update_attempts_active_device_id_index,
        where: "status IN #{@active}"
      )
    )

    create(index(:device_update_attempts, [:device_id]))
    create(unique_index(:device_update_attempts, [:uuid]))
    create(index(:device_update_attempts, [:firmware_id]))
    create(index(:device_update_attempts, [:ended_at], where: "ended_at IS NOT NULL"))

    execute("""
    CREATE VIEW inflight_updates AS
    SELECT #{@old_columns}
    FROM device_update_attempts
    WHERE status IN #{@active}
    """)
  end

  def down() do
    execute("DROP VIEW inflight_updates")

    # The previous release expects one row per device at most.
    execute("DELETE FROM device_update_attempts WHERE status NOT IN #{@active}")

    drop(index(:device_update_attempts, [:ended_at]))
    drop(index(:device_update_attempts, [:firmware_id]))
    drop(index(:device_update_attempts, [:uuid]))
    drop(index(:device_update_attempts, [:device_id]))
    drop(index(:device_update_attempts, [:device_id], name: :device_update_attempts_active_device_id_index))
    create(unique_index(:device_update_attempts, [:device_id], name: :inflight_updates_device_id_index))

    alter table(:device_update_attempts) do
      remove(:source_firmware_uuid)
      remove(:reason)
      remove(:ended_at)
      remove(:uuid)
    end

    for column <- ~w(deployment_id device_id firmware_id) do
      execute(
        "ALTER TABLE device_update_attempts RENAME CONSTRAINT device_update_attempts_#{column}_fkey TO inflight_updates_#{column}_fkey"
      )
    end

    execute("ALTER INDEX device_update_attempts_deployment_id_index RENAME TO inflight_updates_deployment_id_index")
    execute("ALTER INDEX device_update_attempts_pkey RENAME TO inflight_updates_pkey")
    execute("ALTER SEQUENCE device_update_attempts_id_seq RENAME TO inflight_updates_id_seq")
    execute("ALTER TABLE device_update_attempts RENAME TO inflight_updates")
  end
end
