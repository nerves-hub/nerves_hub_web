defmodule NervesHub.ManagedDeployments.ReleaseComponentArtifact do
  @moduledoc """
  A component artifact a deployment release carries along with its firmware.

  A release carries at most one artifact for each `versions` key of each
  model, so a door lock's firmware and its keypad configuration can go out
  together but two keypad configurations can't. The model and key are copied
  from the artifact for the unique index that holds a release to that.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ManagedDeployments.DeploymentRelease

  @type t :: %__MODULE__{}

  schema "deployment_release_component_artifacts" do
    belongs_to(:deployment_release, DeploymentRelease)
    belongs_to(:component_artifact, ComponentArtifact)

    field(:namespace, :string)
    field(:vendor, :string)
    field(:model, :string)
    field(:key, :string)

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc """
  A changeset carrying `artifact` in a release being made, with its model and
  key copied from it.
  """
  @spec changeset(ComponentArtifact.t()) :: Ecto.Changeset.t()
  def changeset(%ComponentArtifact{} = artifact) do
    %__MODULE__{}
    |> change(Map.take(artifact, [:namespace, :vendor, :model, :key]))
    |> put_assoc(:component_artifact, artifact)
    |> unique_constraint([:deployment_release_id, :namespace, :vendor, :model, :key],
      name: :deployment_release_component_artifacts_model_key_index,
      message: "can only carry one version of each thing a model holds"
    )
  end
end
