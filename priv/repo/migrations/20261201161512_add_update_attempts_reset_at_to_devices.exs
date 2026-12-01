defmodule NervesHub.Repo.Migrations.AddUpdateAttemptsResetAtToDevices do
  @moduledoc """
  A device's failed updates are counted from `device_update_attempts`, back to
  `update_attempts_reset_at`, rather than kept as timestamps in
  `update_attempts`.

  Every device starts counting afresh from this migration. The column takes the
  time it runs as a default, which Postgres stores once rather than writing every
  row, and the default then goes, so a device added later starts with none.

  Nodes still on the previous release keep reading and writing
  `update_attempts`, so it stays, and this release empties it wherever it sets
  `update_attempts_reset_at`. The next release drops it.
  """
  use Ecto.Migration

  def up() do
    alter table(:devices) do
      add(:update_attempts_reset_at, :utc_datetime, default: fragment("timezone('utc', now())"))
    end

    execute("ALTER TABLE devices ALTER COLUMN update_attempts_reset_at DROP DEFAULT")
  end

  def down() do
    alter table(:devices) do
      remove(:update_attempts_reset_at)
    end
  end
end
