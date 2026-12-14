defmodule NervesHub.Repo.Migrations.AddRerunOfToScriptRunners do
  use Ecto.Migration

  def change() do
    alter table(:script_runners) do
      # Set only by a rerun. Nilified on delete: reruns are runs in their own right.
      add(:rerun_of_id, references(:script_runners, on_delete: :nilify_all))
    end

    # For the nilify when a run is deleted.
    create(index(:script_runners, [:rerun_of_id]))
  end
end
