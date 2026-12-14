defmodule NervesHub.Repo.Migrations.CreateDeviceComponentUpdates do
  use Ecto.Migration

  # Some constraints and indexes are named, since the names Ecto would give
  # them are past the 63 characters Postgres keeps.
  def change() do
    # One artifact of a release, as sent to one device. Its `uuid` is the
    # `update_id` the device is sent and reports with (docs/components.md).
    create table(:device_component_updates) do
      add(:uuid, :uuid, null: false)
      add(:device_id, references(:devices, on_delete: :delete_all), null: false)

      add(
        :deployment_release_id,
        references(:deployment_releases, on_delete: :delete_all),
        null: false
      )

      add(:component_artifact_id, references(:component_artifacts, on_delete: :delete_all), null: false)

      # 0 when the release first sends it. A person's retry sends it again
      # under a new `uuid`, as the next one.
      add(:retry, :integer, null: false, default: 0)

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(unique_index(:device_component_updates, [:uuid]))

    create(
      unique_index(:device_component_updates, [:device_id, :deployment_release_id, :component_artifact_id, :retry],
        name: :device_component_updates_device_artifact_retry_index
      )
    )

    create(index(:device_component_updates, [:deployment_release_id]))
    create(index(:device_component_updates, [:component_artifact_id]))

    # How an update is going on each component it applies to, as the device
    # last reported it, and how it ended.
    create table(:device_component_update_statuses) do
      add(
        :device_component_update_id,
        references(:device_component_updates,
          on_delete: :delete_all,
          name: :device_component_update_statuses_update_fkey
        ),
        null: false
      )

      add(:device_component_id, references(:device_components, on_delete: :delete_all), null: false)
      # The update's device, so a snapshot finds the device's installs to
      # settle without going through its updates.
      add(:device_id, references(:devices, on_delete: :delete_all), null: false)

      add(:status, :string, null: false)
      add(:progress, :integer)
      add(:attempt, :integer)
      add(:reason, :string)
      add(:detail, :string)

      # done, failed or unconfirmed, once known. A `failed` status is failed
      # at once; `installed` waits for the next snapshot to list the component.
      add(:outcome, :string)
      # What that snapshot reported under the key when it wasn't the artifact's
      # version, or nil.
      add(:reported_version, :string)

      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(:device_component_update_statuses, [:device_component_update_id, :device_component_id],
        name: :device_component_update_statuses_update_component_index
      )
    )

    create(index(:device_component_update_statuses, [:device_component_id]))

    create(index(:device_component_update_statuses, [:device_id]))
  end
end
