defmodule NervesHubWeb.Live.Devices.ImportDevicesTest do
  use NervesHubWeb.ConnCase.Browser, async: true
  use AssertEventually, timeout: 1_000, interval: 50

  alias NervesHub.Accounts
  alias NervesHub.Devices
  alias NervesHub.Devices.Device
  alias NervesHub.Fixtures
  alias NervesHub.Products.Notification
  alias NervesHub.Repo

  defp import_path(org, product), do: "/org/#{org.name}/#{product.name}/devices/import"

  defp write_csv(tmp_dir, name, rows) do
    path = Path.join(tmp_dir, name)
    File.write!(path, NimbleCSV.RFC4180.dump_to_iodata(rows))
    path
  end

  test "opens from the devices list, keeping its query", %{conn: conn, org: org, product: product} do
    conn
    |> visit("/org/#{org.name}/#{product.name}/devices?state=online")
    |> click_link("#devices-menu #import-devices-link", "Import devices")
    |> assert_path(import_path(org, product), query_params: %{"state" => "online"})
    |> assert_has("#import-devices h2", text: "Import devices")
  end

  test "opens from a product's onboarding while it has no devices", %{conn: conn, org: org, user: user} do
    empty = Fixtures.product_fixture(user, org, %{name: "Empty"})

    conn
    |> visit("/org/#{org.name}/#{empty.name}/devices")
    |> click_link("#onboarding-import a", "Import it")
    |> assert_path(import_path(org, empty))
    |> assert_has("#import-devices h2", text: "Import devices")
  end

  test "is only for members who can add devices", %{org: org, product: product} do
    member = Fixtures.user_fixture()
    {:ok, _} = Accounts.add_org_user(org, member, %{role: :view})

    member
    |> signed_in_conn()
    |> visit(import_path(org, product))
    |> refute_has("#import-devices")
    |> refute_has("#import-devices-link")

    empty = Fixtures.product_fixture(Fixtures.user_fixture(), org, %{name: "Empty"})

    member
    |> signed_in_conn()
    |> visit("/org/#{org.name}/#{empty.name}/devices")
    |> assert_has("#device-onboarding")
    |> refute_has("#onboarding-import")
  end

  test "creates the devices in a CSV, with their certificates", %{
    conn: conn,
    org: org,
    product: product,
    tmp_dir: tmp_dir
  } do
    certificate = X509.Certificate.self_signed(X509.PrivateKey.new_ec(:secp256r1), "/CN=ui-import-1")

    path =
      write_csv(tmp_dir, "devices.csv", [
        ["identifier", "description", "tags", "product", "org", "certificates"],
        ["ui-import-1", "From the UI", "prod,eu", "elsewhere", "other", X509.Certificate.to_pem(certificate)],
        ["ui-import-2", "", "", "elsewhere", "other", ""]
      ])

    conn
    |> visit(import_path(org, product))
    |> upload("Choose a CSV file", path)
    |> assert_has("[data-devices-file]", text: "devices.csv")
    |> click_button("Import")
    |> assert_has("[role=alert]", text: "Importing devices.")
    |> assert_path("/org/#{org.name}/#{product.name}/devices")

    eventually assert Repo.aggregate(Notification, :count) == 1
    assert %{"created" => 2, "failed" => 0} = Repo.one!(Notification).metadata

    assert %Device{description: "From the UI", tags: ["prod", "eu"]} =
             device = Repo.get_by!(Device, identifier: "ui-import-1")

    assert device.product_id == product.id
    assert {:ok, %{id: id}} = Devices.Certificates.get_device_by_x509(certificate)
    assert id == device.id
  end

  test "lists what's wrong with a file it can't read, and imports nothing", %{
    conn: conn,
    org: org,
    product: product,
    tmp_dir: tmp_dir
  } do
    bad_header = write_csv(tmp_dir, "header.csv", [["serial"], ["ui-import-1"]])

    bad_rows =
      write_csv(tmp_dir, "rows.csv", [
        ["identifier", "tags"],
        ["ui-import-1", ""],
        ["ui-import-2", "has space"],
        ["ui-import-1", ""]
      ])

    conn
    |> visit(import_path(org, product))
    |> upload("Choose a CSV file", bad_header)
    |> click_button("Import")
    |> assert_has("#import-devices-problems", text: "Nothing was imported.")
    |> assert_has("#import-devices-problems li", text: "The header row has columns an import doesn't read: serial.")
    |> upload("Choose a CSV file", bad_rows)
    |> click_button("Import")
    |> assert_has("#import-devices-problems li", text: "Row 3, tags: tags cannot contain spaces")
    |> assert_has("#import-devices-problems li", text: "Row 4, identifier: repeats the identifier of row 2")

    refute Repo.get_by(Device, identifier: "ui-import-1")
    assert Repo.aggregate(Notification, :count) == 0
  end

  test "keeps Import off until the file has uploaded and was accepted", %{conn: conn, org: org, product: product} do
    {:ok, lv, _html} = live(conn, import_path(org, product))
    import_button = "#import-devices-form button[type=submit]"

    assert has_element?(lv, import_button <> "[disabled]")

    refused = file_input(lv, "#import-devices-form", :devices_csv, [%{name: "devices.txt", content: "identifier\n"}])
    assert {:error, [[_ref, :not_accepted]]} = render_upload(refused, "devices.txt")
    assert has_element?(lv, "#import-devices", "Choose a .csv file.")
    assert has_element?(lv, import_button <> "[disabled]")

    # Sent anyway, the import answers rather than reading a file that never uploaded.
    assert lv |> form("#import-devices-form") |> render_submit() =~ "The file hasn&#39;t uploaded."
    refute Repo.get_by(Device, identifier: "ui-import-1")
  end

  test "doesn't read a file that is still uploading", %{conn: conn, org: org, product: product} do
    {:ok, lv, _html} = live(conn, import_path(org, product))
    content = "identifier\nui-import-1\n"

    uploading = file_input(lv, "#import-devices-form", :devices_csv, [%{name: "devices.csv", content: content}])
    render_upload(uploading, "devices.csv", 50)

    assert has_element?(lv, "#import-devices-form button[type=submit][disabled]")
    assert lv |> form("#import-devices-form") |> render_submit() =~ "The file hasn&#39;t uploaded."
    refute Repo.get_by(Device, identifier: "ui-import-1")
  end

  test "shows the first problems and counts the rest", %{conn: conn, org: org, product: product, tmp_dir: tmp_dir} do
    path = write_csv(tmp_dir, "spaces.csv", [["identifier", "tags"] | Enum.map(1..20, &["ui-import-#{&1}", "a b"])])

    conn
    |> visit(import_path(org, product))
    |> upload("Choose a CSV file", path)
    |> click_button("Import")
    |> assert_has("#import-devices-problems li", count: 8)
    |> assert_has("#import-devices-problems li", text: "Row 9, tags: tags cannot contain spaces")
    |> assert_has("#import-devices-problems p", text: "And 12 more.")

    refute Repo.get_by(Device, identifier: "ui-import-1")
  end
end
