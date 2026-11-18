defmodule NervesHub.Repo.Migrations.AddRerunOfToScriptRunners do
  use Ecto.Migration

  def change() do
    alter table(:script_runners) do
      # The run a rerun was started from. Set only by a rerun, never by the form.
      # Nilified rather than cascaded: deleting a run is not a reason to delete
      # the reruns made from it, which are runs of their own.
      add(:rerun_of_id, references(:script_runners, on_delete: :nilify_all))
    end

    # Deleting a run nilifies the reruns pointing at it, which without an index
    # is a scan of every run in every product.
    create(index(:script_runners, [:rerun_of_id], where: "rerun_of_id IS NOT NULL"))
  end
end
