defmodule NervesHubWeb.API.DeviceJSON do
  @moduledoc false

  alias NervesHub.Devices.DeviceComponent
  alias NervesHub.Devices.DeviceConnection
  alias NervesHubWeb.API.DeviceSharedSecretJSON

  @doc """
  Renders a list of devices.
  """
  def index(%{devices: devices, pagination: pagination}) do
    %{
      data: for(device <- devices, do: device(device)),
      pagination: pagination
    }
  end

  @doc """
  Renders a device. When the device was created with a shared secret, the
  secret is included, the only time it is returned.
  """
  def show(%{device: device, shared_secret: %{} = auth}) do
    %{
      data: Map.put(device(device), :shared_secret, DeviceSharedSecretJSON.with_secret(auth))
    }
  end

  def show(%{device: device}) do
    %{
      data: device(device)
    }
  end

  @doc "Renders a device's components, each with the updates on it that aren't done."
  def components(%{components: components, updates: updates}) do
    data =
      for component <- components do
        %{
          namespace: component.namespace,
          vendor: component.vendor,
          model: component.model,
          serial: component.serial,
          name: component.name,
          status: DeviceComponent.status(component),
          versions: component.versions,
          state: Map.new(component.state, fn {name, %{"value" => value}} -> {name, value} end),
          updates:
            for %{artifact: artifact, state: state, status: status} <- Map.get(updates, component.id, []) do
              %{
                key: artifact.key,
                version: artifact.version,
                label: artifact.label,
                state: state,
                progress: status.progress,
                reason: status.reason,
                detail: status.detail
              }
            end
        }
      end

    %{data: data}
  end

  defp device(device) do
    %{
      identifier: device.identifier,
      description: device.description,
      tags: device.tags,
      online: connection_status(device),
      connection_status: connection_status(device),
      sleep: sleep(device),
      firmware_metadata: device.firmware_metadata,
      version: version(device),
      deployment_group: deployment_group(device.deployment_group),
      updates_enabled: device.update_mode != :off,
      update_mode: device.update_mode,
      managed_updates_allowed: device.managed_updates_allowed,
      updates_blocked_until: device.updates_blocked_until,
      # do we need these?
      org_name: device.org.name,
      product_name: device.product.name,
      # deprecated
      last_communication: connection_last_seen_at(device),
      deleted: deleted(device)
    }
  end

  defp deployment_group(nil), do: nil

  defp deployment_group(deployment_group) do
    %{
      firmware_uuid: deployment_group.current_release.firmware.uuid,
      firmware_version: deployment_group.current_release.firmware.version,
      is_active: deployment_group.is_active,
      name: deployment_group.name
    }
  end

  defp version(%{firmware_metadata: nil}), do: "unknown"
  defp version(%{firmware_metadata: %{version: vsn}}), do: vsn

  defp connection_last_seen_at(%{latest_connection: nil}), do: "never"

  defp connection_last_seen_at(%{latest_connection: latest_connection}), do: to_string(latest_connection.last_seen_at)

  defp connection_status(%{latest_connection: %{status: status}}), do: status
  defp connection_status(_), do: :not_seen

  # Present from when the device says it is going to sleep until it connects
  # again: see `DeviceConnection.sleep_state/2`.
  defp sleep(%{latest_connection: %DeviceConnection{} = connection}) do
    case DeviceConnection.sleep_state(connection) do
      nil ->
        nil

      state ->
        %{
          state: state,
          mode: if(connection.disconnected_reason == :light_sleep, do: :light, else: :deep),
          expected_wake_at: connection.expected_wake_at
        }
    end
  end

  defp sleep(_device), do: nil

  defp deleted(%{deleted_at: nil}), do: false
  defp deleted(%{deleted_at: _}), do: true
end
