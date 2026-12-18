defmodule NervesHub.Repo.Migrations.AddMonitorWorkflowSteps do
  use Ecto.Migration

  def change() do
    # What a `monitor` step watches, for how long, and what counts: see
    # `NervesHub.ManagedDeployments.DeploymentWorkflowStep`. Null on every other
    # type of step.
    alter table(:deployment_workflow_steps) do
      add(:monitor, :map, null: true)
    end

    # The device's health status when the update was sent, so a monitor step
    # can tell a device that got worse after updating from one that was
    # already that way. Null for attempts made before this, and for ones a
    # device reported without being sent.
    alter table(:device_update_attempts) do
      add(:health_status_before, :string, null: true)
    end
  end
end
