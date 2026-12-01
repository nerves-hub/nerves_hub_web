defmodule NervesHub.Devices.UpdatePayload do
  @moduledoc """
  This struct represents the payload that gets dispatched to devices

  `update_id` names the attempt the update is
  (`NervesHub.Devices.DeviceUpdateAttempt`'s `uuid`). A device that knows it
  sends it back with its progress and status reports, and on join as
  `current_update_id`, so a report goes to the attempt it's about. Clients
  read only the keys they know, so older ones ignore it.
  """

  alias NervesHub.Firmwares.FirmwareMetadata
  alias NervesHub.ManagedDeployments.DeploymentGroup

  @white_listed_fields [
    :update_available,
    :firmware_url,
    :firmware_meta,
    :size,
    :checksum,
    :partials_checksums,
    :deployment_id,
    :update_id
  ]

  @derive [
    {Jason.Encoder, only: @white_listed_fields},
    {Msgpax.Packer, fields: @white_listed_fields}
  ]

  defstruct checksum: nil,
            deployment_group: nil,
            deployment_id: nil,
            firmware_meta: nil,
            firmware_url: nil,
            partials_checksums: nil,
            size: nil,
            update_available: false,
            update_id: nil

  @type t ::
          %__MODULE__{
            update_available: false,
            firmware_meta: nil,
            firmware_url: nil,
            size: nil,
            checksum: nil,
            partials_checksums: nil,
            deployment_group: nil,
            deployment_id: nil,
            update_id: nil
          }
          | %__MODULE__{
              update_available: true,
              firmware_meta: FirmwareMetadata.t(),
              firmware_url: String.t(),
              size: non_neg_integer(),
              checksum: String.t(),
              partials_checksums: [String.t()],
              deployment_group: DeploymentGroup.t(),
              deployment_id: non_neg_integer(),
              update_id: Ecto.UUID.t() | nil
            }
end
