defmodule NervesHub.Repo.Migrations.CreateScriptRunners do
  use Ecto.Migration

  def change() do
    # One row per run. `text` is a snapshot of what ran and is never updated.
    create table(:script_runners) do
      add(:product_id, references(:products, on_delete: :delete_all), null: false)
      add(:created_by_id, references(:users, on_delete: :nothing))

      # Set only by a rerun. Nilified on delete: reruns are runs in their own right.
      add(:rerun_of_id, references(:script_runners, on_delete: :nilify_all))

      add(:name, :string, null: false)

      # Why the run was started; the only editable field. Nullable here, but the
      # changesets require it.
      add(:description, :text)

      add(:text, :text, null: false)
      add(:language, :string, null: false, default: "elixir")

      # Per-filter-type values, read back whole and never queried by content.
      add(:filter_type, :string, null: false)
      add(:filter, :map, null: false, default: %{})

      add(:status, :string, null: false, default: "pending")

      add(:device_count, :integer, null: false, default: 0)
      add(:started_at, :utc_datetime_usec)
      add(:finished_at, :utc_datetime_usec)

      timestamps()
    end

    # Names are unique per product. Also serves product listing and delete cascade.
    create(unique_index(:script_runners, [:product_id, :name]))

    # For `ScriptRunners.active_run_counts/1`, read on every dispatch pass.
    create(index(:script_runners, [:status], where: "status IN ('pending', 'running')"))

    # For the nilify when a run is deleted.
    create(index(:script_runners, [:rerun_of_id]))
  end
end
