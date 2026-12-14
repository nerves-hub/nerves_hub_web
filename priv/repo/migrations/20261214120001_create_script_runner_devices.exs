defmodule NervesHub.Repo.Migrations.CreateScriptRunnerDevices do
  use Ecto.Migration

  def change() do
    # One row per targeted device, inserted at `pending` when the run is created.
    create table(:script_runner_devices) do
      add(:script_runner_id, references(:script_runners, on_delete: :delete_all), null: false)
      add(:device_id, references(:devices, on_delete: :delete_all), null: false)

      add(:status, :string, null: false, default: "pending")
      add(:output, :text)

      add(:started_at, :utc_datetime_usec)

      # Set just before sending. A stuck row is re-dispatched only if this is null.
      add(:sent_at, :utc_datetime_usec)

      add(:finished_at, :utc_datetime_usec)

      # When retention cleared `output`, to tell removed output from none.
      add(:output_expired_at, :utc_datetime_usec)

      timestamps()
    end

    # Also serves recording one device's result and the run's delete cascade.
    create(unique_index(:script_runner_devices, [:script_runner_id, :device_id]))

    # Dispatch claims pending rows in `id` order; status counts use the first two
    # columns.
    create(index(:script_runner_devices, [:script_runner_id, :status, :id]))

    # For the cascade when a device is hard deleted.
    create(index(:script_runner_devices, [:device_id]))

    # For output retention; partial, since cleared rows never match again.
    create(index(:script_runner_devices, [:finished_at], where: "output IS NOT NULL"))
  end
end
