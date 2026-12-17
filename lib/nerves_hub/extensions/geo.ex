defmodule NervesHub.Extensions.Geo do
  @moduledoc """
  Where a device is, as it reports it.

  The platform pushes `geo:location:request` as the extension attaches, and
  again every `interval_minutes` when the geo extension config sets one. The
  device answers with `geo:location:update`, one of:

    * a location: `latitude` and `longitude` in decimal degrees, with an
      optional `accuracy` in metres and a `source` naming how it was found
      (`nerves_hub_link`'s default resolver sends `"geoip"`; others send
      `"gps"` or a name of their own). Coordinates may be numbers or strings
      holding a plain decimal.

          {"latitude": 47.6, "longitude": -122.3, "source": "gps", "accuracy": 12}

    * an error: an `error_code` and an optional `error_description`, when the
      device couldn't find out.

  `NervesHub.Devices.Locations` records it, as the device's last location and
  in its history. Only those fields are read, and any other key is ignored. A
  report with no usable coordinates is recorded as an `INVALID_LOCATION`
  error, and text PostgreSQL can't store (a NUL character or invalid UTF-8)
  is treated as missing.
  """

  @behaviour NervesHub.Extensions

  alias NervesHub.Devices.Locations
  alias NervesHub.Devices.PubSub
  alias NervesHub.Extensions.Jitter

  require Logger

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

    case Locations.record(device_info, location) do
      {:ok, _location} ->
        # The device's page reads the location again, so the report itself
        # isn't sent on.
        _ = PubSub.broadcast(device_info.device_id, "location:updated", %{})
        :ok

      # The device has been deleted since it connected.
      {:error, changeset} ->
        Logger.warning(
          "[Geo] couldn't record the location #{device_info.device_identifier} sent: #{inspect(changeset.errors)}"
        )
    end

    {state, []}
  end

  @impl NervesHub.Extensions
  def handle_info(:location_request, state) do
    {state, [{:push, "geo:location:request", %{}}]}
  end

  defp geo_interval_minutes() do
    extension_config = Application.get_env(:nerves_hub, :extension_config)
    get_in(extension_config, [:geo, :interval_minutes]) || 0
  end
end
