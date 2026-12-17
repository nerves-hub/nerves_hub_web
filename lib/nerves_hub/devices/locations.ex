defmodule NervesHub.Devices.Locations do
  @moduledoc """
  Where devices report being, from the geo extension.

  The last report of each device is its row in `latest_device_locations`
  (`NervesHub.Devices.DeviceLocation`), which the device page reads. Every
  report also goes to ClickHouse's `device_location_history`
  (`NervesHub.Devices.DeviceLocationHistory`) when analytics is on, so a
  device's past locations can be read back for 90 days. Without ClickHouse
  there is only the last one.

  Nodes on a release from before this table merge a `location` into their
  connection's metadata instead. A trigger on `latest_device_connections`
  records those here as they are written (see the
  `CreateLatestDeviceLocations` migration), so a rolling deploy loses no
  device's last location, though those reports don't reach the history.
  """

  alias NervesHub.Analytics.Buffer
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.DeviceLocation
  alias NervesHub.Devices.DeviceLocationHistory
  alias NervesHub.Repo

  @doc """
  Record a `location:update` the device sent on the connection `device_info`
  describes, as of `at`.

  The report is read by `DeviceLocation.read_report/1`: a location replaces
  the device's last one and clears any error, and an error, or a report with
  no usable coordinates, is recorded without losing the last location.

  Every report is written to ClickHouse as well, after the PostgreSQL write
  succeeds, through the buffer, so a ClickHouse hiccup is no reason to lose
  the device's location.
  """
  @spec record(DeviceInfo.t(), term(), DateTime.t()) :: {:ok, DeviceLocation.t()} | {:error, Ecto.Changeset.t()}
  def record(%DeviceInfo{} = device_info, report, at \\ DateTime.utc_now()) do
    at = usec(at)
    report = DeviceLocation.read_report(report)

    {changeset, replace} =
      DeviceLocation.report_changeset(device_info.device_id, device_info.connection_ref, report, at)

    changeset
    |> Repo.insert(on_conflict: {:replace, replace}, conflict_target: :device_id, returning: true)
    |> case do
      {:ok, location} ->
        :ok = write_history(device_info, report, at)
        {:ok, location}

      {:error, _changeset} = error ->
        error
    end
  end

  # Gated explicitly rather than relying on a cast to a missing name quietly
  # succeeding, as `NervesHub.Devices.Alarms` does.
  defp write_history(device_info, {kind, fields}, at) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      Buffer.insert(
        DeviceLocationHistory,
        DeviceLocationHistory.changeset(%{
          timestamp: at,
          org_id: device_info.org_id,
          product_id: device_info.product_id,
          device_id: device_info.device_id,
          connection_ref: device_info.connection_ref,
          latitude: fields[:latitude],
          longitude: fields[:longitude],
          accuracy: fields[:accuracy],
          source: if(kind == :location, do: fields.source || "", else: ""),
          error_code: if(kind == :error, do: fields.error_code, else: ""),
          error_description: if(kind == :error, do: fields.error_description || "", else: "")
        })
      )
    end

    :ok
  end

  defp usec(%DateTime{microsecond: {microsecond, _precision}} = at), do: %{at | microsecond: {microsecond, 6}}
end
