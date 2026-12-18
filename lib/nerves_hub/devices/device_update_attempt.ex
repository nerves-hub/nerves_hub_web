defmodule NervesHub.Devices.DeviceUpdateAttempt do
  @moduledoc """
  One attempt to move a device to other firmware, from the moment the server
  asks until well after it ends.

  An attempt is in progress while its status is one of `active_statuses/0`, and
  a device has at most one of those: the unique index on `device_id` only covers
  them, which is what makes the row a lock on the device. `Device`'s
  `:inflight_update` is that one. Every other status is an outcome, written onto
  the row with `ended_at` when the attempt ends, after which the row is history
  until `NervesHub.Workers.DeleteEndedUpdateAttempts` deletes it. `uuid` names
  the attempt outside the database. The device is sent it with the update, as
  `update_id`, and a client that knows it sends it back with its reports, so a
  report goes to the attempt it's about (`NervesHub.FirmwareUpdates.status_update/4`).
  The install the attempt led to links back to it (`NervesHub.Devices.DeviceFirmware`).

  An attempt that ends `:expired` or `:abandoned` (`unanswered/0`) is one the
  device never said the end of, and it may still be working on it. Until
  `pause_ends_at` the orchestrator sends the device no new update, and the
  outcome waits to be recorded, so a late report can reopen the attempt
  (`NervesHub.FirmwareUpdates`). `recorded_at` is when the outcome was
  recorded, which an attempt reopened afterwards keeps, so its next failure
  isn't recorded a second time.
  """
  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query, only: [where: 3]

  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.UpdateHistory
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.Products.Product

  @type t :: %__MODULE__{}

  # The statuses in which a device is still occupied by an update.
  #
  # `:completed` is one of them. It means the device finished writing the
  # firmware, not that it is running it: the attempt stays in progress until the
  # device reboots and rejoins, which is where `NervesHub.DeviceLink` ends it.
  # Until then the device is still taking up one of the deployment's slots, and
  # offering it another update would be offering one to a device that is on its
  # way down.
  @active_statuses [:requested, :received, :started, :downloading, :updating, :completed]

  # How an attempt ended. `:succeeded` is the device rejoining on the new
  # firmware, `:failed` speaks for itself, `:expired` is the update timing out,
  # `:abandoned` is the device rejoining without it, `:ignored` is the device
  # declining it, and `:rescheduled` is the device asking for it later.
  @outcomes [:succeeded, :failed, :expired, :abandoned, :ignored, :rescheduled]
  @failures [:failed, :expired, :abandoned, :ignored]
  @unanswered [:expired, :abandoned]
  @outcomes_by_name Map.new(@outcomes, &{to_string(&1), &1})

  # As `NervesHub.Devices.UpdateHistory` and the audit log keep it: `reason`
  # comes from the device, which can send it as long as it likes.
  @reason_max_length 200

  @unique_active_index :device_update_attempts_active_device_id_index

  # The active statuses as literals rather than a parameter, so that a cached
  # generic plan still matches the partial index's predicate and reads it,
  # rather than every attempt the devices have ever had.
  @active_condition "? IN (#{Enum.map_join(@active_statuses, ", ", &"'#{&1}'")})"

  schema "device_update_attempts" do
    belongs_to(:device, Device)
    # The product the device was in when the attempt was made, which it keeps
    # if the device moves. A node on an earlier release inserts attempts
    # without one, and a trigger gives those the device's.
    belongs_to(:product, Product)
    belongs_to(:deployment_group, DeploymentGroup, foreign_key: :deployment_id)
    belongs_to(:firmware, Firmware)

    field(:uuid, Ecto.UUID, autogenerate: {Ecto.UUID, :generate, [[version: 7]]})
    field(:firmware_uuid, Ecto.UUID)
    field(:source_firmware_uuid, Ecto.UUID)
    field(:priority_queue, :boolean, default: false)

    field(:status, Ecto.Enum, values: @active_statuses ++ @outcomes, default: :requested)

    # The device's health status when the server sent the update, for a
    # workflow's monitor step to tell a device that got worse after updating
    # from one already that way (`NervesHub.ManagedDeployments.Monitor`). Nil
    # for an attempt the device reported without being sent one.
    field(:health_status_before, Ecto.Enum, values: [:unknown, :healthy, :warning, :unhealthy])

    field(:progress, :integer)
    field(:reason, :string)
    field(:ended_at, :utc_datetime)
    field(:pause_ends_at, :utc_datetime)
    field(:recorded_at, :utc_datetime)

    timestamps()
  end

  @doc """
  The statuses in which a device is still occupied by an update.
  """
  @spec active_statuses() :: [:requested | :received | :started | :downloading | :updating | :completed, ...]
  def active_statuses(), do: @active_statuses

  @doc """
  The statuses an attempt ends with.
  """
  @spec outcomes() :: [:succeeded | :failed | :expired | :abandoned | :ignored | :rescheduled, ...]
  def outcomes(), do: @outcomes

  @doc """
  The outcomes that count against a device's failure limits.

  Every way an attempt ends without the device taking the firmware, except
  `:rescheduled`, which is the device asking for the update later.
  """
  @spec failures() :: [UpdateHistory.failure_status(), ...]
  def failures(), do: @failures

  @doc """
  The outcomes the server decides on when the device says nothing: the update
  timing out, or the device coming back without it.

  The device may still be working on such an attempt, so a report it sends
  afterwards reopens it.
  """
  @spec unanswered() :: [:expired | :abandoned, ...]
  def unanswered(), do: @unanswered

  @doc """
  The condition `active_statuses/0` puts on a status column, as SQL with a `?`
  for the column, for an association's `where: [status: {:fragment, ...}]`.
  """
  @spec active_condition() :: String.t()
  def active_condition(), do: @active_condition

  @doc """
  The `ON CONFLICT` target for inserting an attempt in progress: the partial
  unique index, which Postgres only infers when the insert repeats its
  predicate.
  """
  @spec active_conflict_target() :: {:unsafe_fragment, String.t()}
  def active_conflict_target() do
    {:unsafe_fragment, "(device_id) WHERE " <> String.replace(@active_condition, "?", "status")}
  end

  def empty_requested_changeset(device) do
    %DeviceUpdateAttempt{}
    |> change(%{device_id: device.id, product_id: device.product_id})
    |> validate_required([:device_id, :product_id])
    |> unique_constraint(:device_id, name: @unique_active_index)
  end

  def manual_requested_changeset(device_id, firmware) do
    %DeviceUpdateAttempt{}
    |> change(%{
      device_id: device_id,
      product_id: firmware.product_id,
      firmware_id: firmware.id,
      firmware_uuid: firmware.uuid
    })
    |> validate_required([:device_id, :product_id, :firmware_id, :firmware_uuid])
    |> unique_constraint(:device_id, name: @unique_active_index)
  end

  # `target_release` is the release the device is being sent, when a required
  # release puts that ahead of the current one. `health_status_before` is the
  # device's health status as the update is sent.
  def deployment_requested_changeset(
        deployment_group,
        device_id,
        priority_queue,
        target_release \\ nil,
        health_status_before \\ nil
      ) do
    target_release = target_release || deployment_group.current_release

    %DeviceUpdateAttempt{}
    |> change(%{
      device_id: device_id,
      product_id: deployment_group.product_id,
      deployment_id: deployment_group.id,
      firmware_id: target_release.firmware_id,
      firmware_uuid: target_release.firmware.uuid,
      priority_queue: priority_queue,
      health_status_before: health_status_before
    })
    |> validate_required([:device_id, :product_id, :deployment_id, :firmware_id, :firmware_uuid])
    |> unique_constraint(:device_id, name: @unique_active_index)
  end

  @doc """
  Moves the attempt to a status a device reported that leaves it in progress.

  An outcome ends it through `end_changes/2` instead.
  """
  @spec update_status_changeset(t(), String.t() | atom(), integer() | nil) :: Ecto.Changeset.t()
  def update_status_changeset(attempt, status, progress) do
    cast(attempt, %{status: status, progress: progress}, [:status, :progress])
  end

  @doc """
  The outcome `status` names, from its atom or as a device sends it, or `nil`
  for a status that leaves the attempt in progress.
  """
  @spec outcome(String.t() | atom() | nil) :: atom() | nil
  def outcome(status) when status in @outcomes, do: status
  def outcome(status) when is_binary(status), do: Map.get(@outcomes_by_name, status)
  def outcome(_status), do: nil

  @doc """
  Narrows `query` to the attempts in progress.

  Every query after the device's current update needs it, since the rows for
  its past ones share its `device_id`.
  """
  @spec active(Ecto.Queryable.t()) :: Ecto.Query.t()
  def active(query \\ DeviceUpdateAttempt) do
    where(query, [attempt], fragment(@active_condition, attempt.status))
  end

  @doc """
  What ending an attempt with `outcome` writes, as the `set:` of an
  `Ecto.Repo.update_all/3`.

  Callers narrow the update with `active/1`, so an attempt that has already
  ended keeps its first outcome. `source_firmware_uuid` is the firmware the
  device was running when it ended: the firmware it left for a success, the one
  it is still on otherwise. Both it and `reason` come from the device, so a
  value that would not fit the column is dropped rather than failing the
  update, and a long `reason` is cut to 200 characters.

  `recorded: true` also sets `recorded_at`; the caller records the outcome with
  `NervesHub.Devices.UpdateHistory.record/3` in the same transaction.
  """
  @spec end_changes(atom(), keyword()) :: keyword()
  def end_changes(outcome, opts \\ []) when outcome in @outcomes do
    now = DateTime.utc_now(:second)

    [
      status: outcome,
      ended_at: now,
      updated_at: NaiveDateTime.utc_now(:second),
      reason: if(is_binary(opts[:reason]), do: String.slice(opts[:reason], 0, @reason_max_length)),
      source_firmware_uuid: uuid_or_nil(opts[:source_firmware_uuid])
    ] ++ if(opts[:recorded], do: [recorded_at: now], else: [])
  end

  defp uuid_or_nil(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end
end
