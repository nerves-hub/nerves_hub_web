defmodule NervesHub.ComponentUpdates.ComponentStatus do
  @moduledoc """
  How one update is going on one component, as the device last reported it in
  `components:update_status`, and how it ended.

  `outcome` is what the update came to, once that is known:

    * `:failed` as soon as the device reports `failed`.
    * For `installed`, whatever the next snapshot listing the component as
      reachable says: `:done` when it reports the artifact's version under the
      key, `:unconfirmed` when it has never reported the key, and `:failed`
      otherwise, keeping what it reported in `reported_version`.

  Any other status leaves it `nil`: the update is still going.
  """

  use Ecto.Schema

  alias NervesHub.ComponentUpdates.DeviceUpdate
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceComponent

  @type t :: %__MODULE__{}

  @type status() :: :queued | :waiting | :downloading | :installing | :installed | :retrying | :failed

  @type reason() ::
          :not_applicable
          | :download_failed
          | :checksum_mismatch
          | :rejected
          | :install_failed
          | :rolled_back
          | :unreachable
          | :cancelled
          | :interrupted
          | :other

  @statuses ~w(queued waiting downloading installing installed retrying failed)a
  @reasons ~w(not_applicable download_failed checksum_mismatch rejected install_failed rolled_back unreachable cancelled interrupted other)a
  @outcomes [:done, :failed, :unconfirmed]

  # As `detail` is in the contract.
  @max_detail_length 255

  schema "device_component_update_statuses" do
    belongs_to(:device_component_update, DeviceUpdate)
    belongs_to(:device_component, DeviceComponent)
    belongs_to(:device, Device)

    field(:status, Ecto.Enum, values: @statuses)
    field(:progress, :integer)
    field(:attempt, :integer)
    field(:reason, Ecto.Enum, values: @reasons)
    field(:detail, :string)

    field(:outcome, Ecto.Enum, values: @outcomes)
    field(:reported_version, :string)

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Every status a device may report."
  @spec statuses() :: [status(), ...]
  def statuses(), do: @statuses

  @doc "Every reason a device may give for `retrying` or `failed`."
  @spec reasons() :: [reason(), ...]
  def reasons(), do: @reasons

  @doc "How long a `detail` is kept; a longer one is cut."
  @spec max_detail_length() :: 255
  def max_detail_length(), do: @max_detail_length
end
