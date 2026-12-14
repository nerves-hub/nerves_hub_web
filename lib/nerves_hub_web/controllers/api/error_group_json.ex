defmodule NervesHubWeb.API.ErrorGroupJSON do
  @moduledoc false

  alias NervesHub.ErrorReports.ErrorReport

  def index(%{groups: groups, firmware: firmware, pagination: pagination}) do
    %{data: Enum.map(groups, &group(&1, firmware)), pagination: pagination}
  end

  def show(%{group: group, firmware: firmware, latest: latest, identifiers: identifiers} = assigns) do
    detail = %{
      affected_device_count: assigns.affected_device_count,
      affected_devices: Enum.map(assigns.affected_devices, &affected_device/1),
      latest_occurrence: latest && occurrence(latest, firmware, identifiers)
    }

    %{data: Map.merge(group(group, firmware), detail)}
  end

  def occurrences(%{occurrences: occurrences, firmware: firmware, identifiers: identifiers}) do
    %{data: Enum.map(occurrences, &occurrence(&1, firmware, identifiers))}
  end

  defp group(group, firmware) do
    %{
      id: group.id,
      status: group.status,
      kind: group.kind,
      source: group.source,
      reason: group.reason,
      top_frame: %{
        module: group.top_frame_module,
        function: group.top_frame_function,
        file: group.top_frame_file,
        line: group.top_frame_line
      },
      occurrence_count: group.occurrence_count,
      first_seen_at: group.first_seen_at,
      last_seen_at: group.last_seen_at,
      first_seen_firmware: firmware(group.first_seen_firmware_uuid, firmware),
      last_seen_firmware: firmware(group.last_seen_firmware_uuid, firmware),
      resolved_at: group.resolved_at,
      resolved_in_firmware: firmware(group.resolved_in_firmware_uuid, firmware),
      regressed_at: group.regressed_at,
      muted_at: group.muted_at
    }
  end

  defp affected_device(%{device: device, occurrence_count: count, last_seen_at: last_seen_at}) do
    %{identifier: device.identifier, occurrence_count: count, last_seen_at: utc(last_seen_at)}
  end

  defp occurrence(report, firmware, identifiers) do
    %{
      timestamp: utc(report.timestamp),
      device_identifier: Map.get(identifiers, report.device_id),
      kind: report.kind,
      source: report.source,
      reason: report.reason,
      message: report.message,
      frames: ErrorReport.frames(report),
      context: report.context,
      firmware: firmware(report.firmware_uuid, firmware),
      truncated: ErrorReport.truncated?(report)
    }
  end

  # A UUID with no firmware behind it keeps the UUID, without a version.
  defp firmware(uuid, _firmware) when uuid in [nil, ""], do: nil
  defp firmware(uuid, firmware), do: %{uuid: uuid, version: get_in(firmware, [uuid, :version])}

  defp utc(%NaiveDateTime{} = timestamp), do: DateTime.from_naive!(timestamp, "Etc/UTC")
  defp utc(timestamp), do: timestamp
end
