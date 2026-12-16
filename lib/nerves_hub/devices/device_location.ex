defmodule NervesHub.Devices.DeviceLocation do
  @moduledoc """
  The last place a device reported being, one row per device.

  Kept across connections: a device doesn't move by reconnecting, and the last
  place it reported, with when, says more than nothing until it reports again.
  `connection_ref` is the connection the location came in on, so a page can
  tell a location from this connection from one an earlier connection left.

  A report that is an error keeps the location before it and fills the
  `error_*` fields, which the next location clears. So a set `error_code`
  means the latest report was an error, and a set `latitude` is the last
  location the device gave, whether or not one came after.

  A location set by hand is `Device.custom_location_coordinates`, not this, so
  a report from the device can't replace it.

  Every report also goes to ClickHouse as a
  `NervesHub.Devices.DeviceLocationHistory` row.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias NervesHub.Devices.Device

  @type t :: %__MODULE__{}

  @type location_fields() :: %{
          latitude: float(),
          longitude: float(),
          accuracy: float() | nil,
          source: String.t() | nil
        }

  @type error_fields() :: %{error_code: String.t(), error_description: String.t() | nil}

  @type report() :: {:location, location_fields()} | {:error, error_fields()}

  @location_fields [:latitude, :longitude, :accuracy, :source, :connection_ref, :reported_at]
  @error_fields [:error_code, :error_description, :error_at]

  # The same limits `latest_device_locations_record/4` keeps in the database,
  # which moves locations written by an earlier release.
  @max_accuracy 1_000_000_000
  @max_code_length 255
  @max_description_length 1000
  @decimal ~r/^[+-]?[0-9]{1,20}(\.[0-9]{1,20})?$/

  @invalid_location_description "The device sent a location without a usable latitude and longitude."

  @primary_key false
  schema "latest_device_locations" do
    belongs_to(:device, Device, primary_key: true)

    field(:latitude, :float)
    field(:longitude, :float)
    field(:accuracy, :float)
    field(:source, :string)
    field(:connection_ref, Ecto.UUID)
    field(:reported_at, :utc_datetime_usec)

    field(:error_code, :string)
    field(:error_description, :string)
    field(:error_at, :utc_datetime_usec)
  end

  @doc """
  What a `location:update` from the geo extension says.

    * `{:location, fields}` - a `latitude` and `longitude` in range, as JSON
      numbers or strings holding a plain decimal, with `accuracy` in metres
      and `source` when they are usable. A `source` that isn't a string, or an
      `accuracy` that isn't a number of metres, is left out rather than
      throwing the location away.
    * `{:error, fields}` - the device sent an `error_code`, or a report with
      no usable coordinates, which is an `INVALID_LOCATION` error so the page
      can say so.

  Text is cut to its limit. Text PostgreSQL can't store (a NUL character, or
  invalid UTF-8 from a MessagePack device) is treated as missing, as is a
  value of the wrong type.
  """
  @spec read_report(term()) :: report()
  def read_report(report) when is_map(report) and not is_struct(report) do
    case text(report["error_code"], @max_code_length) do
      nil ->
        read_location(report)

      code ->
        {:error, %{error_code: code, error_description: text(report["error_description"], @max_description_length)}}
    end
  end

  def read_report(_not_a_map), do: invalid_location()

  defp read_location(report) do
    latitude = number(report["latitude"], -90, 90)
    longitude = number(report["longitude"], -180, 180)

    if latitude && longitude do
      {:location,
       %{
         latitude: latitude,
         longitude: longitude,
         accuracy: number(report["accuracy"], 0, @max_accuracy),
         source: text(report["source"], @max_code_length)
       }}
    else
      invalid_location()
    end
  end

  defp invalid_location() do
    {:error, %{error_code: "INVALID_LOCATION", error_description: @invalid_location_description}}
  end

  defp number(value, lower, upper) when is_number(value) and value >= lower and value <= upper, do: value / 1

  defp number(value, lower, upper) when is_binary(value) do
    with true <- Regex.match?(@decimal, value),
         {parsed, ""} <- Float.parse(value) do
      number(parsed, lower, upper)
    else
      _ -> nil
    end
  end

  defp number(_value, _lower, _upper), do: nil

  defp text(value, max_length) when is_binary(value) and value != "" do
    if String.valid?(value) and not String.contains?(value, <<0>>) do
      binary_part(value, 0, prefix_size(value, max_length, 0))
    end
  end

  defp text(_value, _max_length), do: nil

  # The bytes of the first `max_length` characters, counted as PostgreSQL's
  # `left()` counts them (code points, not graphemes), so a report cut here and
  # one an earlier release's write had cut in the database keep the same text.
  defp prefix_size(<<char::utf8, rest::binary>>, max_length, size) when max_length > 0 do
    prefix_size(rest, max_length - 1, size + byte_size(<<char::utf8>>))
  end

  defp prefix_size(_rest, _max_length, size), do: size

  @doc """
  The row a report makes, for `NervesHub.Devices.Locations.record/3` to
  insert, along with the fields to write over an existing row: a location
  replaces the location and clears any error, and an error replaces only the
  error.
  """
  @spec report_changeset(pos_integer(), Ecto.UUID.t() | nil, report(), DateTime.t()) ::
          {Ecto.Changeset.t(), [atom()]}
  def report_changeset(device_id, connection_ref, {:location, fields}, at) do
    changeset =
      %__MODULE__{device_id: device_id}
      |> change(Map.merge(fields, %{connection_ref: connection_ref, reported_at: at}))
      |> foreign_key_constraint(:device_id)

    {changeset, @location_fields ++ @error_fields}
  end

  def report_changeset(device_id, _connection_ref, {:error, fields}, at) do
    changeset =
      %__MODULE__{device_id: device_id}
      |> change(Map.put(fields, :error_at, at))
      |> foreign_key_constraint(:device_id)

    {changeset, @error_fields}
  end
end
