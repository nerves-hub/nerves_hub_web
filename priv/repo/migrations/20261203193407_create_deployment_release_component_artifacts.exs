defmodule NervesHub.Repo.Migrations.CreateDeploymentReleaseComponentArtifacts do
  use Ecto.Migration

  def change() do
    # The component artifacts a deployment release carries along with its
    # firmware, at most one for each `versions` key of each model.
    #
    # The constraints and indexes are named, since the names Ecto would give
    # them are past the 63 characters Postgres keeps.
    create table(:deployment_release_component_artifacts) do
      add(
        :deployment_release_id,
        references(:deployment_releases,
          on_delete: :delete_all,
          name: :deployment_release_component_artifacts_release_fkey
        ),
        null: false
      )

      # A release keeps naming what it carried, so an artifact can't be
      # deleted while a release has it.
      add(
        :component_artifact_id,
        references(:component_artifacts,
          on_delete: :restrict,
          name: :deployment_release_component_artifacts_artifact_fkey
        ),
        null: false
      )

      # Copied from the artifact, which never changes them, so the index
      # below can hold a release to one artifact per model and key.
      add(:namespace, :string, null: false)
      add(:vendor, :string, null: false)
      add(:model, :string, null: false)
      add(:key, :string, null: false)

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(
      unique_index(:deployment_release_component_artifacts, [:deployment_release_id, :namespace, :vendor, :model, :key],
        name: :deployment_release_component_artifacts_model_key_index
      )
    )

    create(
      index(:deployment_release_component_artifacts, [:component_artifact_id],
        name: :deployment_release_component_artifacts_artifact_index
      )
    )
  end
end
