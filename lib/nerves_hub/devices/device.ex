defmodule NervesHub.Devices.Device do
  use Ecto.Schema

  import Ecto.Changeset

  alias __MODULE__
  alias NervesHub.Accounts.Org
  alias NervesHub.Devices.DeviceAlarm
  alias NervesHub.Devices.DeviceCertificate
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Devices.DeviceFirmware
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Devices.DeviceLocation
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.NetworkIdentity
  alias NervesHub.Devices.UpdateStat
  alias NervesHub.Extensions.DeviceExtensionsSetting
  alias NervesHub.Firmwares.FirmwareMetadata
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.Products.Product
  alias NervesHub.Types.Tag

  # `defaults_to_struct` builds the `extensions` default from
  # `DeviceExtensionsSetting` as this module compiles, but Ecto doesn't make
  # that a compile-time dependency. Without this, an incremental build that adds
  # an extension leaves every new `%Device{}` without its setting, and a change
  # to it is never saved.
  require DeviceExtensionsSetting, warn: false

  @type t :: %__MODULE__{}

  @type firmware_validation_statuses :: :validated | :not_validated | :unknown

  @type update_mode :: :off | :automatic | :device_managed

  @optional_params [
    :description,
    :update_mode,
    :managed_updates_allowed,
    :tags,
    :deleted_at,
    :update_attempts_reset_at,
    :updates_blocked_until,
    :consecutive_failed_updates,
    :first_update_failure_at,
    :last_update_failure_at,
    :connecting_code,
    :deployment_id,
    :current_device_firmware_id,
    :status,
    :firmware_validation_status,
    :firmware_auto_revert_detected,
    :first_seen_at,
    :custom_location_coordinates
  ]
  @required_params [:org_id, :product_id, :identifier]

  # What a user may set on a device, through the API or the dashboard. Everything
  # else `changeset/2` casts is either where the device lives (its org, product
  # and deployment group) or state NervesHub keeps for it. A user sets the update
  # mode too, but only `create_changeset/2` casts it, because changing an existing
  # device's mode does more than save it (see `cast_update_mode/2`).
  @user_params [:description, :tags, :connecting_code]

  @derive {Phoenix.Param, key: :identifier}
  schema "devices" do
    belongs_to(:org, Org)
    belongs_to(:product, Product)
    belongs_to(:deployment_group, DeploymentGroup, foreign_key: :deployment_id)
    belongs_to(:current_device_firmware, DeviceFirmware, type: Ecto.UUID)

    # One row per device, so the association finds it directly. It used to be a
    # `belongs_to` through `latest_health_id`, which only existed to pick the
    # newest of many rows; see `NervesHub.Devices.DeviceHealth`.
    has_one(:latest_health, DeviceHealth)
    has_one(:latest_connection, DeviceConnection)
    has_one(:latest_location, DeviceLocation)
    # The update in progress. The device's past attempts are rows of the same
    # table, so the association has to name the statuses that make it current.
    has_one(:inflight_update, DeviceUpdateAttempt, where: [status: {:fragment, DeviceUpdateAttempt.active_condition()}])

    has_many(:alarms, DeviceAlarm, on_delete: :delete_all)
    has_many(:device_certificates, DeviceCertificate, on_delete: :delete_all)
    has_many(:device_connections, DeviceConnection, on_delete: :delete_all)
    has_many(:network_identities, NetworkIdentity, on_delete: :delete_all)
    has_many(:update_stats, UpdateStat, on_delete: :delete_all)

    field(:identifier, :string)
    field(:description, :string)
    field(:tags, Tag)
    field(:connecting_code, :string)
    field(:custom_location_coordinates, {:array, :float})

    embeds_one(:extensions, DeviceExtensionsSetting,
      defaults_to_struct: true,
      on_replace: :update
    )

    field(:first_seen_at, :utc_datetime)

    field(:status, Ecto.Enum,
      values: [:registered, :provisioned],
      default: :registered
    )

    embeds_one(:firmware_metadata, FirmwareMetadata, on_replace: :update)

    field(:firmware_validation_status, Ecto.Enum,
      values: [:validated, :not_validated, :unknown],
      default: :unknown
    )

    field(:firmware_auto_revert_detected, :boolean, default: false)

    field(:update_mode, Ecto.Enum,
      values: [:off, :automatic, :device_managed],
      default: :automatic
    )

    # Whether the device may put *itself* into :device_managed. An operator setting
    # that mode from the dashboard is always allowed; this gates the device only.
    field(:managed_updates_allowed, :boolean, default: false)

    # To be removed in a migration in the next release, replaced by :update_mode
    field(:updates_enabled, :boolean, default: true)
    # Read by nodes on the previous release (`empty_update_attempts_on_reset/1`).
    # To be removed, with its column, in the next release.
    field(:update_attempts, {:array, :utc_datetime}, default: [])
    # When the device's failed updates were last reset: its success, a penalty,
    # or a person giving it more tries. The penalty box counts the attempts that
    # ended without succeeding since then
    # (`NervesHub.Devices.Updates.failure_counts/3`). Nil counts them all.
    field(:update_attempts_reset_at, :utc_datetime)
    field(:updates_blocked_until, :utc_datetime)

    # Failed update attempts in a row since the device last took firmware
    # successfully, and when that run started and last moved. Maintained by
    # `NervesHub.Devices.UpdateHistory.record/3` alongside the ClickHouse row,
    # and the only half of that pair a deployment without analytics still has.
    field(:consecutive_failed_updates, :integer, default: 0)
    field(:first_update_failure_at, :utc_datetime)
    field(:last_update_failure_at, :utc_datetime)

    # To be removed in a migration in the next release
    # field(:priority_updates, :boolean, default: false)
    # field(:network_interface, Ecto.Enum, values: [:wifi, :ethernet, :cellular, :unknown])

    field(:deleted_at, :utc_datetime)

    timestamps()
  end

  @doc """
  Any change to a device, for code that works out the values itself.

  It casts the device's org, product and deployment group, so it must never be
  given a request's params. Those go through `create_changeset/2` or
  `update_changeset/2`.
  """
  def changeset(%Device{} = device, params) do
    device
    |> cast(params, @required_params ++ @optional_params)
    |> cast_embed(:firmware_metadata)
    |> cast_embed(:extensions)
    |> validate_required(@required_params)
    |> unique_constraint(:identifier)
    |> validate_not_deleted(device)
    |> empty_update_attempts_on_reset()
  end

  @doc """
  A new device in `product`, from what a user may set on it.

  The org and product come from `product`, never from `params`, and the device
  starts with the product's `default_managed_updates_allowed` as its grant.
  """
  @spec create_changeset(Product.t(), map()) :: Ecto.Changeset.t()
  def create_changeset(%Product{} = product, params) do
    %Device{
      org_id: product.org_id,
      product_id: product.id,
      managed_updates_allowed: product.default_managed_updates_allowed
    }
    |> cast(params, [:identifier, :update_mode | @user_params])
    |> validate_required(@required_params)
    |> unique_constraint(:identifier)
  end

  @doc """
  A change a user makes to a device: its description, tags or first connect
  code. Anything else in `params` is ignored, the update mode included: see
  `cast_update_mode/2`.
  """
  @spec update_changeset(t(), map()) :: Ecto.Changeset.t()
  def update_changeset(%Device{} = device, params) do
    device
    |> cast(params, @user_params)
    |> validate_not_deleted(device)
  end

  @doc """
  The update mode `params` asks to move `device` to, or `nil` when it asks for
  no change.

  `update_changeset/2` doesn't cast the update mode, because changing it does
  more than save it: `NervesHub.Devices.Updates.save_update_mode/3` clears the
  update attempts of a device moved to `:automatic` and audits the new mode.
  This casts it on its own, so that a value that isn't a mode gets a changeset
  error like any other field's.
  """
  @spec cast_update_mode(t(), map()) :: {:ok, update_mode() | nil} | {:error, Ecto.Changeset.t()}
  def cast_update_mode(%Device{} = device, params) do
    changeset =
      device
      |> cast(params, [:update_mode])
      |> validate_required([:update_mode])

    if changeset.valid? do
      {:ok, get_change(changeset, :update_mode)}
    else
      {:error, changeset}
    end
  end

  defp validate_not_deleted(changeset, device) do
    if device.deleted_at && !Map.has_key?(changeset.changes, :deleted_at) do
      add_error(changeset, :deleted_at, "cannot update while marked as deleted")
    else
      changeset
    end
  end

  def update_deployment_group(device, deployment_group) do
    device
    |> change()
    |> put_change(:deployment_id, deployment_group.id)
  end

  def clear_deployment_group(device) do
    device
    |> change()
    |> put_change(:deployment_id, nil)
  end

  @doc """
  Whether the device takes firmware updates at all.

  Retains the meaning the `updates_enabled` boolean had before `update_mode`
  replaced it, and is what the JSON API still reports under that name. A
  `:device_managed` device has updates enabled — it asks for them rather than
  being pushed them.
  """
  @spec updates_enabled?(t()) :: boolean()
  def updates_enabled?(%Device{update_mode: update_mode}), do: update_mode != :off

  @doc """
  Whether the deployment orchestrator may push firmware to this device.

  False for both `:off` and `:device_managed`, for different reasons: the first
  is frozen, the second asks for its own updates.
  """
  @spec orchestrator_may_push?(t()) :: boolean()
  def orchestrator_may_push?(%Device{update_mode: update_mode}), do: update_mode == :automatic

  def clear_updates_information_changeset(%Device{} = device) do
    device
    |> change()
    |> put_change(:update_attempts_reset_at, DateTime.utc_now(:second))
    |> put_change(:updates_blocked_until, nil)
    |> empty_update_attempts_on_reset()
  end

  # Nodes still on the previous release count the penalty box from
  # `update_attempts`, so a reset has to empty it too, or one of them could put
  # the device straight back in. Forced, because the device in hand may not
  # have it loaded, or may predate what one of those nodes added to it.
  # Goes with the column in the next release.
  defp empty_update_attempts_on_reset(changeset) do
    if Map.has_key?(changeset.changes, :update_attempts_reset_at) do
      force_change(changeset, :update_attempts, [])
    else
      changeset
    end
  end

  def firmware_validated(%Device{} = device) do
    device
    |> change()
    |> put_change(:firmware_validation_status, :validated)
  end
end
