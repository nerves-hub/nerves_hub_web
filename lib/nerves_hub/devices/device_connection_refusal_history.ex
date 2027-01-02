defmodule NervesHub.Devices.DeviceConnectionRefusalHistory do
  @moduledoc """
  One connection attempt that was refused, and why.

  Rows are batched into ClickHouse by `NervesHub.Analytics.Buffer`. Where
  `NervesHub.Devices.ConnectionRefusal` is what a device is being refused for
  now, and goes once it connects, this is every attempt, kept for 90 days.

  A row is keyed by the device's identifier, since one refused before it first
  connects isn't in `devices` yet. It says somebody tried to connect as that
  device, or with its key, which isn't proof that the device did: whoever holds
  a product's secret can sign as any of its devices.

  Nothing reads these yet. They're for showing refused attempts beside a
  device's connections, and can't be filled in afterwards.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @primary_key false
  schema "device_connection_refusal_history" do
    field(:timestamp, Ch, type: "DateTime64(6, 'UTC')")

    field(:product_id, Ch, type: "UInt64")
    field(:identifier, Ch, type: "String")

    field(:kind, Ch, type: "LowCardinality(String)")

    field(:clock_offset_seconds, Ch, type: "Nullable(Int64)")
    field(:key, Ch, type: "String", default: "")
    field(:key_identifier, Ch, type: "String", default: "")
  end

  @doc """
  Builds a row for `NervesHub.Analytics.Buffer` to batch.

  Changes the struct directly rather than casting, as `DeviceLocationHistory`
  does: `NervesHub.Devices.ConnectionRefusals` has already checked the names
  by this point.
  """
  @spec changeset(map()) :: Ecto.Changeset.t()
  def changeset(attrs), do: change(%__MODULE__{}, attrs)
end
