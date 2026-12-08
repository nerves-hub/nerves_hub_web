max_location_bytes = 2048

defmodule NervesHub.Extensions.Geo do
  @moduledoc """
  The device's location, which the platform asks for as the extension
  attaches (and every `interval_minutes` after, if configured).

  The device answers `location:update` with a JSON object, stored as the
  `location` key of its connection's `metadata` and shown on its page:

      {"latitude": 47.6, "longitude": -122.3, "source": "gps", "accuracy": 12}

  `source` is how the location was found (`nerves_hub_link`'s default
  resolver sends `"geoip"`), and `accuracy` is optional. A device that
  couldn't find its location sends `error_code` and `error_description`
  instead, which the page shows in place of a map.

  The object replaces the last one whole. It is dropped, and the last one
  kept, unless it is an object `jsonb` can store
  (`NervesHub.Helpers.JSONB.storable?/1`: string keys, valid UTF-8 with no
  NUL character, no MsgPack extension types) and is at most
  #{max_location_bytes} bytes as JSON.
  """

  @behaviour NervesHub.Extensions

  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.PubSub
  alias NervesHub.Extensions.Jitter
  alias NervesHub.Helpers.JSONB

  require Logger

  @max_location_bytes max_location_bytes

  @impl NervesHub.Extensions
  def description() do
    """
    Reporting of GeoIP information or custom geo-location information sources
    you've set up for your device.
    """
  end

  @impl NervesHub.Extensions
  def enabled?() do
    true
  end

  @impl NervesHub.Extensions
  def attach(state) do
    # The initial request is unconditional; only the repeat is configurable.
    effects =
      case geo_interval_minutes() do
        interval when interval > 0 ->
          ms = to_timeout(minute: interval)
          [{:tick, :location_request}, {:start_timer, :location_request, Jitter.start_delay(ms), ms}]

        _ ->
          [{:tick, :location_request}]
      end

    {state, effects}
  end

  @impl NervesHub.Extensions
  def detach(state) do
    {state, [{:cancel_timer, :location_request}]}
  end

  @impl NervesHub.Extensions
  def handle_in("location:update", location, state) do
    device_info = state.device_info

    if location?(location) do
      case Connections.merge_update_metadata(device_info.connection_ref, %{"location" => location}) do
        :ok ->
          _ = PubSub.broadcast(device_info.device_id, "location:updated", location)

        {:error, reason} ->
          Logger.warning("[Geo] couldn't store the location #{device_info.device_identifier} sent: #{inspect(reason)}")
      end
    else
      # A device on a wrong or broken client shouldn't take its own
      # connection down over this, so log it and keep the last location. Only
      # why and the key names: the values may be where the device is.
      Logger.warning("[Geo] dropped a location #{device_info.device_identifier} sent: #{drop_reason(location)}")
    end

    {state, []}
  end

  @impl NervesHub.Extensions
  def handle_info(:location_request, state) do
    {state, [{:push, "geo:location:request", %{}}]}
  end

  @doc """
  Whether `location` is a location report the platform keeps: a map that
  `jsonb` can store, at most #{@max_location_bytes} bytes as JSON.
  """
  @spec location?(term()) :: boolean()
  def location?(location) when is_map(location), do: JSONB.fits?(location, @max_location_bytes)

  def location?(_location), do: false

  defp drop_reason(location) when not is_map(location) or is_struct(location), do: "not an object"

  defp drop_reason(location) do
    why = if JSONB.storable?(location), do: "over #{@max_location_bytes} bytes", else: "not storable in jsonb"
    "#{why}, keys #{inspect(Map.keys(location), limit: 10, printable_limit: 32)}"
  end

  defp geo_interval_minutes() do
    extension_config = Application.get_env(:nerves_hub, :extension_config)
    get_in(extension_config, [:geo, :interval_minutes]) || 0
  end
end
