defmodule NervesHub.Helpers.JSONB do
  @moduledoc """
  Whether a value a device sent can be written to a PostgreSQL `jsonb` column,
  and whether it fits a size limit as JSON.

  A device decodes to whatever its serializer allows, and one value
  PostgreSQL refuses fails the whole write. A write that raises in a device's
  channel takes the channel down, and a device that sends the same value on
  every join then loops through crash and reconnect. So anything a device
  sends into `jsonb` is checked here first and dropped if it fails.
  """

  @doc """
  Whether `value` can be stored in `jsonb` as it is.

  Text must be valid UTF-8 with no NUL character, which PostgreSQL refuses as
  `\\u0000`. Map keys must be strings, which they are from JSON but needn't be
  from MsgPack. A struct isn't storable, even though `is_map/1` is true of it:
  MsgPack decodes its extension types to structs (`Msgpax.Ext`, `DateTime`),
  which aren't JSON objects.

      iex> NervesHub.Helpers.JSONB.storable?(%{"wifi" => [1, 2.5, true, nil]})
      true

      iex> NervesHub.Helpers.JSONB.storable?("bad\\0")
      false

      iex> NervesHub.Helpers.JSONB.storable?(<<0xFF>>)
      false

      iex> NervesHub.Helpers.JSONB.storable?(%{1 => "one"})
      false
  """
  @spec storable?(term()) :: boolean()
  def storable?(value) when is_binary(value), do: String.valid?(value) and not String.contains?(value, <<0>>)
  def storable?(%_{}), do: false

  def storable?(value) when is_map(value),
    do: Enum.all?(value, fn {key, value} -> is_binary(key) and storable?(key) and storable?(value) end)

  def storable?(value) when is_list(value), do: Enum.all?(value, &storable?/1)
  def storable?(value) when is_number(value) or is_boolean(value) or is_nil(value), do: true
  def storable?(_value), do: false

  @doc """
  Whether `value` is storable (`storable?/1`) and no more than `max_bytes`
  bytes once encoded as JSON.

      iex> NervesHub.Helpers.JSONB.fits?(%{"a" => 1}, 7)
      true

      iex> NervesHub.Helpers.JSONB.fits?(%{"a" => 1}, 6)
      false
  """
  @spec fits?(term(), non_neg_integer()) :: boolean()
  def fits?(value, max_bytes) when is_integer(max_bytes) and max_bytes >= 0 do
    storable?(value) and
      case Jason.encode(value) do
        {:ok, json} -> byte_size(json) <= max_bytes
        {:error, _reason} -> false
      end
  end
end
