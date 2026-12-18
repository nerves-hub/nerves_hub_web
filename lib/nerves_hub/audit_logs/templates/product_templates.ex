defmodule NervesHub.AuditLogs.ProductTemplates do
  alias NervesHub.Accounts.OrgRole
  alias NervesHub.Accounts.User
  alias NervesHub.Anomalies.Metric
  alias NervesHub.AuditLogs
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.Devices.DeviceComponent
  alias NervesHub.ErrorReports.ErrorGroup
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.HealthDetections.AlarmRule
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.FlappingSettings
  alias NervesHub.HealthDetections.HealthStatusSettings
  alias NervesHub.HealthDetections.UpdateFailureSettings
  alias NervesHub.Insights.Outliers
  alias NervesHub.Products.ApiKey
  alias NervesHub.Products.Product
  alias NervesHub.Scripts.Script

  @spec audit_script_created(AuditLogs.actor(), Product.t(), Script.t()) :: :ok
  def audit_script_created(actor, product, script) do
    description =
      "#{AuditLogs.actor_name(actor)} created script named #{script.name} with id #{script.id} for product #{product.name}"

    AuditLogs.audit!(actor, product, description)
  end

  @spec audit_script_updated(AuditLogs.actor(), Product.t(), Script.t()) :: :ok
  def audit_script_updated(actor, product, script) do
    description =
      "#{AuditLogs.actor_name(actor)} updated script named #{script.name} with id #{script.id} for product #{product.name}"

    AuditLogs.audit!(actor, product, description)
  end

  @spec audit_script_deleted(AuditLogs.actor(), Product.t(), Script.t()) :: :ok
  def audit_script_deleted(actor, product, script) do
    description =
      "#{AuditLogs.actor_name(actor)} removed script named #{script.name} from product #{product.name}"

    AuditLogs.audit!(actor, product, description)
  end

  @spec audit_firmware_deleted(AuditLogs.actor(), Product.t(), Firmware.t()) :: :ok
  def audit_firmware_deleted(actor, product, firmware) do
    description =
      "#{AuditLogs.actor_name(actor)} deleted firmware #{firmware.version} (#{firmware.uuid}) from product #{product.name}"

    AuditLogs.audit!(actor, product, description)
  end

  @spec audit_component_image_added(AuditLogs.actor(), Product.t(), ComponentArtifact.t()) :: :ok
  def audit_component_image_added(actor, product, artifact) do
    description =
      "#{AuditLogs.actor_name(actor)} added image #{artifact.details["reference"]} (#{artifact.uuid}) to product #{product.name}"

    AuditLogs.audit!(actor, product, description)
  end

  @doc """
  Someone uploaded a file as a version of a component model.
  """
  @spec audit_component_artifact_uploaded(AuditLogs.actor(), Product.t(), ComponentArtifact.t()) :: :ok
  def audit_component_artifact_uploaded(actor, product, artifact) do
    description =
      "#{AuditLogs.actor_name(actor)} uploaded #{component_artifact_name(artifact)} (#{artifact.uuid}) to product #{product.name}"

    AuditLogs.audit!(actor, product, description)
  end

  @doc """
  Someone deleted a version of a component model, an uploaded file or an
  image added by reference.
  """
  @spec audit_component_artifact_deleted(AuditLogs.actor(), Product.t(), ComponentArtifact.t()) :: :ok
  def audit_component_artifact_deleted(actor, product, artifact) do
    description =
      "#{AuditLogs.actor_name(actor)} deleted #{component_artifact_name(artifact)} (#{artifact.uuid}) from product #{product.name}"

    AuditLogs.audit!(actor, product, description)
  end

  # An image added by reference is named by its reference, as when it was
  # added. A file is named by its model, key and version: the version as
  # uploaded rather than its label, which is only a name somebody gave it.
  defp component_artifact_name(%ComponentArtifact{format: :image_reference, details: %{"reference" => reference}}),
    do: "image #{reference}"

  defp component_artifact_name(%ComponentArtifact{} = artifact) do
    model =
      DeviceComponent.model_label(%{vendor: artifact.vendor, model: artifact.model, vendor_name: nil, model_name: nil})

    "#{model} #{artifact.key} #{artifact.version}"
  end

  @spec audit_api_key_created(User.t(), Product.t(), ApiKey.t()) :: :ok
  def audit_api_key_created(user, product, api_key) do
    description =
      "#{AuditLogs.actor_name(user)} created API key #{api_key.name} with the #{role_name(api_key)} role for product #{product.name}"

    AuditLogs.audit!(user, product, description)
  end

  @spec audit_api_key_deactivated(User.t(), Product.t(), ApiKey.t()) :: :ok
  def audit_api_key_deactivated(user, product, api_key) do
    description = "#{AuditLogs.actor_name(user)} deactivated API key #{api_key.name} for product #{product.name}"

    AuditLogs.audit!(user, product, description)
  end

  defp role_name(api_key) do
    case ApiKey.assigned_role(api_key) do
      %OrgRole{name: name} -> "#{name} custom"
      role -> to_string(role)
    end
  end

  @spec audit_anomaly_metrics_saved(AuditLogs.actor(), Product.t(), [Metric.t()], [Metric.t()]) :: :ok
  def audit_anomaly_metrics_saved(actor, product, was, now) do
    description =
      "#{AuditLogs.actor_name(actor)} changed the metrics anomalies watch in product #{product.name} " <>
        "from #{describe_metrics(was)} to #{describe_metrics(now)}"

    AuditLogs.audit!(actor, product, description)
  end

  # "mem_used_mb rises by at least 50, wifi_rssi falls by at least 6"
  defp describe_metrics(metrics) do
    Enum.map_join(metrics, ", ", fn %Metric{} = metric ->
      direction = if metric.direction == :down, do: "falls", else: "rises"
      "#{metric.key} #{direction} by at least #{number(metric.min_change)}"
    end)
  end

  defp number(value) when value == trunc(value), do: Integer.to_string(trunc(value))
  defp number(value), do: Float.to_string(value)

  @doc """
  Records a change to how a product's devices are judged for flapping
  connections: turning it on or off, its numbers, or both. Records nothing
  when nothing changed.
  """
  @spec audit_flapping_settings_saved(AuditLogs.actor(), Product.t(), FlappingSettings.t(), FlappingSettings.t()) :: :ok
  def audit_flapping_settings_saved(actor, product, %FlappingSettings{} = was, %FlappingSettings{} = now) do
    changes =
      Enum.reject(
        [
          was.enabled != now.enabled && "turned flapping connections #{if now.enabled, do: "on", else: "off"}",
          flapping_numbers(was) != flapping_numbers(now) &&
            "changed when flapping connections open and end from #{flapping_numbers(was)} to #{flapping_numbers(now)}"
        ],
        &(&1 == false)
      )

    if changes == [] do
      :ok
    else
      AuditLogs.audit!(
        actor,
        product,
        "#{AuditLogs.actor_name(actor)} #{Enum.join(changes, " and ")} in product #{product.name}"
      )
    end
  end

  @doc """
  Records a change to how a product's devices are judged for failing
  updates: turning it on or off, how many failures in a row confirm one, or
  both.

  Records nothing when nothing changed.
  """
  @spec audit_update_failure_settings_saved(
          AuditLogs.actor(),
          Product.t(),
          UpdateFailureSettings.t(),
          UpdateFailureSettings.t()
        ) :: :ok
  def audit_update_failure_settings_saved(
        actor,
        product,
        %UpdateFailureSettings{} = was,
        %UpdateFailureSettings{} = now
      ) do
    changes =
      Enum.reject(
        [
          was.enabled != now.enabled && "turned failing updates #{if now.enabled, do: "on", else: "off"}",
          was.confirm_after != now.confirm_after &&
            "changed when failing updates are confirmed from #{was.confirm_after} to #{now.confirm_after} failures in a row"
        ],
        &(&1 == false)
      )

    if changes == [] do
      :ok
    else
      AuditLogs.audit!(
        actor,
        product,
        "#{AuditLogs.actor_name(actor)} #{Enum.join(changes, " and ")} in product #{product.name}"
      )
    end
  end

  @spec audit_outliers_saved(AuditLogs.actor(), Product.t(), Product.t()) :: :ok
  def audit_outliers_saved(actor, %Product{} = product, %Product{} = was) do
    changes =
      Enum.reject(
        [
          was.outliers_enabled != product.outliers_enabled &&
            "turned outliers #{if product.outliers_enabled, do: "on", else: "off"}",
          Enum.sort_by(Outliers.settings(was), & &1.key) != Enum.sort_by(Outliers.settings(product), & &1.key) &&
            "changed the metrics outliers compare from #{outlier_metrics(was)} to #{outlier_metrics(product)}"
        ],
        &(&1 == false)
      )

    if changes == [] do
      :ok
    else
      AuditLogs.audit!(
        actor,
        product,
        "#{AuditLogs.actor_name(actor)} #{Enum.join(changes, " and ")} in product #{product.name}"
      )
    end
  end

  # "cpu_usage_percent either way by at least 10, wifi_rssi lower": each
  # metric by its key, which way it's flagged and its minimum difference.
  defp outlier_metrics(product) do
    product
    |> Outliers.settings()
    |> Enum.map_join(", ", fn %{key: key, direction: direction, min_difference: least} ->
      way =
        case direction do
          :higher -> "higher"
          :lower -> "lower"
          :either -> "either way"
        end

      Enum.join([key, way] ++ if(least, do: ["by at least #{format_number(least)}"], else: []), " ")
    end)
  end

  defp format_number(number) when number == trunc(number), do: Integer.to_string(trunc(number))
  defp format_number(number), do: Float.to_string(number)

  @doc """
  Records a change to a product's alarm settings.

  Lists only the rules added, removed or given another level, then the
  default and the minutes where they changed, so an edit to one of 50 rules
  stays short. Writes nothing when nothing changed.
  """
  @spec audit_alarm_settings_saved(AuditLogs.actor(), Product.t(), AlarmSettings.t(), AlarmSettings.t()) :: :ok
  def audit_alarm_settings_saved(actor, product, %AlarmSettings{} = was, %AlarmSettings{} = now) do
    rules = rule_changes(was, now)

    changes =
      Enum.filter(
        [
          rules != [] && "changed what alarms count as: #{Enum.join(rules, ", ")}",
          alarm_minutes(was) != alarm_minutes(now) &&
            "changed when alarm detections confirm and end from #{alarm_minutes(was)} to #{alarm_minutes(now)}"
        ],
        &is_binary/1
      )

    if changes == [] do
      :ok
    else
      AuditLogs.audit!(
        actor,
        product,
        "#{AuditLogs.actor_name(actor)} #{Enum.join(changes, " and ")} in product #{product.name}"
      )
    end
  end

  # ["added \"SoilProbe.*\" as Warning", "removed \"disk_full\"",
  # "\"Probe.Timeout\" from Warning to Unhealthy", "\"disk_full\" from Warning
  # to ignored", "any other from nothing to Warning"], in the order of the
  # rules after the change, then those removed. Built-in rules are among them,
  # so a product's own rule taking a built-in's place, or giving it back,
  # reads as a change to it. A pattern is a device's name for its alarm, so
  # it's quoted.
  defp rule_changes(%AlarmSettings{} = was, %AlarmSettings{} = now) do
    before = was |> AlarmSettings.rules() |> Map.new(&{&1.pattern, AlarmRule.choice(&1)})
    after_rules = AlarmSettings.rules(now)
    kept = MapSet.new(after_rules, & &1.pattern)

    added_or_changed =
      for rule <- after_rules, choice = AlarmRule.choice(rule), Map.get(before, rule.pattern) != choice do
        case Map.fetch(before, rule.pattern) do
          {:ok, was_choice} -> "\"#{rule.pattern}\" from #{counted_as(was_choice)} to #{counted_as(choice)}"
          :error -> "added \"#{rule.pattern}\" as #{counted_as(choice)}"
        end
      end

    removed =
      for %{pattern: pattern} <- AlarmSettings.rules(was),
          not MapSet.member?(kept, pattern),
          do: "removed \"#{pattern}\""

    default =
      if was.default == now.default,
        do: [],
        else: ["any other from #{counted_as(was.default)} to #{counted_as(now.default)}"]

    added_or_changed ++ removed ++ default
  end

  # "confirmed 10 minutes after it's raised, ended 15 minutes after it clears"
  defp alarm_minutes(%AlarmSettings{} = settings) do
    "confirmed #{settings.confirm_minutes} minutes after it's raised, ended #{settings.clear_minutes} minutes after it clears"
  end

  @spec audit_health_status_saved(AuditLogs.actor(), Product.t(), HealthStatusSettings.t(), HealthStatusSettings.t()) ::
          :ok
  def audit_health_status_saved(actor, product, %HealthStatusSettings{} = was, %HealthStatusSettings{} = now) do
    changes =
      for kind <- HealthStatusSettings.kinds(), Map.fetch!(was, kind) != Map.fetch!(now, kind) do
        "#{counted_kind(kind)} from #{counted_as(Map.fetch!(was, kind))} to #{counted_as(Map.fetch!(now, kind))}"
      end

    if changes == [] do
      :ok
    else
      AuditLogs.audit!(
        actor,
        product,
        "#{AuditLogs.actor_name(actor)} changed what counts toward health status in product #{product.name}: " <>
          Enum.join(changes, ", ")
      )
    end
  end

  defp counted_kind(:threshold_warning), do: "a threshold at its warning level"
  defp counted_kind(:threshold_alert), do: "a threshold at its alert level"
  defp counted_kind(:flapping), do: "a flapping connection"
  defp counted_kind(:update_failure), do: "failing updates"
  defp counted_kind(:anomaly), do: "an anomaly"
  defp counted_kind(:outlier), do: "an outlier"

  defp counted_as(:none), do: "nothing"
  defp counted_as(:warning), do: "Warning"
  defp counted_as(:unhealthy), do: "Unhealthy"
  defp counted_as(:ignore), do: "ignored"

  # "3 drops in 60 minutes, confirmed 90 minutes on, ended after 2 hours connected"
  defp flapping_numbers(%FlappingSettings{} = settings) do
    hours = if settings.hold_hours == 1, do: "1 hour", else: "#{settings.hold_hours} hours"

    "#{settings.drops} drops in #{settings.window_minutes} minutes, confirmed #{settings.confirm_minutes} minutes on, " <>
      "ended after #{hours} connected"
  end

  @spec audit_error_group_resolved(AuditLogs.actor(), Product.t(), ErrorGroup.t()) :: :ok
  def audit_error_group_resolved(actor, product, group) do
    description =
      "#{AuditLogs.actor_name(actor)} marked error #{group.id} (#{group.reason}) as resolved for product #{product.name}"

    AuditLogs.audit!(actor, product, description)
  end

  @spec audit_error_group_muted(AuditLogs.actor(), Product.t(), ErrorGroup.t()) :: :ok
  def audit_error_group_muted(actor, product, group) do
    description =
      "#{AuditLogs.actor_name(actor)} muted error #{group.id} (#{group.reason}) for product #{product.name}"

    AuditLogs.audit!(actor, product, description)
  end

  @spec audit_extension_set_for_devices(AuditLogs.actor(), Product.t(), String.t(), boolean(), non_neg_integer()) :: :ok
  def audit_extension_set_for_devices(actor, product, extension, enabled, count) do
    description =
      "#{AuditLogs.actor_name(actor)} #{(enabled && "enabled") || "disabled"} the #{extension} extension on #{count} device(s) in product #{product.name}"

    AuditLogs.audit!(actor, product, description)
  end

  @spec audit_error_group_reopened(AuditLogs.actor(), Product.t(), ErrorGroup.t()) :: :ok
  def audit_error_group_reopened(actor, product, group) do
    description =
      "#{AuditLogs.actor_name(actor)} reopened error #{group.id} (#{group.reason}) for product #{product.name}"

    AuditLogs.audit!(actor, product, description)
  end
end
