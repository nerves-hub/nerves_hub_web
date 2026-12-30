defmodule NervesHub.ComponentUpdates.DeviceUpdate do
  @moduledoc """
  One component artifact as sent to one device: by a deployment release, or by
  a person, with no release (`NervesHub.ComponentUpdates.send_version/3`).

  `uuid` is the `update_id` the device is sent in `components:target_versions`
  and names in every `components:update_status` about it. It stays the same
  however many times the list is sent, and changes only with a new release,
  a person's retry (the next `retry`), or a send by hand. docs/components.md
  is the contract.
  """

  use Ecto.Schema

  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentUpdates.ComponentStatus
  alias NervesHub.Devices.Device
  alias NervesHub.ManagedDeployments.DeploymentRelease

  @type t :: %__MODULE__{}

  schema "device_component_updates" do
    field(:uuid, Ecto.UUID, autogenerate: true)

    belongs_to(:device, Device)
    belongs_to(:deployment_release, DeploymentRelease)
    belongs_to(:component_artifact, ComponentArtifact)

    field(:retry, :integer, default: 0)

    has_many(:statuses, ComponentStatus, foreign_key: :device_component_update_id)

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
