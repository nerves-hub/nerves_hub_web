defmodule NervesHub.AuditLogs.DeviceTemplates do
  @moduledoc """
  Templates for and handling of audit logging for device operations.
  """

  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Archives.Archive
  alias NervesHub.AuditLogs
  alias NervesHub.Branding
  alias NervesHub.DeviceFiles.DeviceFile
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.SharedSecretAuth
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Names
  alias NervesHub.Helpers.RelativeTime
  alias NervesHub.ManagedDeployments.DeploymentGroup

  @reason_max_length 200

  ## General

  # `via` names where a request came from when it was not the dashboard or
  # the API, such as Slack.
  @spec audit_reboot(AuditLogs.actor(), Device.t(), String.t() | nil) :: :ok
  def audit_reboot(actor, device, via \\ nil) do
    description = "#{AuditLogs.actor_name(actor)} rebooted device #{device.identifier}#{via(via)}"
    AuditLogs.audit!(actor, device, description, kind: :device_rebooted)
  end

  @spec audit_request_action(AuditLogs.actor(), Device.t(), :identify | :reconnect, String.t() | nil) :: :ok
  def audit_request_action(actor, device, action, via \\ nil) do
    {wording, kind} =
      case action do
        :identify -> {"identify itself", :identify_requested}
        :reconnect -> {"reconnect", :reconnect_requested}
      end

    description = "#{AuditLogs.actor_name(actor)} requested the device (#{device.identifier}) #{wording}#{via(via)}"
    AuditLogs.audit!(actor, device, description, kind: kind)
  end

  @spec audit_script_run(AuditLogs.actor(), Device.t(), String.t(), String.t() | nil) :: :ok
  def audit_script_run(actor, device, script_name, via \\ nil) do
    description =
      "#{AuditLogs.actor_name(actor)} ran support script #{script_name} on device #{device.identifier}#{via(via)}"

    AuditLogs.audit!(actor, device, description, kind: :script_run)
  end

  defp via(nil), do: ""
  defp via(source), do: " from #{source}"

  @doc "Somebody deleted a file the device sent, or the record of one that never arrived."
  @spec audit_file_deleted(AuditLogs.actor(), Device.t(), DeviceFile.t()) :: :ok
  def audit_file_deleted(actor, device, file) do
    what =
      cond do
        DeviceFile.counted_together?(file) -> "the record of files refused #{file.refused_count} times"
        file.status == :stored -> file.name
        file.status == :failed -> "the record of #{file.name}, which failed to upload,"
        file.status == :refused -> "the record of #{file.name}, which was refused,"
      end

    description = "#{AuditLogs.actor_name(actor)} deleted #{what} from #{Branding.friendly_platform_name()}"
    AuditLogs.audit!(actor, device, description, kind: :file_deleted)
  end

  ## Anomalies

  # Written by `NervesHub.Anomalies` only while the device's product has
  # anomalies on: in preview, the Activity tab would show its members what
  # preview hides from them.

  # Each stage a detector moves an anomaly to has an `_entry` function, so
  # a detector's run can write all of its entries in one insert
  # (`AuditLogs.audit_all!/1`).

  @spec audit_anomaly_suspected(Device.t(), Anomaly.t()) :: :ok
  def audit_anomaly_suspected(device, anomaly), do: AuditLogs.audit_all!([anomaly_suspected_entry(device, anomaly)])

  @doc "The entry `audit_anomaly_suspected/2` writes."
  @spec anomaly_suspected_entry(Device.t(), Anomaly.t()) :: AuditLogs.entry()
  def anomaly_suspected_entry(device, anomaly) do
    description =
      "#{anomaly_name(anomaly)} anomaly suspected on device #{device.identifier}: #{anomaly_reading(anomaly)}"

    {device, device, description, [kind: :anomaly_suspected]}
  end

  @spec audit_anomaly_confirmed(Device.t(), Anomaly.t()) :: :ok
  def audit_anomaly_confirmed(device, anomaly), do: AuditLogs.audit_all!([anomaly_confirmed_entry(device, anomaly)])

  @doc "The entry `audit_anomaly_confirmed/2` writes."
  @spec anomaly_confirmed_entry(Device.t(), Anomaly.t()) :: AuditLogs.entry()
  def anomaly_confirmed_entry(device, anomaly) do
    held = Anomalies.format_duration(DateTime.diff(anomaly.confirmed_at, anomaly.started_at))

    description =
      "#{anomaly_name(anomaly)} anomaly confirmed on device #{device.identifier}, after holding #{held}: #{anomaly_reading(anomaly)}"

    {device, device, description, [kind: :anomaly_confirmed]}
  end

  @spec audit_anomaly_ended(Device.t(), Anomaly.t()) :: :ok
  def audit_anomaly_ended(device, anomaly), do: AuditLogs.audit_all!([anomaly_ended_entry(device, anomaly)])

  @doc "The entry `audit_anomaly_ended/2` writes."
  @spec anomaly_ended_entry(Device.t(), Anomaly.t()) :: AuditLogs.entry()
  def anomaly_ended_entry(device, anomaly) do
    lasted = Anomalies.format_duration(DateTime.diff(anomaly.ended_at, anomaly.started_at))

    how =
      case anomaly.end_reason do
        :recovered -> "back in its usual range #{lasted} after it began"
        :reset -> "the device moved to other firmware, #{lasted} after it began"
        :offline -> "the device stopped reporting, #{lasted} after it began"
        :switched_off -> "anomalies were switched off for its product, #{lasted} after it began"
        :moved -> "the device moved to another product, #{lasted} after it began"
      end

    description = "#{anomaly_name(anomaly)} anomaly ended on device #{device.identifier}: #{how}"
    {device, device, description, [kind: :anomaly_ended]}
  end

  @spec audit_anomaly_dismissed(AuditLogs.actor(), Device.t(), Anomaly.t()) :: :ok
  def audit_anomaly_dismissed(actor, device, anomaly) do
    description =
      "#{AuditLogs.actor_name(actor)} dismissed the #{in_sentence(anomaly_name(anomaly))} anomaly on device #{device.identifier} as #{dismissed_as(anomaly)}"

    AuditLogs.audit!(actor, device, description, kind: :anomaly_dismissed)
  end

  @spec audit_outlier_dismissed(AuditLogs.actor(), Device.t(), Anomaly.t()) :: :ok
  def audit_outlier_dismissed(actor, device, %Anomaly{} = anomaly) do
    description =
      "#{AuditLogs.actor_name(actor)} dismissed the outlier on #{in_sentence(anomaly_name(anomaly))} on device #{device.identifier} as #{dismissed_as(anomaly)}"

    AuditLogs.audit!(actor, device, description, kind: :outlier_dismissed)
  end

  @spec audit_flapping_dismissed(AuditLogs.actor(), Device.t(), Detection.t()) :: :ok
  def audit_flapping_dismissed(actor, device, %Detection{} = detection) do
    description =
      "#{AuditLogs.actor_name(actor)} dismissed the flapping connection on device #{device.identifier} as #{dismissed_as(detection)}"

    AuditLogs.audit!(actor, device, description, kind: :flapping_dismissed)
  end

  @spec audit_threshold_dismissed(AuditLogs.actor(), Device.t(), Detection.t()) :: :ok
  def audit_threshold_dismissed(actor, device, %Detection{kind: :threshold} = detection) do
    description =
      "#{AuditLogs.actor_name(actor)} dismissed the threshold \"#{Names.detection(detection)}\" on device #{device.identifier} as #{dismissed_as(detection)}"

    AuditLogs.audit!(actor, device, description, kind: :threshold_dismissed)
  end

  @spec audit_update_failure_dismissed(AuditLogs.actor(), Device.t(), Detection.t()) :: :ok
  def audit_update_failure_dismissed(actor, device, %Detection{kind: :update_failure} = detection) do
    description =
      "#{AuditLogs.actor_name(actor)} dismissed failing updates \"#{Names.detection(detection)}\" on device #{device.identifier} as #{dismissed_as(detection)}"

    AuditLogs.audit!(actor, device, description, kind: :update_failure_dismissed)
  end

  @spec audit_alarm_dismissed(AuditLogs.actor(), Device.t(), Detection.t()) :: :ok
  def audit_alarm_dismissed(actor, device, %Detection{kind: :alarm} = detection) do
    description =
      "#{AuditLogs.actor_name(actor)} dismissed the \"#{detection.key}\" alarm on device #{device.identifier} as #{dismissed_as(detection)}"

    AuditLogs.audit!(actor, device, description, kind: :alarm_dismissed)
  end

  # How a dismissed detection or anomaly was answered, with its note: "not a
  # problem: \"rebooting it\"".
  defp dismissed_as(%{feedback: feedback, note: note}) do
    what =
      case feedback do
        :expected -> "an expected change"
        :not_a_problem -> "not a problem"
      end

    if note in [nil, ""], do: what, else: "#{what}: \"#{note}\""
  end

  @spec audit_anomaly_rated(AuditLogs.actor(), Device.t(), Anomaly.t()) :: :ok
  def audit_anomaly_rated(actor, device, %Anomaly{rating: rating} = anomaly) do
    {what, kind} =
      case rating do
        :useful -> {"useful", :anomaly_useful}
        :not_useful -> {"not useful", :anomaly_not_useful}
      end

    description =
      "#{AuditLogs.actor_name(actor)} marked the #{in_sentence(anomaly_name(anomaly))} anomaly on device #{device.identifier} #{what}"

    AuditLogs.audit!(actor, device, description, kind: kind)
  end

  defp anomaly_name(anomaly), do: Anomalies.metric_name(anomaly.key)

  # "Memory" reads "memory" mid-sentence, and "CPU" stays as it is.
  defp in_sentence(<<first::utf8, rest::binary>> = name) do
    if name == String.upcase(name), do: name, else: String.downcase(<<first::utf8>>) <> rest
  end

  defp anomaly_reading(anomaly) do
    "#{Anomalies.format_value(anomaly.key, anomaly.latest, anomaly.usual_low, anomaly.usual_high)}, usually #{Anomalies.format_range(anomaly.key, anomaly.usual_low, anomaly.usual_high)}"
  end

  ## Shared secrets

  @spec audit_shared_secret_created(AuditLogs.actor(), Device.t(), SharedSecretAuth.t()) :: :ok
  def audit_shared_secret_created(actor, device, auth) do
    description = "#{AuditLogs.actor_name(actor)} created shared secret #{auth.key} for device #{device.identifier}"
    AuditLogs.audit!(actor, device, description, kind: :shared_secret_created)
  end

  @spec audit_shared_secret_deactivated(AuditLogs.actor(), Device.t(), SharedSecretAuth.t()) :: :ok
  def audit_shared_secret_deactivated(actor, device, auth) do
    description = "#{AuditLogs.actor_name(actor)} deactivated shared secret #{auth.key} for device #{device.identifier}"
    AuditLogs.audit!(actor, device, description, kind: :shared_secret_deactivated)
  end

  ## Firmware and upgrades

  @spec audit_pushed_available_update(AuditLogs.actor(), Device.t(), Firmware.t()) :: :ok
  def audit_pushed_available_update(actor, device, firmware) do
    description =
      "#{AuditLogs.actor_name(actor)} pushed available firmware update #{firmware.version} #{firmware.uuid} to device #{device.identifier}"

    AuditLogs.audit!(actor, device, description, kind: :firmware_pushed)
  end

  @spec audit_firmware_pushed(AuditLogs.actor(), Device.t(), Firmware.t()) :: :ok
  def audit_firmware_pushed(actor, device, firmware) do
    description =
      "#{AuditLogs.actor_name(actor)} pushed firmware #{firmware.version} #{firmware.uuid} to device #{device.identifier}"

    AuditLogs.audit!(actor, device, description, kind: :firmware_pushed)
  end

  @spec audit_firmware_metadata_updated(Device.t()) :: :ok
  def audit_firmware_metadata_updated(device) do
    description = "Device #{device.identifier} updated firmware metadata"
    AuditLogs.audit!(device, device, description, kind: :firmware_metadata_updated)
  end

  @spec audit_firmware_validated(Device.t() | DeviceInfo.t()) :: :ok
  def audit_firmware_validated(%DeviceInfo{} = device_info) do
    %Device{id: device_info.device_id, identifier: device_info.device_identifier, org_id: device_info.org_id}
    |> audit_firmware_validated()
  end

  def audit_firmware_validated(%Device{} = device) do
    description = "Device #{device.identifier} has validated its firmware"
    AuditLogs.audit!(device, device, description, kind: :firmware_validated)
  end

  @spec audit_firmware_upgrade_ignored(Device.t(), DeploymentGroup.t() | nil, String.t() | nil) :: :ok
  def audit_firmware_upgrade_ignored(device, %DeploymentGroup{} = deployment_group, reason) do
    reason = truncate_reason(reason)

    description = """
    Device #{device.identifier} ignored the scheduled firmware upgrade request#{reason && " because of \"#{reason}\""}.
    Firmware upgrades are blocked for #{deployment_group.penalty_timeout_minutes} minutes.
    """

    AuditLogs.audit!(deployment_group, device, description, kind: :update_ignored)
  end

  def audit_firmware_upgrade_ignored(device, _deployment_group, reason) do
    reason = truncate_reason(reason)

    description = """
    Device #{device.identifier} ignored the manual firmware upgrade request#{reason && " because of \"#{reason}\""}.
    """

    AuditLogs.audit!(device, device, description, kind: :update_ignored)
  end

  @spec audit_firmware_upgrade_blocked(DeploymentGroup.t(), Device.t(), Firmware.t()) :: :ok
  def audit_firmware_upgrade_blocked(deployment_group, device, firmware) do
    description = """
    Device #{device.identifier} automatically blocked firmware upgrades for #{deployment_group.penalty_timeout_minutes} minutes.
    Device failure rate met for firmware #{firmware.uuid} in deployment group #{deployment_group.name}.
    """

    AuditLogs.audit!(deployment_group, device, description, kind: :updates_blocked)
  end

  @spec audit_firmware_upgrade_rescheduled(Device.t(), NaiveDateTime.t(), String.t() | nil) :: :ok
  def audit_firmware_upgrade_rescheduled(
        %{inflight_update: %{deployment_group: %DeploymentGroup{} = deployment_group}} = device,
        blocked_until,
        reason
      ) do
    reason = truncate_reason(reason)

    description = """
    During an update request from \"#{deployment_group.name}\", device #{device.identifier} requested firmware upgrades be rescheduled #{RelativeTime.from_now(blocked_until)} time #{reason && "because \"#{reason}\""}.
    """

    AuditLogs.audit!(deployment_group, device, description, kind: :update_rescheduled)
  end

  def audit_firmware_upgrade_rescheduled(device, blocked_until, reason) do
    reason = truncate_reason(reason)

    description = """
    During a manual firmware update request, device #{device.identifier} requested firmware upgrades be rescheduled #{RelativeTime.from_now(blocked_until)} time #{reason && "because \"#{reason}\""}.
    The update will not be automatically retried.
    """

    AuditLogs.audit!(device, device, description, kind: :update_rescheduled)
  end

  @spec audit_firmware_upgrade_failed(Device.t(), String.t() | nil, Keyword.t()) :: :ok
  def audit_firmware_upgrade_failed(device, reason, opts \\ [])

  def audit_firmware_upgrade_failed(
        %{inflight_update: %{deployment_group: %DeploymentGroup{} = deployment_group}} = device,
        reason,
        opts
      ) do
    reason = truncate_reason(reason)

    description = """
    Device #{device.identifier} reported an error #{reason && "(\"#{reason}\") "}while trying to update its firmware during a deployment release. Updates will be blocked for #{opts[:penalty_timeout_minutes]} minutes.
    """

    AuditLogs.audit!(deployment_group, device, description, kind: :update_failed)
  end

  def audit_firmware_upgrade_failed(device, reason, _opts) do
    reason = truncate_reason(reason)

    description = """
    Device #{device.identifier} reported an error #{reason && "(\"#{reason}\") "}while trying to update its firmware.
    """

    AuditLogs.audit!(device, device, description, kind: :update_failed)
  end

  @spec audit_firmware_updated(Device.t()) :: :ok
  def audit_firmware_updated(device) do
    description =
      "Device #{device.identifier} firmware set to version #{device.firmware_metadata.version} (#{device.firmware_metadata.uuid})"

    AuditLogs.audit!(device, device, description, kind: :firmware_updated)
  end

  @spec audit_device_deployment_group_update_triggered(
          Device.t(),
          DeploymentGroup.t(),
          Firmware.t()
        ) :: :ok
  def audit_device_deployment_group_update_triggered(device, deployment_group, firmware) do
    description =
      "Deployment #{deployment_group.name} update triggered device #{device.identifier} to update firmware #{firmware.uuid}"

    AuditLogs.audit!(deployment_group, device, description, kind: :deployment_update_sent)
  end

  @doc """
  A device that manages its own updates asked for one.

  The device is the actor, which is what separates this in the audit log from an
  update its deployment group pushed.
  """
  @spec audit_device_requested_update(Device.t(), DeploymentGroup.t(), Firmware.t()) :: :ok
  def audit_device_requested_update(device, deployment_group, firmware) do
    description =
      "Device #{device.identifier} requested firmware #{firmware.uuid} from deployment #{deployment_group.name}"

    AuditLogs.audit!(device, device, description, kind: :update_requested)
  end

  @spec audit_device_deployment_group_update(AuditLogs.actor(), Device.t(), DeploymentGroup.t()) :: :ok
  def audit_device_deployment_group_update(actor, device, deployment_group) do
    AuditLogs.audit!(
      actor,
      device,
      "#{AuditLogs.actor_name(actor)} set #{device.identifier}'s deployment group to #{deployment_group.name}",
      kind: :deployment_group_set
    )
  end

  @spec audit_set_deployment(Device.t(), DeploymentGroup.t(), :one_found | :multiple_found) :: :ok
  def audit_set_deployment(device, deployment_group, :one_found) do
    AuditLogs.audit!(
      device,
      device,
      "Updating #{device.identifier}'s deployment group to #{deployment_group.name}",
      kind: :deployment_group_set
    )
  end

  def audit_set_deployment(device, deployment_group, :multiple_found) do
    AuditLogs.audit!(
      device,
      device,
      "Multiple matching deployments found, updating #{device.identifier}'s deployment group to #{deployment_group.name}",
      kind: :deployment_group_set
    )
  end

  @spec audit_device_archive_update_triggered(Device.t(), Archive.t(), Ecto.UUID.t()) :: :ok
  def audit_device_archive_update_triggered(device, archive, reference_id) do
    description =
      "Archive update triggered for #{device.identifier}. Sending archive #{archive.uuid}."

    AuditLogs.audit_with_ref!(device, device, description, reference_id, kind: :archive_sent)

    :ok
  end

  # Failure reasons come straight off the device socket payload, so they are
  # unbounded. Cap them before they reach a description, and keep `nil` as
  # `nil` so the templates can omit the reason clause entirely.
  defp truncate_reason(nil), do: nil

  defp truncate_reason(reason) when is_binary(reason) do
    if String.length(reason) > @reason_max_length do
      String.slice(reason, 0, @reason_max_length - 1) <> "…"
    else
      reason
    end
  end
end
