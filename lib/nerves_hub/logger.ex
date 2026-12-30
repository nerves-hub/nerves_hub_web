defmodule NervesHub.Logger do
  alias NervesHub.Telemetry.RequestPath

  require Logger

  @metadata_ignore_list [
    :line,
    :file,
    :domain,
    :application,
    :pid,
    :mfa,
    :time,
    :gl,
    :ansi_color,
    :__sentry__,
    :otel_trace_id,
    :otel_span_id,
    :otel_trace_flags
  ]

  def format(level, message, timestamp, metadata) do
    metadata = Keyword.drop(metadata, ignore_list())

    LogfmtEx.format(level, message, timestamp, metadata)
  end

  @doc false
  def attach() do
    events =
      [
        [:phoenix, :endpoint, :stop],
        [:nerves_hub, :devices, :invalid_auth],
        [:nerves_hub, :devices, :connect],
        [:nerves_hub, :devices, :connecting_code_failure],
        [:nerves_hub, :devices, :disconnect],
        [:nerves_hub, :devices, :duplicate_connection],
        [:nerves_hub, :devices, :handshake_failed],
        [:nerves_hub, :devices, :network_interface_mismatch],
        [:nerves_hub, :devices, :wrong_websocket_host],
        [:nerves_hub, :devices, :update_mode_revert_failed],
        [:nerves_hub, :devices, :downloader_network_interface_nil],
        [:nerves_hub, :devices, :update, :automatic],
        [:nerves_hub, :devices, :update, :successful],
        [:nerves_hub, :devices, :update, :reopened],
        [:nerves_hub, :devices, :update, :report_ignored],
        [:nerves_hub, :device_link, :dispatch_timeout],
        [:nerves_hub, :device_link, :unanswered],
        [:nerves_hub, :managed_deployments, :set_deployment_group, :none_found],
        [:nerves_hub, :managed_deployments, :set_deployment_group, :one_found],
        [:nerves_hub, :managed_deployments, :set_deployment_group, :multiple_found],
        [:nerves_hub, :ssl, :fail]
      ]

    exclusions = Application.get_env(:nerves_hub, :logger_exclusions)

    for event <- events, Enum.join(event, ".") not in exclusions do
      :ok = :telemetry.attach({__MODULE__, event}, event, &__MODULE__.log_event/4, :ok)
    end
  end

  # Phoenix request logging

  @doc false
  def log_event([:phoenix, :endpoint, :stop], %{duration: duration}, %{conn: conn}, _) do
    conn.req_headers
    |> List.keyfind("user-agent", 0)
    |> case do
      {"user-agent", "SentryUptimeBot"} ->
        # ignore User-Agent: SentryUptimeBot, its just noise
        :ok

      _ ->
        Logger.info("Request completed", %{
          duration: duration(duration),
          method: conn.method,
          path: request_path(conn),
          status: conn.status,
          remote_ip: formatted_ip(conn)
        })
    end
  end

  def log_event([:nerves_hub, :devices, :invalid_auth], _, metadata, _) do
    extra =
      %{
        event: "nerves_hub.devices.invalid_auth",
        auth: to_string(metadata[:auth]),
        reason: inspect(metadata[:reason]),
        org_id: metadata[:org_id],
        product_id: metadata[:product_id],
        shared_key: metadata[:shared_key],
        identifier: metadata[:identifier],
        clock_offset_seconds: metadata[:clock_offset_seconds],
        server_name: metadata[:server_name]
      }
      |> Map.reject(fn {_key, val} -> is_nil(val) end)

    Logger.info("Device auth failed", extra)
  end

  def log_event([:nerves_hub, :devices, :connect], _, metadata, _) do
    Logger.info("Device connected",
      event: "nerves_hub.devices.connect",
      ref_id: metadata[:ref_id],
      identifier: metadata[:identifier],
      firmware_uuid: metadata[:firmware_uuid]
    )
  end

  def log_event([:nerves_hub, :devices, :update_mode_revert_failed], _, metadata, _) do
    Logger.error("Could not return a device to automatic updates, it will receive no firmware",
      event: "nerves_hub.devices.update_mode_revert_failed",
      device_id: metadata[:device_id],
      identifier: metadata[:identifier],
      reason: metadata[:reason]
    )

    :ok
  end

  def log_event([:nerves_hub, :devices, :wrong_websocket_host], _, metadata, _) do
    Logger.info("Device connected to the wrong host, redirecting",
      event: "nerves_hub.devices.wrong_websocket_host",
      device_id: metadata[:device_id],
      device_identifier: metadata[:device_identifier],
      product_id: metadata[:product_id],
      host: metadata[:host]
    )
  end

  def log_event([:nerves_hub, :devices, :connecting_code_failure], _, metadata, _) do
    Logger.info("Connecting code failure",
      event: "nerves_hub.devices.connecting_code_failure",
      output: metadata[:output],
      identifier: metadata[:identifier]
    )
  end

  def log_event([:nerves_hub, :devices, :duplicate_connection], _, metadata, _) do
    Logger.info("Device duplicate connection detected",
      event: "nerves_hub.devices.duplicate_connection",
      ref_id: metadata[:ref_id],
      device_id: metadata[:device_id],
      device_identifier: metadata[:device_identifier]
    )
  end

  def log_event([:nerves_hub, :devices, :stale_connections], %{count: count}, _metadata, _) do
    Logger.info("Device stale connection cleaned up",
      event: "nerves_hub.devices.stale_connections",
      count: count
    )
  end

  def log_event([:nerves_hub, :devices, :disconnect], _, metadata, _) do
    Logger.info("Device disconnected",
      event: "nerves_hub.devices.disconnect",
      ref_id: metadata[:ref_id],
      device_id: metadata[:device_id],
      device_identifier: metadata[:device_identifier]
    )
  end

  def log_event([:nerves_hub, :devices, :join_failure], _, metadata, _) do
    extra =
      %{
        event: "nerves_hub.devices.join_failure",
        error: inspect(metadata[:error]),
        channel: metadata[:channel],
        identifier: metadata[:device_identifier]
      }
      |> Map.reject(fn {_key, val} -> is_nil(val) end)

    Logger.warning("Join failure", extra)
  end

  def log_event([:nerves_hub, :devices, :network_interface_mismatch], _, metadata, _) do
    Logger.warning("Network interface mismatch between device socket and device downloader detected",
      event: "nerves_hub.devices.network_interface_mismatch",
      params: inspect(metadata[:params])
    )
  end

  def log_event([:nerves_hub, :devices, :downloader_network_interface_nil], _, metadata, _) do
    Logger.warning("Device reported nil downloader network interface",
      event: "nerves_hub.devices.downloader_network_interface_nil",
      params: inspect(metadata[:params])
    )
  end

  def log_event([:nerves_hub, :devices, :update, :automatic], _, metadata, _) do
    Logger.info("Device received update",
      event: "nerves_hub.devices.update.automatic",
      ref_id: metadata[:ref_id],
      identifier: metadata[:identifier],
      firmware_uuid: metadata[:firmware_uuid]
    )
  end

  def log_event([:nerves_hub, :devices, :update, :successful], _, metadata, _) do
    Logger.info("Device firmware updated successfully",
      event: "nerves_hub.devices.update.successful",
      identifier: metadata[:identifier],
      firmware_uuid: metadata[:firmware_uuid]
    )
  end

  def log_event([:nerves_hub, :devices, :update, :reopened], measurements, metadata, _) do
    Logger.info("Device reported on an update that had ended",
      event: "nerves_hub.devices.update.reopened",
      identifier: metadata[:identifier],
      outcome: metadata[:outcome],
      report: metadata[:report],
      seconds_since_ended: measurements[:seconds_since_ended],
      within_pause: metadata[:within_pause],
      with_update_id: metadata[:with_update_id],
      lib: metadata[:lib],
      lib_version: metadata[:lib_version]
    )
  end

  def log_event([:nerves_hub, :devices, :update, :report_ignored], _, metadata, _) do
    Logger.info("Ignored a device's report on an update that isn't in progress",
      event: "nerves_hub.devices.update.report_ignored",
      identifier: metadata[:identifier],
      report: metadata[:report],
      another_in_progress: metadata[:another_in_progress],
      lib: metadata[:lib],
      lib_version: metadata[:lib_version]
    )
  end

  def log_event([:nerves_hub, :devices, :unhandled_info], _, metadata, _) do
    extra =
      %{
        event: "nerves_hub.devices.unhandled_info",
        msg: inspect(metadata[:msg]),
        params: inspect(metadata[:params]),
        identifier: metadata[:device_identifier]
      }
      |> Map.reject(fn {_key, val} -> is_nil(val) end)

    Logger.warning("Unhandled handle_info message", extra)
  end

  def log_event([:nerves_hub, :devices, :unhandled_in], _, metadata, _) do
    extra =
      %{
        event: "nerves_hub.devices.unhandled_in",
        msg: inspect(metadata[:msg]),
        identifier: metadata[:device_identifier]
      }
      |> Map.reject(fn {_key, val} -> is_nil(val) end)

    Logger.warning("Unhandled handle_in message", extra)
  end

  # The node a DeviceLink call was sent to took it and did not answer in time.
  # It is most likely still working on it, so this says the platform is slow,
  # not that it is gone. `call` rather than `function`, which Logger fills with
  # the caller and would overwrite.
  def log_event([:nerves_hub, :device_link, :dispatch_timeout], _, metadata, _) do
    Logger.warning("Platform node did not answer in time",
      event: "nerves_hub.device_link.dispatch_timeout",
      node: metadata[:node],
      call: metadata[:function],
      timeout: metadata[:timeout]
    )
  end

  # A connected device asked for something, or was sent something, and the
  # platform did not answer: no node could be reached, or the one that took the
  # call was too slow. The message says what that cost the device.
  def log_event([:nerves_hub, :device_link, :unanswered], _, metadata, _) do
    Logger.warning("Platform did not answer, #{unanswered_cost(metadata[:function])}",
      event: "nerves_hub.device_link.unanswered",
      call: metadata[:function],
      reason: metadata[:reason],
      device_id: metadata[:device_id],
      detail: unanswered_detail(metadata[:error])
    )
  end

  def log_event([:nerves_hub, :managed_deployments, :set_deployment_group, :none_found], _, metadata, _) do
    Logger.info("No matching deployment groups",
      event: "nerves_hub.managed_deployments.set_deployment_group.none_found",
      identifier: metadata[:device].identifier
    )
  end

  def log_event([:nerves_hub, :managed_deployments, :set_deployment_group, :one_found], _, metadata, _) do
    Logger.info("Deployment match found",
      event: "nerves_hub.managed_deployments.set_deployment_group.one_found",
      identifier: metadata[:device].identifier,
      deployment_id: metadata[:deployment_group].id
    )
  end

  def log_event([:nerves_hub, :managed_deployments, :set_deployment_group, :multiple_found], _, metadata, _) do
    Logger.info("More than one deployment match found, setting to the first",
      event: "nerves_hub.managed_deployments.set_deployment_group.multiple_found",
      identifier: metadata[:device].identifier,
      deployment_id: metadata[:deployment_group].id
    )
  end

  # A TLS handshake on the device endpoint ended in an alert, sent by either side.
  # OTP logs the alert as well, but without the client's address or the host it
  # asked for, which are what tell a device dialling a name the certificate does
  # not cover apart from a scanner. `sni` is absent when the client sent none.
  def log_event([:nerves_hub, :devices, :handshake_failed], _, metadata, _) do
    extra =
      %{
        event: "nerves_hub.devices.handshake_failed",
        alert: metadata[:alert],
        remote_ip: peer_ip(metadata[:peer]),
        sni: metadata[:sni],
        reason: metadata[:description] |> to_string() |> String.trim()
      }
      |> Map.reject(fn {_key, val} -> is_nil(val) end)

    Logger.info("Device TLS handshake failed", extra)
  end

  def log_event([:nerves_hub, :ssl, :fail], _, metadata, _) do
    Logger.info("SSL certificate verification failed",
      event: "nerves_hub.ssl.fail",
      reason: metadata[:reason],
      cert_serial: metadata[:cert_serial],
      cert_subject: metadata[:cert_subject]
    )
  end

  @doc """
  The Erlang SSL application will log issues or failures related to verification of certificates.

  This filter is designed to ignore SSL handshake errors that occur during the `:certify` state that are not helpful or hard to understand.

  eg. TLS :server: In state :certify at ssl_handshake.erl:2201 generated SERVER ALERT: Fatal - Handshake Failure - :unknown_ca
  """
  def ssl_log_filter(log_event, _opts) do
    case log_event do
      %{
        msg:
          {:report,
           %{
             alert: {:alert, _, _, %{file: ~c"ssl_handshake.erl"}, _, _},
             role: :server,
             statename: :certify
           }}
      } ->
        :stop

      _ ->
        :ignore
    end
  end

  # Helper functions

  defp ignore_list() do
    if Application.get_env(:nerves_hub, :log_include_mfa) do
      @metadata_ignore_list -- [:mfa]
    else
      @metadata_ignore_list
    end
  end

  defp duration(duration) do
    duration = System.convert_time_unit(duration, :native, :microsecond)

    if duration > 1000 do
      [duration |> div(1000) |> Integer.to_string(), "ms"]
    else
      [Integer.to_string(duration), "µs"]
    end
    |> Enum.join()
  end

  # Without the tokens some paths carry, which work for whoever reads them.
  defp request_path(%{request_path: _, query_string: query_string} = conn) when query_string not in ["", nil],
    do: RequestPath.recordable(conn) <> "?" <> query_string

  defp request_path(%{request_path: _} = conn), do: RequestPath.recordable(conn)
  defp request_path(_), do: nil

  defp formatted_ip(conn) do
    case Plug.Conn.get_req_header(conn, "x-forwarded-for") do
      [ips] ->
        ips
        |> String.split(",")
        |> List.first()
        |> String.trim()

      _ ->
        conn.remote_ip
        |> :inet_parse.ntoa()
        |> to_string()
    end
  end

  defp peer_ip({:ok, {ip, _port}}), do: ip |> :inet_parse.ntoa() |> to_string()
  defp peer_ip(_peer), do: nil

  # What each caller of `NervesHubWeb.Channels.Platform.ask/3` does when no
  # answer comes.
  defp unanswered_cost(function) when function in [:device_join, :extensions_join], do: "join refused"

  defp unanswered_cost(function) when function in [:device_message, :device_notify, :device_broadcast],
    do: "device channel closed for the device to rejoin"

  defp unanswered_cost(:heartbeat), do: "heartbeat not recorded"
  defp unanswered_cost(:disconnect), do: "disconnect not recorded"
  defp unanswered_cost(_function), do: "message dropped"

  defp unanswered_detail(error) when is_exception(error), do: Exception.message(error)
  defp unanswered_detail(_error), do: nil
end
