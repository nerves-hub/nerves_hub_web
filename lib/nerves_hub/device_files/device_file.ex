defmodule NervesHub.DeviceFiles.DeviceFile do
  @moduledoc """
  A file a device sent, is sending, or asked to send (docs/device_files.md).

  There's one for each `ref` a device uses. `status` is how it's going:

    * `:uploading` - the device has a URL to send it to, good until
      `url_expires_at`. At `check_at` it has had long enough, and the server looks
      in storage itself.
    * `:stored` - storage has it, at the right size, since `stored_at`.
    * `:failed` - nothing of the right size arrived. `reason` says which, and
      something may still arrive until the product's retention has passed, when
      storage is cleared (`storage_cleared_at`) and the record stays.
    * `:refused` - a limit refused it, `reason` and `limit` say which and what it
      was, and the device has never had a URL for it.

  `asked_at` is when the device last asked about it, and `accepted_at` when it was
  first given a URL, which is what the daily limit counts.

  A record with no `ref` counts refusals of one `reason` together
  (`counted_together?/1`), from `inserted_at` to `asked_at`. It says nothing about
  the files, and `refused_count` is how many there were.
  """

  use Ecto.Schema

  alias NervesHub.Accounts.Org
  alias NervesHub.Devices.Device
  alias NervesHub.Products.Product

  @type t :: %__MODULE__{}
  @type status() :: :uploading | :stored | :failed | :refused
  @type reason() :: :too_large | :daily_limit | :storage_full | :not_received | :size_mismatch

  @statuses [:uploading, :stored, :failed, :refused]
  @reasons [:too_large, :daily_limit, :storage_full, :not_received, :size_mismatch]

  @primary_key {:id, Ecto.UUID, autogenerate: [version: 7]}
  schema "device_files" do
    belongs_to(:org, Org)
    belongs_to(:product, Product)
    belongs_to(:device, Device)

    field(:ref, :string)
    field(:name, :string)
    field(:size, :integer)
    field(:sha256, :string)
    field(:content_type, :string)
    field(:made_at, :utc_datetime_usec)
    field(:metadata, :map, default: %{})

    field(:status, Ecto.Enum, values: @statuses)
    field(:reason, Ecto.Enum, values: @reasons)
    field(:limit, :integer)
    field(:refused_count, :integer, default: 0)

    field(:asked_at, :utc_datetime_usec)
    field(:accepted_at, :utc_datetime_usec)
    field(:url_expires_at, :utc_datetime_usec)
    field(:check_at, :utc_datetime_usec)
    field(:stored_at, :utc_datetime_usec)
    field(:failed_at, :utc_datetime_usec)
    field(:storage_cleared_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Every status a file can have."
  @spec statuses() :: [status(), ...]
  def statuses(), do: @statuses

  @doc """
  Where the file is in storage. It names the device and not its organization or
  product, which change when the device is moved.
  """
  @spec storage_key(t()) :: String.t()
  def storage_key(%__MODULE__{id: id, device_id: device_id}), do: "device_files/#{device_id}/#{id}"

  @doc "Whether this counts refusals together, rather than being about one file."
  @spec counted_together?(t()) :: boolean()
  def counted_together?(%__MODULE__{ref: ref}), do: is_nil(ref)
end
