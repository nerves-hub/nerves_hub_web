defmodule NervesHub.Repo.Migrations.CreateComponentArtifacts do
  use Ecto.Migration

  def change() do
    # The files a product's components can be updated to: one version of one
    # thing a component model holds (its `firmware`, a `keypad_config`).
    # Nothing is sent to a device until a release includes one.
    create table(:component_artifacts) do
      add(:uuid, :uuid, null: false)
      add(:product_id, references(:products, on_delete: :delete_all), null: false)

      # The model it's for, as its components report themselves, and the
      # `versions` key it fills.
      add(:namespace, :string, null: false)
      add(:vendor, :string, null: false)
      add(:model, :string, null: false)
      add(:key, :string, null: false)

      # What a component reports under `key` once it runs the file, compared
      # exactly, and what a person calls it instead.
      add(:version, :string, null: false)
      add(:label, :string)
      add(:notes, :text)

      # `uf2`, `zigbee_ota` or `binary`, and what was read from the file.
      add(:format, :string, null: false)
      add(:details, :map, null: false, default: %{})

      add(:filename, :string, null: false)
      add(:size, :bigint, null: false)
      add(:sha256, :string, null: false)
      add(:storage_key, :string, null: false)

      add(:uploaded_by_id, references(:users, on_delete: :nilify_all))

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:component_artifacts, [:uuid]))

    # One file per version of each thing a model holds.
    create(
      unique_index(:component_artifacts, [:product_id, :namespace, :vendor, :model, :key, :version],
        name: :component_artifacts_model_key_version_index
      )
    )

    create(index(:component_artifacts, [:uploaded_by_id]))
  end
end
