defmodule NervesHub.Repo.Migrations.AddContainerImagesToComponentArtifacts do
  use Ecto.Migration

  def change() do
    alter table(:component_artifacts) do
      # Other versions a component may report under `key` that count as
      # running the artifact: the digest an image archive's `index.json`
      # points to, or each platform's manifest digest under a registry
      # image's index.
      add(:alternate_versions, {:array, :string}, null: false, default: [])

      # A registry image (`image_reference`) is a reference NervesHub looks
      # up, not a file it hosts.
      modify(:filename, :string, null: true, from: {:string, null: false})
      modify(:size, :bigint, null: true, from: {:bigint, null: false})
      modify(:sha256, :string, null: true, from: {:string, null: false})
      modify(:storage_key, :string, null: true, from: {:string, null: false})
    end

    create(
      constraint(:component_artifacts, :component_artifacts_file_check,
        check: """
        CASE WHEN format = 'image_reference'
          THEN filename IS NULL AND sha256 IS NULL AND storage_key IS NULL
          ELSE filename IS NOT NULL AND size IS NOT NULL AND sha256 IS NOT NULL AND storage_key IS NOT NULL
        END
        """
      )
    )
  end
end
