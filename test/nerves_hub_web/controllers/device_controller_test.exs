defmodule NervesHubWeb.DeviceControllerTest do
  use NervesHubWeb.ConnCase.Browser, async: true

  alias NervesHub.Accounts
  alias NervesHub.AuditLogs
  alias NervesHub.DeviceFiles.DeviceFile
  alias NervesHub.Devices.Certificates
  alias NervesHub.Fixtures
  alias NervesHub.Repo

  describe "certificates" do
    test "download certificate for device", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      [cert | _] = Certificates.get_device_certificates(device)

      conn = get(conn, ~p"/org/#{org}/#{product}/devices/#{device}/certificate/#{cert.serial}/download")

      [str] = Plug.Conn.get_resp_header(conn, "content-disposition")

      assert str =~ "attachment; filename"
      assert conn.resp_body =~ "-----BEGIN CERTIFICATE-----"
    end
  end

  describe "export_audit_logs" do
    test "downloads a CSV when audit logs exist", %{
      conn: conn,
      org: org,
      product: product,
      user: user,
      device: device
    } do
      AuditLogs.audit!(user, device, "test action")

      conn = get(conn, ~p"/org/#{org}/#{product}/devices/#{device}/audit_logs/download")

      assert response_content_type(conn, :csv) =~ "text/csv"

      assert Plug.Conn.get_resp_header(conn, "content-disposition") == [
               ~s(attachment; filename="#{device.identifier}-audit-logs.csv")
             ]

      assert conn.resp_body =~ "test action"
    end

    test "redirects when no audit logs exist", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      assert AuditLogs.logs_for(device) == []

      conn = get(conn, ~p"/org/#{org}/#{product}/devices/#{device}/audit_logs/download")

      assert redirected_to(conn) == ~p"/org/#{org}/#{product}/devices"

      assert Phoenix.Flash.get(conn.assigns.flash, :error) ==
               "No audit logs exist for this device."
    end
  end

  describe "download_file" do
    defp insert_file(device, attrs \\ %{}) do
      now = DateTime.utc_now()

      %DeviceFile{
        org_id: device.org_id,
        product_id: device.product_id,
        device_id: device.id,
        ref: "crash",
        name: "erl_crash.dump",
        size: 96_000,
        sha256: String.duplicate("ab", 32),
        status: :stored,
        asked_at: now,
        accepted_at: now,
        stored_at: now
      }
      |> struct!(attrs)
      |> Repo.insert!()
    end

    defp download_path(org, product, device, file),
      do: ~p"/org/#{org}/#{product}/devices/#{device}/files/#{file.id}/download"

    test "sends the browser to storage for it", %{conn: conn, org: org, product: product, device: device} do
      file = insert_file(device)
      conn = get(conn, download_path(org, product, device, file))

      assert redirected_to(conn) =~ "device_files/#{device.id}/#{file.id}"
    end

    test "there's nothing to send for one that isn't stored", context do
      %{conn: conn, org: org, product: product, device: device} = context
      file = insert_file(device, %{status: :uploading, stored_at: nil})

      assert_raise NervesHubWeb.NotFoundError, fn -> get(conn, download_path(org, product, device, file)) end
    end

    test "another device's file isn't found under this one", context do
      %{conn: conn, org: org, product: product, device: device, firmware: firmware} = context
      file = org |> Fixtures.device_fixture(product, firmware) |> insert_file()

      assert_raise NervesHubWeb.NotFoundError, fn -> get(conn, download_path(org, product, device, file)) end
      assert_raise NervesHubWeb.NotFoundError, fn -> get(conn, download_path(org, product, device, %{id: "nope"})) end
    end

    test "needs permission to download files", %{conn: conn, org: org, product: product, device: device, user: user} do
      file = insert_file(device)
      {:ok, _} = Accounts.change_org_user_role(Accounts.get_org_user!(org, user.id), :view)

      assert_raise NervesHubWeb.UnauthorizedError, fn -> get(conn, download_path(org, product, device, file)) end
    end
  end
end
