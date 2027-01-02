defmodule NervesHub.DeviceLink do
  @moduledoc """
  Encapsulation of device connection workflow logic
  """

  alias NervesHub.Accounts
  alias NervesHub.Archives
  alias NervesHub.AuditLogs.DeviceTemplates
  alias NervesHub.Consoles
  alias NervesHub.DeviceEvents
  alias NervesHub.DeviceLink.Authentication
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.DeviceLink.Effect
  alias NervesHub.DeviceLink.Session
  alias NervesHub.Devices
  alias NervesHub.Devices.ClientLibrary
  alias NervesHub.Devices.ConnectionRefusals
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.Deployments
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Devices.DeviceMessages
  alias NervesHub.Devices.ReportedMetadata
  alias NervesHub.Devices.Updates
  alias NervesHub.Extensions
  alias NervesHub.Extensions.Dispatch, as: ExtensionDispatch
  alias NervesHub.Extensions.PubSub, as: ExtensionsPubSub
  alias NervesHub.Firmwares
  alias NervesHub.Firmwares.UpdateTool
  alias NervesHub.Firmwares.UpdateTool.Fwup
  alias NervesHub.FirmwareUpdates
  alias NervesHub.Helpers.JSONB
  alias NervesHub.Helpers.Logging
  alias NervesHub.ManagedDeployments
  alias NervesHub.ProductNotifications
  alias NervesHub.Repo
  alias Phoenix.Channel.Server, as: ChannelServer
  alias Phoenix.Socket.Broadcast

  require Logger

  # The device API version that introduced device-managed updates. Devices below
  # it have no handler for `update_mode` and would only log it as unknown, so it
  # is not sent to them unasked — and they cannot ask for firmware either, which
  # is why one arriving in that mode is put back on automatic.
  @update_mode_api_version ">= 2.4.0"

  # ------------------------------------------------------------------------
  # Device channel
  #
  # Four entry points covering everything that can happen on a device's link:
  # it joins, it says something, something in the platform addresses it, or a
  # broadcast needs handling before the device sees it. Each takes the session
  # and returns a new one plus effects — see `NervesHub.DeviceLink.Effect`.
  # ------------------------------------------------------------------------

  @doc """
  The device has joined its channel.
  """
  @spec device_join(DeviceInfo.t(), params :: map()) ::
          {:ok, Session.t(), [Effect.t()]} | {:error, any()}
  def device_join(device_info, params) do
    :ok = DeviceMessages.record(device_info, :received, :device, "join", params)

    case do_device_join(device_info, params) do
      {:ok, session, effects} ->
        :ok = record_pushes(device_info, :device, effects)
        {:ok, session, effects}

      other ->
        other
    end
  end

  defp do_device_join(device_info, params) do
    params = sanitize_device_api_version(params)

    case join(device_info, params) do
      {:ok, device_info} ->
        device_info = revert_update_mode_if_unsupported(device_info, params["device_api_version"])

        session = %Session{
          device_info: device_info,
          device_api_version: params["device_api_version"],
          currently_downloading_uuid: params["currently_downloading_uuid"]
        }

        {session, effects} = follow_deployment_group(session)

        {:ok, session, effects ++ [{:send_self, {:after_join, params}}]}

      error ->
        :telemetry.execute([:nerves_hub, :devices, :join_failure], %{count: 1}, %{
          identifier: device_info.device_identifier,
          channel: "device",
          error: error
        })

        {:error, error}
    end
  end

  # A :device_managed device on firmware that predates the feature cannot ask for
  # updates, and the orchestrator does not push to one — so it would sit on that
  # firmware indefinitely. Returning it to automatic gets it moving again; the
  # operator sees why in the audit log, and can set it back once the device is on
  # firmware that can manage itself.
  defp revert_update_mode_if_unsupported(%{device_update_mode: :device_managed} = device_info, version) do
    if Version.match?(version, @update_mode_api_version) do
      device_info
    else
      device = Devices.get_device(device_info.device_id)

      case Updates.revert_unsupported_update_mode(device) do
        {:ok, device} ->
          %{device_info | device_update_mode: device.update_mode}

        error ->
          # The device stays stranded, which is the thing this function exists to
          # prevent, and it will go on connecting as if nothing were wrong. So it
          # is raised where someone will see it rather than swallowed.
          :telemetry.execute([:nerves_hub, :devices, :update_mode_revert_failed], %{count: 1}, %{
            device_id: device.id,
            identifier: device.identifier,
            reason: inspect(error)
          })

          _ = ProductNotifications.create_update_mode_revert_failed_notification!(device)

          device_info
      end
    end
  end

  defp revert_update_mode_if_unsupported(device_info, _version), do: device_info

  @doc """
  The device sent us something.
  """
  @spec device_message(Session.t(), event :: String.t(), payload :: map()) :: {Session.t(), [Effect.t()]}
  def device_message(session, event, payload) do
    :ok = DeviceMessages.record(session.device_info, :received, :device, event, payload)

    session
    |> do_device_message(event, payload)
    |> record_effect_pushes(:device)
  end

  defp do_device_message(session, "firmware_validated", _payload) do
    :ok = firmware_validated(session.device_info)
    {session, []}
  end

  # `fwup_progress` is what every deployed nerves_hub_link sends, and devices in
  # the field cannot be made to send anything else, so it can never be retired.
  # `update_progress` is the same message under a name that does not presume
  # fwup, and is what a non-Nerves agent should send. Both carry the same
  # payload: a `value` percentage, an optional `stage`, and the `update_id` the
  # update was sent with, from a client that knows it.
  defp do_device_message(session, event, %{"value" => percent} = params)
       when event in ["fwup_progress", "update_progress"] do
    {stage, percent} =
      case {params["stage"], percent} do
        {nil, 100} -> {"completed", nil}
        {nil, _} -> {"updating", percent}
        {stage, _} -> {stage, percent}
      end

    :ok =
      status_update(session.device_info, %{
        "status" => stage,
        "progress" => percent,
        "update_id" => params["update_id"]
      })

    {session, []}
  end

  # The kinds of network the device is connected over ("ethernet", "wifi",
  # "cellular"), stored in the connection's `metadata`.
  defp do_device_message(session, "connection_types", %{"values" => values}) do
    case connection_types(values) do
      {:ok, types, dropped} ->
        if dropped > 0 do
          Logger.warning(
            "[DeviceLink] dropped #{dropped} of the connection types #{session.device_info.device_identifier} sent"
          )
        end

        case update_connection_metadata(session.device_info.connection_ref, %{"connection_types" => types}) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "[DeviceLink] couldn't store the connection types #{session.device_info.device_identifier} sent: " <>
                inspect(reason)
            )
        end

      :error ->
        Logger.warning(
          "[DeviceLink] #{session.device_info.device_identifier} sent connection types that aren't a list: " <>
            inspect(values, limit: 5, printable_limit: 64)
        )
    end

    {session, []}
  end

  defp do_device_message(session, "status_update", params) do
    :ok = status_update(session.device_info, params)
    {session, []}
  end

  # A device asking whether there is firmware waiting for it. Read-only, allowed
  # in every update mode — a frozen device can still tell its user that an update
  # exists and an administrator needs to act.
  defp do_device_message(session, "check_update", _payload) do
    device = Devices.get_device(session.device_info.device_id)
    result = Updates.check_update(device)

    {session,
     [
       {:push, "update_available", %{"available" => result.available?, "firmware_meta" => result.firmware_meta}}
     ]}
  end

  # A device asking for the firmware itself. On success the update is broadcast on
  # the device's own topic and fastlaned to it, so there is nothing to push here.
  defp do_device_message(session, "request_update", _payload) do
    device = Devices.get_device(session.device_info.device_id)

    case DeviceEvents.device_requested_update(device) do
      :ok ->
        {session, []}

      {:error, reason} ->
        {session, [{:push, "update_rejected", %{"reason" => to_string(reason)}}]}
    end
  end

  # A device moving itself between automatic and device-managed updates. Whether
  # it may is decided in `Updates.set_update_mode/3`; either way it is told the
  # mode it actually has now, so a refusal cannot leave the two disagreeing.
  defp do_device_message(session, "set_update_mode", %{"mode" => mode}) do
    device = Devices.get_device(session.device_info.device_id)

    case parse_update_mode(mode) do
      {:ok, mode} ->
        case Updates.set_update_mode(device, mode, :device) do
          {:ok, device} ->
            session = put_in(session.device_info.device_update_mode, device.update_mode)
            {session, update_mode_reply(device)}

          {:error, :not_permitted} ->
            {session, update_mode_reply(device, "not_permitted")}

          _error ->
            {session, update_mode_reply(device, "error")}
        end

      :error ->
        {session, update_mode_reply(device, "unknown_mode")}
    end
  end

  # The device is about to go, and says why, so the connection ends with a
  # reason rather than looking like a failure. See `Connections.device_leaving/3`.
  defp do_device_message(session, "rebooting", _payload) do
    _ = Connections.device_leaving(session.device_info.connection_ref, :rebooting)
    {session, []}
  end

  # A device that sleeps between reports, saying so before it goes, and how
  # long for when it knows. See docs/device_sleep.md.
  defp do_device_message(session, "sleeping", payload) do
    payload = if is_map(payload), do: payload, else: %{}

    _ =
      Connections.device_leaving(
        session.device_info.connection_ref,
        sleep_reason(payload["mode"]),
        expected_wake_at(payload["duration_ms"])
      )

    {session, []}
  end

  # How the connecting code pushed after the device joined went.
  defp do_device_message(session, "scripts/run", %{"ref" => "connecting_code"} = payload) do
    case connecting_code_outcome(payload) do
      :ok ->
        :telemetry.execute([:nerves_hub, :devices, :connecting_code_success], %{count: 1})

      {:error, reason} ->
        :telemetry.execute([:nerves_hub, :devices, :connecting_code_failure], %{count: 1}, %{
          identifier: session.device_info.device_identifier,
          output: payload["output"]
        })

        :ok = notify_connecting_code_failure(session.device_info, reason)
    end

    {session, []}
  end

  defp do_device_message(session, "scripts/run", params) do
    ref = params["ref"]

    case session.script_refs[ref] do
      nil ->
        # Either the script already timed out, or the device answered twice.
        {session, []}

      pid ->
        output =
          [params["output"], params["return"]]
          |> Enum.join("\n")
          |> String.trim()

        send(pid, {:output, output})

        # The script answered, so release the reference and the timeout that was
        # only there in case it never did.
        {release_script_ref(session, ref), [cancel_script_timeout(ref)]}
    end
  end

  defp do_device_message(session, "report_network_interface", %{"interface" => interface}) do
    case report_network_interface(session.device_info, interface) do
      {:ok, device_info} ->
        {%{session | device_info: device_info}, []}

      :unchanged ->
        {session, []}

      :error ->
        Logger.warning("[DeviceChannel] could not update device network interface.")
        {session, []}
    end
  end

  # Sent once per join and again when it changes; see docs/device_metadata.md.
  # A payload that isn't an object is passed on, so it's reported as such.
  defp do_device_message(session, "report_device_metadata", payload) do
    metadata = if is_map(payload) and not is_struct(payload), do: payload["metadata"], else: payload
    :ok = ReportedMetadata.merge(session.device_info, metadata)
    {session, []}
  end

  defp do_device_message(session, event, params) do
    # Ignore unhandled messages so that it doesn't crash the link process
    # preventing cascading problems.
    :telemetry.execute([:nerves_hub, :devices, :unhandled_in], %{count: 1}, %{
      identifier: session.device_info.device_identifier,
      msg: event,
      params: params
    })

    {session, []}
  end

  @doc """
  Something in the platform addressed this device's link directly.
  """
  @spec device_notify(Session.t(), message :: term()) :: {Session.t(), [Effect.t()]}
  def device_notify(session, message) do
    session
    |> do_device_notify(message)
    |> record_effect_pushes(:device)
  end

  defp do_device_notify(session, {:after_join, params}) do
    :ok = after_join(session.device_info, params)

    effects =
      session.device_info
      |> connecting_code_text()
      |> connecting_code_effects(session)

    {session, effects ++ current_update_mode_effects(session)}
  end

  # we can ignore this message
  defp do_device_notify(session, %Broadcast{event: "deployments/update"}), do: {session, []}

  # listen for notifications about archive updates for deployment groups
  defp do_device_notify(session, %Broadcast{event: "archives/updated"}) do
    :ok = maybe_send_archive(session.device_info, session.device_api_version, audit_log: true)
    {session, []}
  end

  # The device's group got a release without new firmware, or was resumed. The
  # components extension decides what the device is sent, and drops this if
  # it isn't attached.
  defp do_device_notify(session, %Broadcast{event: "components/updated"}) do
    :ok = ExtensionsPubSub.send_to_extension(session.device_info.device_id, :components, :send_target_versions)
    {session, []}
  end

  defp do_device_notify(session, {:run_script, pid, text}) do
    if safe_to_run_scripts?(session) do
      ref = Base.encode64(:crypto.strong_rand_bytes(4), padding: false)
      session = %{session | script_refs: Map.put(session.script_refs, ref, pid)}

      {session,
       [
         {:push, "scripts/run", %{"text" => text, "ref" => ref}},
         {:send_after, {:script_ref, ref}, {:clear_script_ref, ref}, 15_000}
       ]}
    else
      send(pid, {:error, :incompatible_version})
      {session, []}
    end
  end

  # The script never answered. Drop the reference, and the timeout's own
  # bookkeeping with it -- a one-shot timer that has fired leaves an entry
  # behind otherwise, and on a connection held for weeks those accumulate.
  defp do_device_notify(session, {:clear_script_ref, ref}) do
    {release_script_ref(session, ref), [cancel_script_timeout(ref)]}
  end

  defp do_device_notify(session, message) do
    :telemetry.execute([:nerves_hub, :devices, :unhandled_info], %{count: 1}, %{
      identifier: session.device_info.device_identifier,
      msg: message
    })

    {session, []}
  end

  @doc """
  An intercepted broadcast, handled before the device sees anything.
  """
  @spec device_broadcast(Session.t(), event :: String.t(), payload :: map()) :: {Session.t(), [Effect.t()]}
  def device_broadcast(session, event, payload) do
    session
    |> do_device_broadcast(event, payload)
    |> record_effect_pushes(:device)
  end

  defp do_device_broadcast(session, "updated", _payload) do
    previous = session.device_info
    device_info = refresh_device_info(previous)
    :ok = maybe_send_archive(device_info, session.device_api_version, audit_log: true)

    {session, effects} = follow_deployment_group(%{session | device_info: device_info})

    # An operator can change the mode or the grant at any time, and a device that
    # only learned either at join would show a stale switch until it reconnected.
    mode_effects =
      if update_mode_changed?(previous, device_info) do
        current_update_mode_effects(session)
      else
        []
      end

    {session, effects ++ mode_effects}
  end

  defp do_device_broadcast(session, "deployment_updated", payload) do
    device_info = %{session.device_info | deployment_id: payload.deployment_id}
    :ok = maybe_send_archive(device_info, session.device_api_version, audit_log: true)

    follow_deployment_group(%{session | device_info: device_info})
  end

  defp release_script_ref(session, ref) do
    %{session | script_refs: Map.delete(session.script_refs, ref)}
  end

  defp cancel_script_timeout(ref), do: {:cancel_timer, {:script_ref, ref}}

  # A device only follows its own deployment group's topic, and that can change
  # underneath it, so every path that touches deployment_id comes back here.
  defp follow_deployment_group(session) do
    topic = deployment_topic(session.device_info)

    if topic == session.deployment_topic do
      {session, []}
    else
      leave = if session.deployment_topic, do: [{:unsubscribe, session.deployment_topic}], else: []
      join = if topic, do: [{:subscribe, topic}], else: []

      {%{session | deployment_topic: topic}, leave ++ join}
    end
  end

  defp deployment_topic(%{deployment_id: nil}), do: nil
  defp deployment_topic(%{deployment_id: id}), do: "deployment:#{id}"

  # The connecting code as one script, the way the device is sent it.
  defp connecting_code_text(device_info) do
    case fetch_connecting_code(device_info) do
      nil -> nil
      connecting_code -> Enum.join(connecting_code, "\n")
    end
  end

  defp connecting_code_effects(nil, _session), do: []

  defp connecting_code_effects(connecting_code, session) do
    if safe_to_run_scripts?(session) do
      # connecting code first in the case it attempts to change things before the other messages
      [{:push, "scripts/run", %{"text" => connecting_code, "ref" => "connecting_code"}}]
    else
      text = ~s/#{connecting_code}\n\r/

      :ok = Consoles.PubSub.broadcast_to_console(session.device_info.device_id, "dn", %{"data" => text})

      []
    end
  end

  # Clients report a failure in different ways. nerves_hub_link answers a
  # timeout or a crashed task with `"result" => "error"`, and so does the Linux
  # agent for a non-zero exit. But nerves_hub_link runs the code with
  # `Code.eval_string/1` and catches whatever it raises, throws or exits with,
  # answering with a `nil` return and the exception's banner appended to the
  # output. A `nil` return on its own is fine (code that ends in an `if` with no
  # `else` returns one), so the banner is what tells the two apart.
  #
  # nerves_hub_link releases from before `"result"` existed answer code that
  # raised the same way, without the key, so the banner catches it for them too.
  # They had no timeout, though: code that hangs on one is never answered, so it
  # is never reported.
  defp connecting_code_outcome(%{"result" => "error"} = payload) do
    {:error, connecting_code_failure_reason(payload)}
  end

  defp connecting_code_outcome(%{"return" => "nil", "output" => output}) when is_binary(output) do
    # Exits from a `GenServer.call` carry a nested `** (EXIT)`, but indented, so
    # splitting on an unindented one finds only the banner.
    case String.split(output, "\n** (") do
      [_no_exception] -> :ok
      parts -> {:error, "** (" <> List.last(parts)}
    end
  end

  defp connecting_code_outcome(_payload), do: :ok

  # What the device printed, after the return value when there is one worth
  # reading, such as the Linux agent's "exited with status 1".
  defp connecting_code_failure_reason(payload) do
    [payload["return"], payload["output"]]
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 in ["", "nil"]))
    |> case do
      [] -> nil
      parts -> Enum.join(parts, ": ")
    end
  end

  # The device answers with how its code went, not with the code, so the code
  # is read again to key the notification on. That is what it was sent, unless
  # someone edited it in the seconds since; code that has been removed in that
  # time leaves nothing to fix, and nothing to notify about.
  #
  # A notification that cannot be written is logged and dropped. Raising would
  # take the device's connection down with it, and the device would reconnect,
  # be sent the same code, and fail the same way.
  defp notify_connecting_code_failure(device_info, reason) do
    case connecting_code_text(device_info) do
      nil ->
        :ok

      connecting_code ->
        _ = ProductNotifications.create_connecting_code_failure_notification!(device_info, connecting_code, reason)
        :ok
    end
  rescue
    error ->
      Logger.warning(
        "Could not record the connecting code failure of #{device_info.device_identifier} - #{inspect(error)}"
      )

      Logging.log_to_sentry(device_info, error)
  end

  defp safe_to_run_scripts?(session), do: Version.match?(session.device_api_version, ">= 2.1.0")

  # Unsolicited: on join, and whenever the mode or grant changes underneath the
  # device. Skipped for a device that would not understand it.
  defp update_mode_effects(session, mode, allowed) do
    if Version.match?(session.device_api_version, @update_mode_api_version) do
      [{:push, "update_mode", update_mode_payload(mode, allowed, nil)}]
    else
      []
    end
  end

  # The answer to `set_update_mode`, and never gated. A device that sent the
  # message understands the reply whatever version it declared, and acting on a
  # request without answering it is how the two end up disagreeing about whether
  # the device is being pushed to.
  defp update_mode_reply(%Device{} = device, error \\ nil) do
    [{:push, "update_mode", update_mode_payload(device.update_mode, device.managed_updates_allowed, error)}]
  end

  defp update_mode_payload(mode, allowed, error) do
    payload = %{"mode" => to_string(mode), "managed_updates_allowed" => allowed == true}

    if error, do: Map.put(payload, "error", error), else: payload
  end

  defp update_mode_changed?(previous, current) do
    previous.device_update_mode != current.device_update_mode or
      previous.managed_updates_allowed != current.managed_updates_allowed
  end

  defp current_update_mode_effects(session) do
    update_mode_effects(
      session,
      session.device_info.device_update_mode,
      session.device_info.managed_updates_allowed
    )
  end

  defp parse_update_mode("automatic"), do: {:ok, :automatic}
  defp parse_update_mode("device_managed"), do: {:ok, :device_managed}
  defp parse_update_mode("off"), do: {:ok, :off}
  defp parse_update_mode(_), do: :error

  defp sanitize_device_api_version(%{"device_api_version" => version} = params) do
    case Version.parse(version) do
      {:ok, _} ->
        params

      :error ->
        Logger.warning("[DeviceChannel] invalid device_api_version value - #{inspect(version)}")

        Map.put(params, "device_api_version", "1.0.0")
    end
  end

  defp sanitize_device_api_version(params) do
    Logger.warning("[DeviceChannel] device_api_version is missing from the connection params")
    Map.put(params, "device_api_version", "1.0.0")
  end

  @doc """
  Identify the device behind a set of credentials.

  See `NervesHub.DeviceLink.Authentication`. Failures are flattened to
  `:invalid_auth`; the detail is recorded as telemetry where it is known.
  """
  @spec authenticate(Authentication.credentials(), server_name :: String.t() | nil) ::
          {:ok, DeviceInfo.t()} | {:error, :invalid_auth}
  defdelegate authenticate(credentials, server_name \\ nil), to: Authentication

  @doc "Whether devices may authenticate with an HMAC shared secret."
  @spec shared_secrets_enabled?() :: boolean()
  defdelegate shared_secrets_enabled?(), to: Authentication

  @doc """
  Whether to accept a certificate at this point in path validation.

  See `NervesHub.SSL.decide/2`. Reached from inside a TLS handshake, possibly on
  a node with no database, so it takes DER rather than a decoded certificate.
  """
  @spec verify_peer(der :: binary(), event :: NervesHub.SSL.event()) ::
          :valid | {:fail, NervesHub.SSL.reason()}
  def verify_peer(der, event), do: NervesHub.SSL.decide(der, event)

  @doc """
  Record that an authenticated device has connected.

  Returns the device info stamped with the connection reference that the rest of
  the connection's lifecycle is keyed by.

  `ip_address` is where the device reached us from, as far as the socket could
  tell; `nil` when that couldn't be established.

  `user_agent` is the `User-Agent` header the device sent with its websocket
  upgrade, as it arrived. It is read here, by
  `NervesHub.Devices.ClientLibrary`, rather than where the socket is held, so a
  node holding sockets elsewhere only has to forward the header. Such a node
  calls this through `NervesHub.DeviceLink.Dispatcher.Remote`; one still on a
  release without the header calls `connect/2`, which records the library as
  unknown.
  """
  @spec connect(DeviceInfo.t(), ip_address :: String.t() | nil, user_agent :: String.t() | nil) ::
          {:ok, DeviceInfo.t()} | {:error, Ecto.Changeset.t()}
  def connect(device_info, ip_address \\ nil, user_agent \\ nil) do
    case Connections.device_connecting(
           device_info.org_id,
           device_info.product_id,
           device_info.device_id,
           ip_address,
           ClientLibrary.from_user_agent(user_agent)
         ) do
      {:ok, %DeviceConnection{id: connection_id}} ->
        # This device now holds the identifier, so a notification that another
        # device held it is out of date.
        {:ok, _} =
          ProductNotifications.resolve_duplicate_device_identifier_notification!(
            device_info.product_id,
            device_info.device_identifier
          )

        # And whatever it was refused for before has been put right.
        :ok = ConnectionRefusals.clear(device_info.product_id, device_info.device_identifier)

        {:ok, %{device_info | connection_ref: connection_id}}

      {:error, _changeset} = error ->
        error
    end
  end

  @doc """
  The device is still there.
  """
  @spec heartbeat(connection_ref :: String.t()) :: :ok | :error
  def heartbeat(connection_ref) do
    Connections.device_heartbeat(connection_ref)
  end

  @doc """
  The device has gone.

  Returns an error when the reference is stale — the device may already have
  reconnected elsewhere, replacing the connection row — which callers can ignore.
  """
  @spec disconnect(connection_ref :: String.t(), reason :: Devices.DisconnectReason.t() | String.t() | nil) ::
          :ok | {:error, any()}
  def disconnect(connection_ref, reason \\ nil) do
    Connections.device_disconnected(connection_ref, disconnect_reason(reason))
  end

  # `NervesHub.DeviceLink.Client.disconnect/2` sends the reason as a string.
  # One this release doesn't know, from a newer node, is recorded as no reason.
  defp disconnect_reason(reason) when is_binary(reason) do
    case Devices.DisconnectReason.cast(reason) do
      {:ok, reason} -> reason
      :error -> nil
    end
  end

  defp disconnect_reason(reason), do: reason

  # Anything but light sleep is taken as deep: it is what a device that sleeps
  # between reports almost always does, and a device that leaves `mode` out is
  # still better recorded as asleep than as gone.
  defp sleep_reason("light"), do: :light_sleep
  defp sleep_reason(_mode), do: :deep_sleep

  # The longest sleep taken at its word. A duration beyond it is more likely a
  # mistake in units than a device meaning to be gone for over a year, and is
  # recorded as a sleep with no time given rather than a date nobody will see.
  @max_sleep_ms to_timeout(day: 366)

  defp expected_wake_at(duration_ms)
       when is_integer(duration_ms) and duration_ms > 0 and duration_ms <= @max_sleep_ms do
    DateTime.add(DateTime.utc_now(), duration_ms, :millisecond)
  end

  defp expected_wake_at(_duration_ms), do: nil

  @spec join(DeviceInfo.t(), params :: map()) :: {:ok, DeviceInfo.t()} | {:error, any()}
  def join(device_info, params) do
    updated_metadata = %{
      "device_api_version" => params["device_api_version"]
    }

    device = Devices.get_device(device_info.device_id)

    with {:ok, device} <- update_firmware_metadata(device, params),
         :ok <- update_connection_metadata(device_info.connection_ref, updated_metadata),
         :ok <- maybe_clear_inflight_update(device, params) do
      device = refresh_deployment_group(device)

      {:ok, %{device_info | deployment_id: device.deployment_id, firmware_metadata: device.firmware_metadata}}
    else
      err -> {:error, err}
    end
  end

  @spec after_join(DeviceInfo.t(), params :: map()) :: :ok | {:error, any()}
  def after_join(device_info, params) do
    with :ok <- maybe_send_public_keys(device_info, params),
         :ok <- maybe_send_archive(device_info, params["device_api_version"]),
         :ok <- maybe_request_extensions(device_info, params["device_api_version"]) do
      announce_online(device_info)
    end
  rescue
    err -> {:error, err}
  end

  @spec refresh_device_info(DeviceInfo.t()) :: DeviceInfo.t()
  def refresh_device_info(device_info) do
    device = Devices.get_device(device_info.device_id)
    device_connection = Devices.Connections.get_latest_for_device(device_info.device_id)

    %{
      device_info
      | org_id: device.org_id,
        product_id: device.product_id,
        device_id: device.id,
        device_identifier: device.identifier,
        deployment_id: device.deployment_id,
        firmware_metadata: device.firmware_metadata,
        device_update_mode: device.update_mode,
        managed_updates_allowed: device.managed_updates_allowed,
        device_updates_enabled: Device.updates_enabled?(device),
        device_updates_blocked_until: device.updates_blocked_until,
        device_network_interface: device_connection.network_interface
    }
  end

  @doc """
  The code a device runs when it connects, in the order it runs.

  The deployment group's code comes first and the device's own code last. The
  release the device is running can add code before the group's, after it, or in
  its place.
  """
  @spec fetch_connecting_code(DeviceInfo.t()) :: list(binary()) | nil
  def fetch_connecting_code(device_info) do
    connecting_code = Devices.fetch_connecting_code(device_info.device_id)

    connecting_code.release
    |> blank_to_nil()
    |> order_release_connecting_code(connecting_code.release_mode, blank_to_nil(connecting_code.deployment_group))
    |> Enum.concat([blank_to_nil(connecting_code.device)])
    |> Enum.reject(&is_nil/1)
    |> case do
      list when list == [] -> nil
      list -> list
    end
  end

  # Casting stores blank code as nil, but a row written any other way can still
  # hold whitespace, and code that is only whitespace is code a device shouldn't
  # be sent -- nor should it count as a release having code of its own, which
  # would drop the deployment group's code in `:override` mode.
  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(code) do
    case String.trim(code) do
      "" -> nil
      _ -> code
    end
  end

  # A release without code of its own leaves the deployment group's code alone,
  # whatever its mode says.
  defp order_release_connecting_code(release_code, _mode, group_code) when is_nil(release_code), do: [group_code]
  defp order_release_connecting_code(release_code, :override, _group_code), do: [release_code]
  defp order_release_connecting_code(release_code, :first, group_code), do: [release_code, group_code]
  defp order_release_connecting_code(release_code, :last, group_code), do: [group_code, release_code]

  @max_connection_types 8
  @max_connection_type_bytes 32

  @doc """
  The connection types worth keeping from a device's `connection_types`
  message, and how many were dropped.

  `values` must be a list. Each entry kept is a non-empty string of at most
  #{@max_connection_type_bytes} bytes that `jsonb` can store
  (`NervesHub.Helpers.JSONB.storable?/1`); anything else in the list is
  dropped. A type sent twice is kept once, and at most
  #{@max_connection_types} are kept, in the order sent. `:error` if `values`
  isn't a list.

      iex> NervesHub.DeviceLink.connection_types(["ethernet", "wifi"])
      {:ok, ["ethernet", "wifi"], 0}

      iex> NervesHub.DeviceLink.connection_types(["wifi", "wifi", 4, "bad\\0"])
      {:ok, ["wifi"], 3}

      iex> NervesHub.DeviceLink.connection_types("wifi")
      :error
  """
  @spec connection_types(term()) :: {:ok, [String.t()], dropped :: non_neg_integer()} | :error
  def connection_types(values) when is_list(values) do
    types =
      values
      |> Enum.filter(&connection_type?/1)
      |> Enum.uniq()
      |> Enum.take(@max_connection_types)

    {:ok, types, length(values) - length(types)}
  end

  def connection_types(_values), do: :error

  defp connection_type?(value) do
    is_binary(value) and value != "" and byte_size(value) <= @max_connection_type_bytes and JSONB.storable?(value)
  end

  @spec update_connection_metadata(reference_id :: String.t(), metadata :: map()) ::
          :ok | {:error, :not_storable | :too_large | :not_found}
  def update_connection_metadata(reference_id, metadata) do
    Connections.merge_update_metadata(reference_id, metadata)
  end

  @typedoc """
  An effect for the caller to carry out on the device connection.

  See `NervesHub.Extensions.Dispatch` — routing is already resolved, so the
  caller sends opaque terms and keys timers by opaque handles.
  """
  @type extension_effect() :: ExtensionDispatch.effect()

  @doc """
  Work out which extensions a device may use, given the versions it reports.

  Returns the keys the device should attach, plus bookkeeping to pass back to
  `extension_message/3` and `extension_info/3`.
  """
  @spec extensions_join(DeviceInfo.t(), extension_versions :: map()) ::
          {[String.t()], ExtensionDispatch.extensions()}
  defdelegate extensions_join(device_info, extension_versions), to: ExtensionDispatch, as: :join

  @doc """
  Handle a `"<key>:<event>"` extension message from the device.

  `:unknown` means the device is talking about an extension it may not use, and
  should be told to detach.
  """
  @spec extension_message(ExtensionDispatch.extensions(), scoped_event :: String.t(), payload :: term()) ::
          {:ok, ExtensionDispatch.extensions(), [extension_effect()]} | :unknown
  def extension_message(extensions, scoped_event, payload) do
    device_info = ExtensionDispatch.device_info(extensions)
    :ok = record(device_info, :received, :extensions, scoped_event, payload)

    case ExtensionDispatch.message(extensions, scoped_event, payload) do
      {:ok, extensions, effects} ->
        :ok = record_pushes(device_info, :extensions, effects)
        {:ok, extensions, effects}

      :unknown ->
        :unknown
    end
  end

  @doc """
  Deliver a message addressed to an extension module.

  Covers timers set on an extension's behalf as well as messages from elsewhere
  in the system. Messages for extensions that are not attached are dropped.
  """
  @spec extension_info(ExtensionDispatch.extensions(), module(), msg :: term()) ::
          {:ok, ExtensionDispatch.extensions(), [extension_effect()]}
  def extension_info(extensions, module, msg) do
    device_info = ExtensionDispatch.device_info(extensions)
    {:ok, extensions, effects} = ExtensionDispatch.info(extensions, module, msg)
    :ok = record_pushes(device_info, :extensions, effects)

    {:ok, extensions, effects}
  end

  @doc """
  The device has confirmed the firmware it is running is good.
  """
  @spec firmware_validated(DeviceInfo.t()) :: :ok
  def firmware_validated(device_info) do
    _ = Updates.firmware_validated(device_info)
    :ok
  end

  @doc """
  The device has told us which network interface it is connected over.

  The comparison against what we already know lives here rather than in the
  caller so that holding a device connection does not require knowing how an
  interface name maps onto a humanised one.

  Returns `:unchanged` when the report matches what we already recorded.
  """
  @spec report_network_interface(DeviceInfo.t(), interface :: String.t()) ::
          {:ok, DeviceInfo.t()} | :unchanged | :error
  def report_network_interface(device_info, interface) do
    if DeviceConnection.humanized_network_interface_name(interface) == device_info.device_network_interface do
      :unchanged
    else
      case Connections.update_network_interface(device_info.connection_ref, interface) do
        {:ok, device_connection} ->
          {:ok, %{device_info | device_network_interface: device_connection.network_interface}}

        :error ->
          :error
      end
    end
  end

  # `update_id`, when the device sends one, names the attempt the report is
  # about (`FirmwareUpdates.status_update/4`).
  @spec status_update(device_info :: DeviceInfo.t(), status :: map()) :: :ok
  def status_update(device_info, %{"status" => "started"} = status_info) do
    firmware_update_start_telemetry(device_info, status_info)

    :ok = FirmwareUpdates.status_update("started", device_info.device_id, %{}, update_id: status_info["update_id"])

    :ok
  end

  def status_update(device_info, %{"status" => status} = status_info) do
    opts = [update_id: status_info["update_id"]]

    if String.contains?(String.downcase(status), "fwup error") do
      # a temporary hook into failed updates
      :ok = FirmwareUpdates.status_update("failed", device_info.device_id, %{"reason" => "fwup error"}, opts)
    else
      :ok = FirmwareUpdates.status_update(status, device_info.device_id, status_info, opts)
    end

    :ok
  end

  @spec firmware_update_progress(
          device_info :: DeviceInfo.t(),
          stage :: String.t(),
          percent :: integer(),
          persist_progress :: boolean()
        ) :: :ok
  def firmware_update_progress(device_info, stage, percent, persist_progress? \\ true) do
    FirmwareUpdates.update_inflight_update(device_info.device_id, stage, percent, persist_progress?)
  end

  defp firmware_uuid(%{firmware_metadata: %{uuid: uuid}}), do: uuid
  defp firmware_uuid(_device_info), do: nil

  @spec maybe_send_archive(
          device_info :: DeviceInfo.t(),
          device_api_version :: String.t(),
          opts :: Keyword.t()
        ) :: :ok
  def maybe_send_archive(device_info, device_api_version, opts \\ [])

  def maybe_send_archive(%{deployment_id: nil}, _device_api_version, _opts), do: :ok

  def maybe_send_archive(device_info, device_api_version, opts) do
    opts = Keyword.validate!(opts, audit_log: false)
    # Archives are not firmware, so a :device_managed device still receives them —
    # only a frozen device does not.
    updates_enabled =
      device_info.device_update_mode != :off && !Updates.device_in_penalty_box?(device_info)

    version_match = Version.match?(device_api_version, ">= 2.0.0")

    if updates_enabled && version_match do
      if archive = Archives.archive_for_deployment_group(device_info.deployment_id, firmware_uuid(device_info)) do
        if opts[:audit_log],
          do:
            DeviceTemplates.audit_device_archive_update_triggered(
              %Device{id: device_info.device_id, identifier: device_info.device_identifier, org_id: device_info.org_id},
              archive,
              device_info.connection_ref
            )

        broadcast(device_info, "archive", %{
          size: archive.size,
          uuid: archive.uuid,
          version: archive.version,
          description: archive.description,
          platform: archive.platform,
          architecture: archive.architecture,
          # send as an ISO8601 string so both the JSON and MessagePack serializers
          # can encode it (Msgpax has no packer for NaiveDateTime); this matches the
          # value Jason already produced for the JSON serializer.
          uploaded_at: NaiveDateTime.to_iso8601(archive.inserted_at),
          url: Archives.url(archive)
        })
      end
    end

    :ok
  end

  defp announce_online(device_info) do
    # Update the connection to say that we are fully up and running
    Connections.device_connected(device_info.connection_ref)
    # tell the orchestrator that we are online
    Deployments.deployment_device_online(device_info)
  end

  defp refresh_deployment_group(device) do
    device
    |> ManagedDeployments.verify_deployment_group_membership()
    |> ManagedDeployments.set_deployment_group()
    |> Map.put(:deployment_group, nil)
  end

  # A device may ask for its signing keys on join. Which keys those are follows
  # its update tool: an fwup device wants Ed25519 keys, an ESP-IDF device Secure
  # Boot RSA keys, a RAUC device certificates. The org's keys of the other
  # schemes are a different format entirely — a PEM handed to `fwup
  # --public-key` can never match — so they are never sent. Archives are always
  # fwup-signed, whatever tool the firmware uses.
  defp maybe_send_public_keys(device_info, params) do
    tool = UpdateTool.for_device_metadata(params)

    Enum.each(
      [{"fwup_public_keys", tool.key_scheme()}, {"archive_public_keys", Fwup.key_scheme()}],
      fn {topic, scheme} ->
        with "on_connect" <- params[topic],
             [_ | _] = org_keys <- Accounts.fetch_firmware_signing_keys(device_info.device_id, scheme) do
          broadcast(device_info, topic, %{keys: Enum.map(org_keys, & &1.key)})
        else
          _ -> :ok
        end
      end
    )

    :ok
  end

  # A client that knows the ID of the update it's working on says so. Its
  # attempt is kept, or reopened if it went unanswered, and any other in
  # progress is abandoned.
  defp maybe_clear_inflight_update(device, %{"current_update_id" => update_id})
       when is_binary(update_id) and byte_size(update_id) > 0, do: FirmwareUpdates.resume_update(device, update_id)

  # Older clients say only that they're downloading, which keeps whatever is in
  # progress.
  defp maybe_clear_inflight_update(_device, %{"currently_downloading_uuid" => uuid})
       when is_binary(uuid) and byte_size(uuid) > 0, do: :ok

  # Anything left inflight when the device joins without downloading is an
  # update it did not take: a success has already ended its own attempt by this
  # point, in `firmware_update_successful/2` above.
  defp maybe_clear_inflight_update(device, _) do
    FirmwareUpdates.abandon_inflight_update(device)
  end

  # The device answers by joining the `extensions` topic, declaring one version
  # per extension it wants. It picks those versions out of what this says the
  # platform has, so a device implementing two versions of an extension does not
  # have to guess which one it is talking to.
  defp maybe_request_extensions(device_info, device_api_version) do
    if Version.match?(device_api_version, ">= 2.2.0"),
      do: broadcast(device_info, "extensions:get", %{"extensions" => Extensions.advertisement()})

    :ok
  end

  # Whether the device is reporting the firmware we already have on record has
  # to be decided *after* its metadata is resolved, not from a raw parameter.
  # This used to match on `nerves_fw_uuid`, which only a Nerves device sends —
  # so any other device took the "this is a new firmware" path on every single
  # join, and `firmware_update_successful/2` recorded an audit entry, telemetry
  # and an update stat each time it merely reconnected.
  defp update_firmware_metadata(%{firmware_metadata: previous_metadata} = device, params) do
    with {:ok, metadata} <- Firmwares.metadata_from_device(params, device.product_id) do
      validation_status = fetch_validation_status(params)
      auto_revert_detected? = firmware_auto_revert_detected?(params)

      if same_firmware?(previous_metadata, metadata) do
        Devices.update_firmware_metadata(device, nil, validation_status, auto_revert_detected?)
      else
        record_new_firmware(device, metadata, previous_metadata, validation_status, auto_revert_detected?)
      end
    end
  end

  # The new firmware and the update that installed it are recorded together or
  # not at all. Recorded apart, a failure between the two left the new firmware
  # on record with its update still inflight, and the next join, seeing nothing
  # new, ended that update as abandoned.
  defp record_new_firmware(device, metadata, previous_metadata, validation_status, auto_revert_detected?) do
    Repo.transact(fn ->
      # Recording the success locks the device's unanswered attempts, then its
      # health row, which all have to come before the metadata update locks
      # its device row.
      :ok = FirmwareUpdates.lock_for_outcome(device)

      with {:ok, device} <-
             Devices.update_firmware_metadata(device, metadata, validation_status, auto_revert_detected?) do
        FirmwareUpdates.firmware_update_successful(device, previous_metadata)
      end
    end)
  end

  # A device with no resolvable firmware, or one we have nothing on record for,
  # is never "the same" — the first report has to be written.
  defp same_firmware?(%{uuid: uuid}, %{uuid: uuid}) when not is_nil(uuid), do: true
  defp same_firmware?(_previous, _reported), do: false

  defp fetch_validation_status(params) do
    params
    |> Map.get("meta", %{})
    |> Map.get("firmware_validated")
    |> case do
      true -> :validated
      false -> :not_validated
      nil -> :unknown
    end
  end

  defp firmware_auto_revert_detected?(params) do
    params
    |> Map.get("meta", %{})
    |> Map.get("firmware_auto_revert_detected", false)
  end

  defp firmware_update_start_telemetry(%{device_identifier: identifier}, interface_info)
       when not is_map_key(interface_info, "downloader_network_interface") do
    :telemetry.execute([:nerves_hub, :devices, :downloader_network_interface_nil], %{count: 1}, %{
      identifier: identifier
    })
  end

  defp firmware_update_start_telemetry(%{device_identifier: identifier}, %{"downloader_network_interface" => nil}) do
    :telemetry.execute([:nerves_hub, :devices, :downloader_network_interface_nil], %{count: 1}, %{
      identifier: identifier
    })
  end

  defp firmware_update_start_telemetry(%{device_identifier: identifier, device_network_interface: device_interface}, %{
         "downloader_network_interface" => downloader_interface
       }) do
    if is_nil(device_interface) or
         device_interface == DeviceConnection.humanized_network_interface_name(downloader_interface) do
      :ok
    else
      :telemetry.execute([:nerves_hub, :devices, :network_interface_mismatch], %{count: 1}, %{
        downloader_network_interface: downloader_interface,
        device_network_interface: device_interface,
        identifier: identifier
      })
    end
  end

  defp topic(%DeviceInfo{device_id: id}) do
    "device:#{id}"
  end

  # A push is the only effect that reaches the device; subscribing, timers and
  # scrollback stay on the connection and have nothing to record.
  #
  # Recorded here, where the effect is produced, rather than where it is carried
  # out. The connection holding the device is not always this node — it may be
  # reached over `:erpc`, with no database of its own to write to — so the point
  # of production is the last place every deployment has in common. That makes
  # this a record of what the platform sent, in the same sense as the fastlaned
  # sends below: `record_pushes/3` cannot know the device received it, only that
  # it was put on its way.
  defp record_pushes(device_info, topic, effects) do
    Enum.each(effects, fn
      {:push, event, payload} -> record(device_info, :sent, topic, event, payload)
      _effect -> :ok
    end)
  end

  # A device whose declared extensions are all unknown to this deployment has no
  # `DeviceInfo` to attribute traffic to. Nothing is dispatched for it either, so
  # there is nothing the record would be missing.
  defp record(nil, _direction, _topic, _event, _payload), do: :ok

  # The local shell is a terminal, like the console: its output echoes what a
  # person typed, secrets included, and anyone who can see the device can read
  # its message history. So only the size is kept.
  defp record(device_info, direction, :extensions, "local_shell:" <> _ = event, payload) do
    DeviceMessages.record_size_only(device_info, direction, :extensions, event, payload)
  end

  defp record(device_info, direction, topic, event, payload) do
    DeviceMessages.record(device_info, direction, topic, event, payload)
  end

  defp record_effect_pushes({session, effects}, topic) do
    :ok = record_pushes(session.device_info, topic, effects)
    {session, effects}
  end

  # Everything broadcast on a device's own topic from here — the archive and the
  # public key messages — is fastlaned by Phoenix straight to the device's
  # transport, so the channel process never sees it and cannot record it. This
  # is the last point at which it is visible. See `NervesHub.Devices.DeviceMessages`.
  defp broadcast(device_info, event, payload) do
    :ok = DeviceMessages.record(device_info, :sent, :device, event, payload)
    :ok = ChannelServer.broadcast(NervesHub.PubSub, topic(device_info), event, payload)
  end
end
