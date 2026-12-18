defmodule NervesHub.DeviceEvents do
  @moduledoc """
  Encapsulation of events to be sent to devices or the device channel
  """

  alias NervesHub.AuditLogs
  alias NervesHub.AuditLogs.DeviceTemplates
  alias NervesHub.Devices
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceMessages
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.UpdatePayload
  alias NervesHub.Devices.Updates
  alias NervesHub.Firmwares
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.FirmwareUpdates
  alias NervesHub.HealthDetections.Status
  alias NervesHub.Integrations
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.Repo
  alias NervesHub.Webhooks.Payloads
  alias Phoenix.Channel.Server, as: ChannelServer

  def updated(device) do
    broadcast(device, "updated", %{})
  end

  def deployment_cleared(device) do
    broadcast(device, "deployment_updated", %{deployment_id: nil})
  end

  def deployment_assigned(device) do
    broadcast(device, "deployment_updated", %{deployment_id: device.deployment_id})
  end

  def moved_product(device) do
    disconnect(device)
  end

  @doc """
  Closes the connection of a device that has just been deleted.

  It is refused when it tries again: certificate authentication rejects a
  deleted device, a device key stops authenticating with it, and a product key
  cannot create a new device under its identifier.
  """
  def deleted(device) do
    disconnect(device)
  end

  @doc """
  Closes the connections of the devices in products that have just been
  deleted, on their own or along with their org.

  They are refused when they try again: `NervesHub.DeviceLink.Authentication`
  turns away a device whose product has been deleted, however it authenticates.
  """
  @spec products_deleted([pos_integer()]) :: :ok
  def products_deleted(product_ids) do
    product_ids
    |> Devices.connected_device_ids()
    |> Enum.each(&disconnect(%{id: &1}))
  end

  @doc """
  Closes a device's connection so that it connects again, as someone asked
  from the web UI or the API. The connection ends with the reason
  `:reconnect_requested`.
  """
  @spec reconnect(%{:id => pos_integer(), optional(atom()) => any()}) :: :ok
  def reconnect(device) do
    disconnect(device, :reconnect_requested)
  end

  # `reason` travels in the payload for `NervesHubWeb.DeviceSocket` to record
  # as the connection's `disconnected_reason`. Sockets that do not look for it
  # close all the same.
  defp disconnect(%{id: device_id}, reason \\ nil) do
    payload = if reason, do: %{reason: Atom.to_string(reason)}, else: %{}

    :ok =
      ChannelServer.broadcast(NervesHub.PubSub, "device_socket:#{device_id}", "disconnect", payload)
  end

  @doc """
  The topic a device connection authenticating with a shared secret key
  subscribes to, before the key is looked up, to hear that it was deactivated.
  """
  @spec shared_secret_topic(String.t()) :: String.t()
  def shared_secret_topic(key), do: "shared_secret:#{key}"

  @doc """
  Closes the connections authenticated with a device key that has just been
  deactivated, and only those.
  """
  def shared_secret_deactivated(%{key: key}) do
    :ok = ChannelServer.broadcast(NervesHub.PubSub, shared_secret_topic(key), "disconnect", %{reason: "key_revoked"})
  end

  @doc """
  Asks the device to identify itself, as `actor`. `via:` names where the
  request came from, for the audit log, when it was not the dashboard or API.
  """
  def identify(device, actor, opts \\ []) do
    Repo.transact(fn ->
      DeviceTemplates.audit_request_action(actor, device, :identify, opts[:via])

      broadcast(device, "identify", %{})

      {:ok, device}
    end)
  end

  @doc """
  Asks the device to reboot, as `actor`. `via:` names where the request came
  from, for the audit log, when it was not the dashboard or API.
  """
  def reboot(device, actor, opts \\ []) do
    Repo.transact(fn ->
      DeviceTemplates.audit_reboot(actor, device, opts[:via])

      broadcast(device, "reboot", %{})

      {:ok, device}
    end)
  end

  @doc """
  Sends the device the deployment group's target firmware.

  Refused with `{:error, :already_updating}` when the device has an update in
  progress. The orchestrator only picks devices without one, but a person
  skipping the queue, a manual push or the device asking for itself can get
  there first.
  """
  @spec schedule_update(integer(), DeploymentGroup.t(), keyword()) ::
          {:ok, DeviceUpdateAttempt.t()} | {:error, :already_updating}
  def schedule_update(device_id, deployment_group, opts \\ []) do
    Logger.metadata(device_id: device_id)

    deployment_group =
      ManagedDeployments.load_current_release(deployment_group)
      |> Repo.preload([:org])

    priority_queue = Keyword.get(opts, :priority_queue, false)

    Repo.transact(fn ->
      device = Devices.get_device(device_id)

      # A required release can put different firmware ahead of the current release
      target_release = ManagedDeployments.target_release(deployment_group, device)

      inflight_changeset =
        DeviceUpdateAttempt.deployment_requested_changeset(
          deployment_group,
          device_id,
          priority_queue,
          target_release,
          health_status(device_id)
        )

      with {:ok, inflight_update} <- insert_inflight_update(inflight_changeset) do
        send_scheduled_update(device, deployment_group, target_release, inflight_update, opts)
      end
    end)
    |> case do
      # Only once the inflight row is committed. The device answers within a
      # round trip, and its first report looks for that row: told any sooner, it
      # finds none, inserts its own, and collides with this one as it commits.
      {:ok, {device, update_payload, inflight_update}} ->
        broadcast(device, "update", update_payload)
        {:ok, inflight_update}

      res ->
        res
    end
  end

  # Kept on the attempt for a workflow's monitor step, which compares it with
  # the device's status after the update. A device never judged has no row.
  defp health_status(device_id) do
    case Status.current(device_id) do
      %{status: status} -> status
      nil -> :unknown
    end
  end

  defp send_scheduled_update(device, deployment_group, target_release, inflight_update, opts) do
    update_opts =
      if proxy_url = get_in(deployment_group.org.settings.firmware_proxy_url) do
        [firmware_proxy_url: proxy_url, target_release: target_release]
      else
        [target_release: target_release]
      end

    update_payload =
      case Updates.resolve_update(device, deployment_group, update_opts) do
        # The device sends the attempt's ID back with what it reports on it.
        %{update_available: true} = payload -> %{payload | update_id: inflight_update.uuid}
        payload -> payload
      end

    device = %{device | deployment_group: deployment_group}

    cond do
      opts[:user] ->
        DeviceTemplates.audit_pushed_available_update(opts[:user], device, target_release.firmware)

      opts[:initiated_by] == :device ->
        DeviceTemplates.audit_device_requested_update(device, deployment_group, target_release.firmware)

      true ->
        DeviceTemplates.audit_device_deployment_group_update_triggered(
          device,
          deployment_group,
          target_release.firmware
        )
    end

    # The device is told even when there is nothing to send (it is blocked, or
    # already running the target), and only a real update is an event worth
    # telling anyone about.
    if update_payload.update_available do
      :ok =
        Integrations.dispatch(device.product_id, "device.firmware_update.scheduled", fn ->
          Payloads.firmware_update_scheduled(device, target_release.firmware, initiated_by(opts), deployment_group)
        end)
    end

    # A device asking for firmware and a deployment group sending it are the
    # same delivery but not the same event, and conflating them would hide how
    # much of a fleet is driving its own updates.
    event = if opts[:initiated_by] == :device, do: :device_requested, else: :automatic

    :telemetry.execute([:nerves_hub, :devices, :update, event], %{count: 1}, %{
      identifier: device.identifier,
      firmware_uuid: inflight_update.firmware_uuid
    })

    {:ok, {device, update_payload, inflight_update}}
  end

  @doc """
  A device that manages its own updates asked for one.

  Answers with the deployment group's target firmware, or the reason there is
  none to give. A device asking for an update is treated the same way as a person
  pushing one to it: the request is honoured if there is an update to send, and
  the deployment group's pacing does not apply.

  That pacing exists to stop the orchestrator pushing to more devices than a
  fleet's bandwidth can take. A device that manages its own updates has already
  decided this is a moment it can afford one, which is a judgement it is better
  placed to make than the server is, and holding it back only means it asks
  again later.

  A device that is already updating is refused. It would reject the second
  update and carry on with the one it has, and there is a single inflight row
  per device, so the progress it reports for the running update would be recorded
  against the request that replaced it. A device that is not really updating has
  its row cleared by `NervesHub.Workers.ExpireInflightUpdates` soon enough, and
  can ask again then.
  """
  @spec device_requested_update(Device.t()) ::
          :ok | {:error, :no_deployment_group | :no_update | :already_updating}
  def device_requested_update(%Device{deployment_id: nil}), do: {:error, :no_deployment_group}

  def device_requested_update(%Device{} = device) do
    {:ok, deployment_group} = ManagedDeployments.get_deployment_group(device)

    cond do
      not match?(%{available?: true}, Updates.check_update(device)) ->
        {:error, :no_update}

      not is_nil(FirmwareUpdates.inflight_update_for(device)) ->
        {:error, :already_updating}

      true ->
        with {:ok, _inflight} <- schedule_update(device.id, deployment_group, initiated_by: :device), do: :ok
    end
  end

  @doc """
  A person, or a product API key, sent firmware to the device.

  Refused with `{:error, :already_updating}` when the device has an update in
  progress, for the reason `device_requested_update/1` gives: the device would
  turn the second update down and carry on with the first, and the progress it
  reports would be recorded against the wrong request. The firmware can be sent
  again once the running update ends, or once
  `NervesHub.Workers.ExpireInflightUpdates` clears it.
  """
  @spec manual_update(Device.t(), Firmware.t(), AuditLogs.actor(), keyword()) ::
          {:ok, Device.t()} | {:error, :already_updating}
  def manual_update(device, firmware, actor, opts \\ []) do
    Repo.transact(fn ->
      with {:ok, inflight_update} <-
             insert_inflight_update(DeviceUpdateAttempt.manual_requested_changeset(device.id, firmware)) do
        send_manual_update(device, firmware, inflight_update, actor, opts)
      end
    end)
    |> case do
      {:ok, {device, payload}} ->
        broadcast(device, "update", payload)
        {:ok, device}

      res ->
        res
    end
  end

  # A device has one update in progress at most, so the unique index over its
  # attempts in progress is what says the device is already updating. Checking
  # for a row first would leave a gap for two requests to race through.
  defp insert_inflight_update(changeset) do
    changeset
    |> Repo.insert()
    |> case do
      {:error, %Ecto.Changeset{errors: [device_id: {_, [constraint: :unique, constraint_name: _]}]}} ->
        {:error, :already_updating}

      {:ok, attempt} = result ->
        # A late report goes to the device's latest attempt, which this is now,
        # so an earlier one still waiting out its pause can't be reopened. Its
        # outcome is recorded here, ahead of anything this one records.
        _ = FirmwareUpdates.record_unanswered_outcomes(device_id: attempt.device_id)
        result

      result ->
        result
    end
  end

  defp send_manual_update(device, firmware, inflight_update, actor, opts) do
    # When a delta is being sent it is the delta that the device downloads, so
    # it is the delta that describes the download.
    {:ok, firmware_or_delta} =
      if opts[:delta], do: Firmwares.get_delta(device, firmware), else: {:ok, firmware}

    {:ok, url} = Firmwares.get_firmware_url(firmware_or_delta)

    firmware_url =
      if opts[:firmware_proxy_url] do
        opts[:firmware_proxy_url] <> "?firmware=#{Base.url_encode64(url, padding: false)}"
      else
        url
      end

    {:ok, meta} = Firmwares.metadata_from_firmware(firmware)
    {:ok, device} = Updates.pause_automatic_updates(device, actor)

    DeviceTemplates.audit_firmware_pushed(actor, device, firmware)

    :ok =
      Integrations.dispatch(device.product_id, "device.firmware_update.scheduled", fn ->
        Payloads.firmware_update_scheduled(device, firmware, "user", nil)
      end)

    payload = %UpdatePayload{
      update_available: true,
      firmware_url: firmware_url,
      firmware_meta: meta,
      size: firmware_or_delta.size,
      checksum: firmware_or_delta.checksum,
      partials_checksums: firmware_or_delta.partials_checksums,
      update_id: inflight_update.uuid
    }

    :telemetry.execute([:nerves_hub, :devices, :update, :manual], %{count: 1})

    {:ok, {device, payload}}
  end

  defp initiated_by(opts) do
    cond do
      opts[:user] -> "user"
      opts[:initiated_by] == :device -> "device"
      true -> "deployment_group"
    end
  end

  def topic(%Device{id: id}) do
    "device:#{id}"
  end

  defp broadcast(device, event, payload) do
    :ok = record_send(device, event, payload)
    :ok = ChannelServer.broadcast(NervesHub.PubSub, topic(device), event, payload)
  end

  # `NervesHubWeb.DeviceChannel` intercepts these two, so they stop at the
  # channel and are turned into other messages — the device never sees them,
  # and recording them here would claim a send that did not happen. Everything
  # else on this topic is fastlaned straight to the device's transport, which
  # means this broadcast is the only place it can be seen at all.
  defp record_send(_device, event, _payload) when event in ["updated", "deployment_updated"], do: :ok

  defp record_send(device, event, payload) do
    DeviceMessages.record(device, :sent, :device, event, payload)
  end
end
