defmodule NervesHub.AuditLogs.ProductTemplates do
  alias NervesHub.Accounts.OrgRole
  alias NervesHub.Accounts.User
  alias NervesHub.AuditLogs
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.Devices.DeviceComponent
  alias NervesHub.ErrorReports.ErrorGroup
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.Products.ApiKey
  alias NervesHub.Products.Product
  alias NervesHub.ScriptRunners.ScriptRunner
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

  @spec audit_script_runner_created(AuditLogs.actor(), Product.t(), ScriptRunner.t()) :: :ok
  def audit_script_runner_created(actor, product, script_runner) do
    description =
      "#{AuditLogs.actor_name(actor)} ran a script named #{script_runner.name} with id #{script_runner.id} on " <>
        "#{script_runner.device_count} devices in product #{product.name}, targeted by " <>
        ScriptRunner.filter_type_label(script_runner.filter_type)

    AuditLogs.audit!(actor, product, description)
  end

  @spec audit_script_runner_deleted(AuditLogs.actor(), Product.t(), ScriptRunner.t()) :: :ok
  def audit_script_runner_deleted(actor, product, script_runner) do
    description =
      "#{AuditLogs.actor_name(actor)} deleted the script run named #{script_runner.name} with id #{script_runner.id} " <>
        "from product #{product.name}"

    AuditLogs.audit!(actor, product, description)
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
