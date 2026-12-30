defmodule NervesHub.Repo.Migrations.AllowDeviceComponentUpdatesWithoutRelease do
  use Ecto.Migration

  # An update sent by hand has no release (NervesHub.ComponentUpdates.send_version/3).
  # The unique index counts NULLs as distinct, so each send gets a row of its own.
  def change() do
    alter table(:device_component_updates) do
      modify(:deployment_release_id, :bigint, null: true, from: {:bigint, null: false})
    end
  end
end
