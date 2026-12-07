defmodule NervesHub.Devices.ReportedMetadata do
  @moduledoc """
  The metadata a device reports about itself, and the limits on it.

  Both ways a device reports metadata end in `merge/2`: the device channel's
  `report_device_metadata` message, and the `metadata` key of a health report
  from firmware older than that message. It is merged into the connection's
  `metadata` column (`NervesHub.Devices.Connections.merge_reported_metadata/4`),
  beside keys the platform writes there itself. See `docs/device_metadata.md`.

  A device can send this whenever it likes, so what it sends is trimmed
  rather than trusted:

    * Keys the platform writes to the same column (`connection_types`,
      `device_api_version`, `location`) are dropped, so a device can't overwrite them,
      and so is an empty key.
    * A key or value PostgreSQL can't store in `jsonb` (a NUL character,
      invalid UTF-8, a key that isn't a string, or a MsgPack extension value)
      is dropped.
    * A key longer than 64 bytes, or a value longer than 256 bytes as JSON,
      is dropped.
    * At most 32 keys are kept, the first in sorted order, so a device over
      the limit loses the same keys every time.
    * A report whose new keys would take the connection past 32 of the
      device's keys (the platform's own aren't counted) is dropped whole, so
      a device can't grow the row message by message.
    * Metadata that isn't a map is dropped whole.

  Whatever is left is still stored, and the product's operators are told what
  was dropped (`ProductNotifications.create_invalid_device_metadata_notification!/4`),
  at most once a minute per device.
  """

  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Connections
  alias NervesHub.Helpers.Logging
  alias NervesHub.Helpers.UTF8
  alias NervesHub.ProductNotifications
  alias NervesHub.RateLimit.DeviceMetadata, as: RateLimit

  require Logger

  # docs/device_metadata.md and the moduledoc above give these too.
  @reserved_keys ~w(connection_types device_api_version location)
  @max_keys 32
  @max_key_bytes 64
  @max_value_bytes 256

  # One notification per device per minute, as `NervesHub.Devices.Metrics`
  # raises its own and for the same reasons: a device sending bad metadata
  # does it on every join and every health report, and one broken device in
  # a large fleet shouldn't use up its neighbours' notifications. A bucket
  # that takes sixty seconds to fill, emptied by each notification.
  @rate_limit_tokens_per_sec 1
  @rate_limit_max_capacity 60
  @rate_limit_token_cost 60

  @typedoc """
  Why keys were dropped, in the order they are checked.
  """
  @type reason :: :reserved | :unnamed | :not_text | :too_long | :too_many | :full

  @typedoc """
  What `trim/1` dropped: why, how many keys, and one of them to show.
  """
  @type dropped :: %{reasons: [reason()], count: non_neg_integer(), example_key: String.t() | nil}

  @doc "How many keys are kept."
  def max_keys(), do: @max_keys

  @doc "The longest key kept, in bytes."
  def max_key_bytes(), do: @max_key_bytes

  @doc "The longest value kept, in bytes of JSON."
  def max_value_bytes(), do: @max_value_bytes

  @doc """
  Merges `metadata` into the device's connection, within the limits above.

  `nil`, an empty map, and a map with nothing left after trimming leave the
  connection alone. A report refused because the connection already holds its
  limit of keys is raised like any other drop, in the same notification. Any
  other write error only means the connection row has already moved on, which
  the next report will correct, so it is logged. `:ok` is returned either way.
  """
  @spec merge(DeviceInfo.t(), term()) :: :ok
  def merge(_device_info, nil), do: :ok
  def merge(_device_info, metadata) when metadata == %{}, do: :ok

  # A struct is a map to `is_map/1` but can't be walked like one, and MsgPack
  # decodes its extension types to structs, so one is not an object either.
  def merge(%DeviceInfo{} = device_info, metadata) when is_map(metadata) and not is_struct(metadata) do
    {kept, dropped} = trim(metadata)

    # One notification per report: the rate limit would swallow a second.
    dropped =
      case write(device_info, kept) do
        :ok ->
          dropped

        {:full, new_keys} ->
          %{
            reasons: dropped.reasons ++ [:full],
            count: dropped.count + map_size(kept),
            example_key: dropped.example_key || new_keys |> Enum.sort() |> example_key()
          }
      end

    if dropped.count > 0 do
      notify(device_info, dropped.reasons, dropped.count, dropped.example_key)
    end

    :ok
  end

  def merge(%DeviceInfo{} = device_info, _not_a_map) do
    notify(device_info, [:not_an_object], 0, nil)
  end

  @doc """
  Splits `metadata` into what is kept and what was dropped, and why.
  """
  @spec trim(map()) :: {map(), dropped()}
  def trim(metadata) when is_map(metadata) do
    {reserved, rest} = Enum.split_with(metadata, fn {key, _value} -> key in @reserved_keys end)
    {unnamed, rest} = Enum.split_with(rest, fn {key, _value} -> key == "" end)

    {not_text, rest} = Enum.split_with(rest, fn {key, value} -> not storable?(%{key => value}) end)

    {too_long, rest} = Enum.split_with(rest, fn {key, value} -> not fits?(key, value) end)
    {kept, too_many} = rest |> Enum.sort_by(fn {key, _value} -> key end) |> Enum.split(@max_keys)

    dropped = [reserved: reserved, unnamed: unnamed, not_text: not_text, too_long: too_long, too_many: too_many]
    reasons = for {reason, [_ | _]} <- dropped, do: reason
    dropped_keys = Enum.flat_map(dropped, fn {_reason, pairs} -> Enum.map(pairs, &elem(&1, 0)) end)

    {Map.new(kept),
     %{
       reasons: reasons,
       count: length(dropped_keys),
       example_key: example_key(dropped_keys)
     }}
  end

  # What `jsonb` can hold: text that is valid UTF-8 with no NUL (which
  # PostgreSQL refuses as `\u0000`, failing the whole write), under keys that
  # are strings. A MsgPack device can send a key of any type, and a value
  # that decodes to a struct (`Msgpax.Ext`, `DateTime`).
  defp storable?(value) when is_binary(value), do: String.valid?(value) and not String.contains?(value, <<0>>)

  defp storable?(%_{}), do: false

  defp storable?(value) when is_map(value),
    do: Enum.all?(value, fn {key, value} -> is_binary(key) and storable?(key) and storable?(value) end)

  defp storable?(value) when is_list(value), do: Enum.all?(value, &storable?/1)
  defp storable?(value) when is_number(value) or is_boolean(value) or is_nil(value), do: true
  defp storable?(_value), do: false

  defp fits?(key, value) do
    byte_size(key) <= @max_key_bytes and
      case Jason.encode(value) do
        {:ok, json} -> byte_size(json) <= @max_value_bytes
        {:error, _reason} -> false
      end
  end

  # An empty key has nothing to show, so the first key with a name is the
  # example, if there is one. It is stored in a notification's `jsonb`
  # metadata, so it is cut to what that can hold, NUL taken out.
  defp example_key(keys) do
    Enum.find_value(keys, fn
      key when is_binary(key) ->
        key
        |> String.replace(<<0>>, "")
        |> UTF8.truncate(@max_key_bytes)
        |> case do
          "" -> nil
          prefix -> prefix
        end

      key ->
        key |> inspect(limit: 8, printable_limit: @max_key_bytes) |> UTF8.truncate(@max_key_bytes)
    end)
  end

  defp notify(device_info, reasons, count, example_key) do
    case RateLimit.hit(
           "device_#{device_info.device_id}",
           @rate_limit_tokens_per_sec,
           @rate_limit_max_capacity,
           @rate_limit_token_cost
         ) do
      {:allow, _count} ->
        _ = ProductNotifications.create_invalid_device_metadata_notification!(device_info, reasons, count, example_key)
        :ok

      {:deny, _ms} ->
        :ok
    end
  rescue
    # Telling the operator is not worth the device's connection.
    error ->
      Logger.warning(
        "[ReportedMetadata] could not raise the dropped metadata of #{device_info.device_identifier}: #{inspect(error)}"
      )

      Logging.log_to_sentry(device_info, error)
  end

  defp write(_device_info, kept) when kept == %{}, do: :ok

  defp write(device_info, kept) do
    case Connections.merge_reported_metadata(device_info.connection_ref, kept, @max_keys, @reserved_keys) do
      :ok ->
        :ok

      {:error, {:full, new_keys}} ->
        {:full, new_keys}

      {:error, reason} ->
        Logger.warning("[ReportedMetadata] failed to merge reported metadata: #{inspect(reason)}")
        :ok
    end
  end
end
