defmodule NervesHub.Devices.DeviceLocationHistory do
  @moduledoc """
  One location report from one device: where it was, or why it couldn't say.

  Rows are batched into ClickHouse by `NervesHub.Analytics.Buffer`. Where
  `NervesHub.Devices.DeviceLocation` is the last place a device reported, this
  is every report, kept for 90 days. A device asked for its location only as
  it connects sends one a connection, so most rows repeat the one before.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @primary_key false
  schema "device_location_history" do
    field(:timestamp, Ch, type: "DateTime64(6, 'UTC')")

    field(:org_id, Ch, type: "UInt64")
    field(:product_id, Ch, type: "UInt64")
    field(:device_id, Ch, type: "UInt64")

    field(:connection_ref, Ch, type: "Nullable(UUID)")

    field(:latitude, Ch, type: "Nullable(Float64)")
    field(:longitude, Ch, type: "Nullable(Float64)")
    field(:accuracy, Ch, type: "Nullable(Float64)")

    field(:source, Ch, type: "LowCardinality(String)", default: "")

    field(:error_code, Ch, type: "LowCardinality(String)", default: "")
    field(:error_description, Ch, type: "String", default: "")
  end

  @doc """
  Builds a row for `NervesHub.Analytics.Buffer` to batch.

  Changes the struct directly rather than casting, as `DeviceAlarmHistory`
  does: `NervesHub.Devices.Locations` has already read the report by this
  point.
  """
  @spec changeset(map()) :: Ecto.Changeset.t()
  def changeset(attrs), do: change(%__MODULE__{}, attrs)
end
