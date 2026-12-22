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

  A device sends its latest status again whenever it is sent its list, so
  `updated_at` doesn't say when anything happened. `started_at` is when it
  first reported more than being queued or waiting, and `status_since` when the
  component got to where it is now: to `status`, or to its outcome where a
  snapshot settled it. Both are `nil` on rows from before they were kept, or
  written by a node on an earlier release.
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

    field(:started_at, :utc_datetime_usec)
    field(:status_since, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Every status a device may report."
  @spec statuses() :: [status(), ...]
  def statuses(), do: @statuses

  @doc """
  When the component got to its status, or, on a row a node on an earlier
  release wrote, when it was last reported.
  """
  @spec since(t()) :: DateTime.t()
  def since(%__MODULE__{status_since: nil, updated_at: at}), do: at
  def since(%__MODULE__{status_since: at}), do: at

  @doc "Every reason a device may give for `retrying` or `failed`."
  @spec reasons() :: [reason(), ...]
  def reasons(), do: @reasons

  @doc "How long a `detail` is kept; a longer one is cut."
  @spec max_detail_length() :: 255
  def max_detail_length(), do: @max_detail_length
end
