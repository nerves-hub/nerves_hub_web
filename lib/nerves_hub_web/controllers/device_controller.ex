defmodule NervesHubWeb.DeviceController do
  use NervesHubWeb, :controller

  alias NervesHub.AuditLogs
  alias NervesHub.DeviceFiles
  alias NervesHubWeb.Plugs.Device

  plug(Device)

  plug(:require_membership when action in [:download_certificate, :export_audit_logs])
  plug(:require_permission, :"device:files:download" when action in [:download_file])

  def download_certificate(%{assigns: %{device: device}} = conn, %{"serial" => serial}) do
    case Enum.find(device.device_certificates, &(&1.serial == serial)) do
      %{der: der} ->
        filename = "#{device.identifier}-cert.pem"
        pem = X509.Certificate.from_der!(der) |> X509.Certificate.to_pem()
        send_download(conn, {:binary, pem}, filename: filename)

      _ ->
        conn
    end
  end

  # Sends the browser to storage for it, so the file never passes through here.
  # The Files tab's previews use this too: storage answers with an attachment,
  # which an <img> shows all the same.
  def download_file(%{assigns: %{device: device}} = conn, %{"file_id" => file_id}) do
    with {:ok, file} <- DeviceFiles.fetch(device, file_id),
         {:ok, url} <- DeviceFiles.download_url(file) do
      redirect(conn, external: url)
    else
      {:error, reason} when reason in [:not_found, :not_stored] -> raise NervesHubWeb.NotFoundError
    end
  end

  def export_audit_logs(%{assigns: %{current_scope: %{org: org, product: product}, device: device}} = conn, _params) do
    case AuditLogs.logs_for(device) do
      [] ->
        conn
        |> put_flash(:error, "No audit logs exist for this device.")
        |> redirect(to: ~p"/org/#{org}/#{product}/devices")

      audit_logs ->
        audit_logs = AuditLogs.format_for_csv(audit_logs)

        send_download(conn, {:binary, audit_logs}, filename: "#{device.identifier}-audit-logs.csv")
    end
  end
end
