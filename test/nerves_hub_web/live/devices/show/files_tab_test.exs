defmodule NervesHubWeb.Live.Devices.Show.FilesTabTest do
  # Not async: one test turns device files off for the whole instance.
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.Accounts
  alias NervesHub.AuditLogs
  alias NervesHub.DeviceFiles.DeviceFile
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.PubSub
  alias NervesHub.Fixtures
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  setup %{product: product, device: device} do
    product = turn_files(product, true)

    %{product: product, device: %{device | product: product}}
  end

  defp turn_files(product, on?),
    do: product |> Product.changeset(%{"extensions" => %{"file_uploads" => on?}}) |> Repo.update!()

  defp files_path(org, product, device), do: "/org/#{org.name}/#{product.name}/devices/#{device.identifier}/files"

  # A stored file, other than as `attrs` says.
  defp insert_file(device, attrs \\ %{}) do
    now = DateTime.utc_now()

    %DeviceFile{
      org_id: device.org_id,
      product_id: device.product_id,
      device_id: device.id,
      ref: "ref-#{System.unique_integer([:positive])}",
      name: "app.log",
      size: 48_213,
      sha256: String.duplicate("ab", 32),
      content_type: "text/plain",
      status: :stored,
      asked_at: now,
      accepted_at: now,
      url_expires_at: DateTime.add(now, 1, :hour),
      check_at: DateTime.add(now, 2, :hour),
      stored_at: now
    }
    |> struct!(attrs)
    |> Repo.insert!()
  end

  defp uploading(attrs), do: Map.merge(%{status: :uploading, stored_at: nil}, attrs)

  defp failed(attrs) do
    now = DateTime.utc_now()

    Map.merge(
      %{
        status: :failed,
        reason: :not_received,
        stored_at: nil,
        accepted_at: DateTime.add(now, -2, :hour),
        asked_at: DateTime.add(now, -2, :hour),
        url_expires_at: DateTime.add(now, -1, :hour),
        failed_at: now
      },
      attrs
    )
  end

  defp refused(attrs) do
    Map.merge(
      %{
        status: :refused,
        reason: :too_large,
        limit: 100_000_000,
        refused_count: 1,
        stored_at: nil,
        accepted_at: nil,
        url_expires_at: nil,
        check_at: nil
      },
      attrs
    )
  end

  defp as_view_only(%{org: org, user: user}) do
    {:ok, _} = Accounts.change_org_user_role(Accounts.get_org_user!(org, user.id), :view)
  end

  defp changed(device) do
    :ok = PubSub.broadcast(device.id, "files:updated", %{})
  end

  describe "the tab" do
    test "sits before Activity for a product with files on", %{conn: conn, org: org, product: product, device: device} do
      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> click_link("Files")
      |> assert_path(files_path(org, product, device))
      |> assert_has("#files-empty", text: "No files yet")
      |> assert_has("#files-tab p", text: "Stored files are kept for 30 days")
    end

    test "isn't there for a product without", %{conn: conn, org: org, product: product, device: device} do
      turn_files(product, false)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> refute_has("a", text: "Files")
      |> visit(files_path(org, product, device))
      |> assert_has("div", text: "File uploads aren't enabled for this product.")
    end

    test "says when the device has turned files off", %{conn: conn, org: org, product: product, device: device} do
      device |> Device.changeset(%{"extensions" => %{"file_uploads" => false}}) |> Repo.update!()

      conn
      |> visit(files_path(org, product, device))
      |> assert_has("div", text: "File uploads aren't enabled for this device.")
    end

    test "isn't there on an instance that hasn't turned files on", context do
      %{conn: conn, org: org, product: product, device: device} = context
      Application.put_env(:nerves_hub, :device_files_enabled, false)
      on_exit(fn -> Application.put_env(:nerves_hub, :device_files_enabled, true) end)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> refute_has("a", text: "Files")
      |> visit(files_path(org, product, device))
      |> assert_has("div", text: "Files aren't enabled for your platform.")
    end

    test "stays while the device has files, whatever is turned off", context do
      %{conn: conn, org: org, product: product, device: device} = context
      insert_file(device)
      turn_files(product, false)

      conn
      |> visit("/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      |> click_link("Files")
      |> assert_has("#files-list td", text: "app.log")
    end

    test "appears with a device's first file", %{conn: conn, org: org, product: product, device: device} do
      turn_files(product, false)
      session = visit(conn, "/org/#{org.name}/#{product.name}/devices/#{device.identifier}")
      refute_has(session, "a", text: "Files")

      insert_file(device)
      changed(device)

      assert_has(session, "a", text: "Files")
    end
  end

  describe "the list" do
    test "a stored file", %{conn: conn, org: org, product: product, device: device} do
      file = insert_file(device, %{metadata: %{"reason" => "watchdog", "boot_count" => 42}})

      conn
      |> visit(files_path(org, product, device))
      |> assert_has("#files-stored", text: "48 KB stored, kept for 30 days")
      |> assert_has("#file-#{file.id} td", text: "app.log")
      |> assert_has("#file-#{file.id} td", text: "Plain text")
      |> assert_has("#file-#{file.id} td", text: "watchdog")
      |> assert_has("#file-#{file.id} td", text: "42")
      |> assert_has("#file-#{file.id} td", text: "48 KB")
      |> assert_has("#file-#{file.id} a[href='#{files_path(org, product, device)}/#{file.id}/download']")
      |> refute_has("#file-#{file.id} td", text: "No end date")
    end

    test "one on its way, one that failed and one refused", context do
      %{conn: conn, org: org, product: product, device: device} = context
      uploading = insert_file(device, uploading(%{}))
      failed = insert_file(device, failed(%{}))
      refused = insert_file(device, refused(%{}))

      conn
      |> visit(files_path(org, product, device))
      |> assert_has("#file-#{uploading.id} td", text: "Uploading")
      |> assert_has("#file-#{uploading.id} td", text: "Started")
      |> assert_has("#file-#{failed.id} td", text: "Upload failed")
      |> assert_has("#file-#{failed.id} td", text: "The file never arrived. The device can send it again.")
      |> assert_has("#file-#{failed.id} td", text: "No end date")
      |> assert_has("#file-#{refused.id} td", text: "Refused")
      |> assert_has("#file-#{refused.id} td", text: "Over the 100 MB limit for one file")
      |> refute_has("a[aria-label^='Download']")
    end

    test "how long a failed one is kept, where the organization has a limit", context do
      %{conn: conn, org: org, product: product, device: device} = context
      {:ok, _org} = Accounts.set_org_file_limits(org, %{file_record_days_to_keep: 90})
      failed = insert_file(device, failed(%{}))

      conn
      |> visit(files_path(org, product, device))
      |> refute_has("#file-#{failed.id} td", text: "No end date")
    end

    test "refusals counted together are one row", %{conn: conn, org: org, product: product, device: device} do
      attrs = %{ref: nil, name: nil, size: nil, sha256: nil, content_type: nil, refused_count: 1240}
      file = insert_file(device, refused(attrs))

      conn
      |> visit(files_path(org, product, device))
      |> assert_has("#file-#{file.id} td", text: "Refused 1,240 more times")
      |> assert_has("#file-#{file.id} td", text: "–")
      |> visit(files_path(org, product, device) <> "?file=#{file.id}")
      |> assert_has("#file-panel h2", text: "Refused 1,240 more times")
      |> assert_has("#file-why", text: "The first 100 files refused in 24 hours each have an entry")
      |> assert_has("#file-happened dd", text: "The first of these was refused")
    end

    test "filters by status, and keeps the filter in the address", context do
      %{conn: conn, org: org, product: product, device: device} = context
      insert_file(device)
      insert_file(device, failed(%{name: "core.gz"}))

      conn
      |> visit(files_path(org, product, device))
      |> assert_has("#file-filter-all", text: "2")
      |> assert_has("#file-filter-failed", text: "1")
      |> click_link("#file-filter-failed", "Failed")
      |> assert_path(files_path(org, product, device), query_params: %{status: "failed"})
      |> assert_has("#files-list td", text: "core.gz")
      |> refute_has("#files-list td", text: "app.log")
      |> click_link("#file-filter-refused", "Refused")
      |> assert_has("#files-none-match", text: "No refused files")
      |> click_link("Show all files")
      |> assert_path(files_path(org, product, device))
      |> assert_has("#files-list td", text: "app.log")
    end

    test "is paged, and a page past the end is the last", %{conn: conn, org: org, product: product, device: device} do
      for n <- 1..27, do: insert_file(device, %{name: "log-#{n}.txt"})

      conn
      |> visit(files_path(org, product, device))
      |> assert_has("#files-pager p", text: "1–25 of 27 files")
      |> assert_has("#files-list tbody tr", count: 25)
      |> click_button("Next page")
      |> assert_path(files_path(org, product, device), query_params: %{page_number: 2})
      |> assert_has("#files-list tbody tr", count: 2)
      |> visit(files_path(org, product, device) <> "?page_number=9")
      |> assert_has("#files-pager p", text: "26–27 of 27 files")
      |> assert_has("#files-list tbody tr", count: 2)
    end

    test "an address with nonsense in it shows the first page of everything", context do
      %{conn: conn, org: org, product: product, device: device} = context
      insert_file(device)

      conn
      |> visit(files_path(org, product, device) <> "?status=lost&page_number=-1&page_size=7&file=nope")
      |> assert_has("#files-pager p", text: "1–1 of 1 file")
      |> refute_has("#file-panel")
    end

    test "another device's files aren't in it", %{conn: conn, org: org, product: product, device: device} = context do
      other = Fixtures.device_fixture(org, product, context.firmware)
      file = insert_file(other)

      conn
      |> visit(files_path(org, product, device) <> "?file=#{file.id}")
      |> assert_has("#files-empty")
      |> refute_has("#file-panel")
    end

    test "changes show as they happen, held to one re-read a second", context do
      %{conn: conn, org: org, product: product, device: device} = context
      file = insert_file(device, uploading(%{}))

      session =
        conn
        |> visit(files_path(org, product, device))
        |> assert_has("#file-#{file.id}[data-status='uploading']")

      changed(device)
      file |> Ecto.Changeset.change(status: :stored, stored_at: DateTime.utc_now()) |> Repo.update!()
      changed(device)

      assert_has(session, "#file-#{file.id}[data-status='stored']", timeout: 2000)
    end
  end

  describe "a file's panel" do
    test "opens from its row and closes", %{conn: conn, org: org, product: product, device: device} do
      made_at = ~U[2027-01-01 09:02:36.000000Z]
      file = insert_file(device, %{made_at: made_at, metadata: %{"camera" => "dock-2"}})

      conn
      |> visit(files_path(org, product, device))
      |> click_link("Details for app.log")
      |> assert_path(files_path(org, product, device), query_params: %{file: file.id})
      |> assert_has("#file-panel h2", text: "app.log")
      |> assert_has("#file-metadata dt", text: "camera")
      |> assert_has("#file-metadata dd", text: "dock-2")
      |> assert_has("#file-details dt", text: "Made on the device")
      |> assert_has("#file-details dd", text: file.ref)
      |> assert_has("#file-details dd", text: file.sha256)
      |> refute_has("#file-preview")
      |> refute_has("#file-happened")
      |> within("#file-panel", &click_button(&1, "Close"))
      |> assert_path(files_path(org, product, device))
      |> refute_has("#file-panel")
    end

    test "↑ and ↓ step through the page, and stop at its ends", context do
      %{conn: conn, org: org, product: product, device: device} = context
      older = insert_file(device, %{name: "older.log", asked_at: DateTime.add(DateTime.utc_now(), -1, :hour)})
      newer = insert_file(device, %{name: "newer.log"})

      conn
      |> visit(files_path(org, product, device) <> "?file=#{newer.id}")
      |> unwrap(&render_keydown(element(&1, "#file-step-down"), %{"key" => "ArrowDown"}))
      |> assert_has("#file-panel h2", text: "older.log")
      |> unwrap(&render_keydown(element(&1, "#file-step-down"), %{"key" => "ArrowDown"}))
      |> assert_has("#file-panel h2", text: "older.log")
      |> unwrap(&render_keydown(element(&1, "#file-step-up"), %{"key" => "ArrowUp"}))
      |> assert_has("#file-panel h2", text: "newer.log")
      |> assert_path(files_path(org, product, device), query_params: %{file: newer.id})

      assert older.id != newer.id
    end

    test "opens from its address when it isn't on the page", context do
      %{conn: conn, org: org, product: product, device: device} = context
      insert_file(device)
      failed = insert_file(device, failed(%{name: "core.gz"}))

      conn
      |> visit(files_path(org, product, device) <> "?status=stored&file=#{failed.id}")
      |> refute_has("#files-list td", text: "core.gz")
      |> assert_has("#file-panel h2", text: "core.gz")
      |> assert_has("#file-why", text: "it can ask to send it again")
      |> assert_has("#file-happened dd", text: "The device asked to send the file")
      |> assert_has("#file-happened dd", text: "The upload link expired")
      |> assert_has("#file-happened dd", text: "Nothing had arrived, so it was marked as failed")
      |> refute_has("#download-file")
    end

    test "shows an image, but not one too large to fetch for it", context do
      %{conn: conn, org: org, product: product, device: device} = context
      image = insert_file(device, %{name: "dock.png", content_type: "image/png"})
      large = insert_file(device, %{name: "large.png", content_type: "image/png", size: 21_000_000})
      svg = insert_file(device, %{name: "drawing.svg", content_type: "image/svg+xml"})

      download = files_path(org, product, device) <> "/#{image.id}/download"

      conn
      |> visit(files_path(org, product, device) <> "?file=#{image.id}")
      |> assert_has("#file-#{image.id} [data-thumbnail] img[src='#{download}']")
      |> assert_has("#file-preview img[src='#{download}']")
      |> refute_has("#file-#{large.id} [data-thumbnail]")
      |> refute_has("#file-#{svg.id} [data-thumbnail]")
      |> visit(files_path(org, product, device) <> "?file=#{large.id}")
      |> assert_has("#download-file")
      |> refute_has("#file-preview")
      |> visit(files_path(org, product, device) <> "?file=#{svg.id}")
      |> refute_has("#file-preview")
    end

    test "what a device sent is shown as text", %{conn: conn, org: org, product: product, device: device} do
      name = "<img src=x onerror=alert(1)>.log"
      file = insert_file(device, %{name: name, metadata: %{"<b>key</b>" => %{"nested" => ["<i>1</i>"]}}})

      conn
      |> visit(files_path(org, product, device) <> "?file=#{file.id}")
      |> assert_has("#file-panel h2", text: name)
      |> assert_has("#file-metadata dt", text: "<b>key</b>")
      |> assert_has("#file-metadata dd", text: ~s({"nested":["<i>1</i>"]}))
      |> refute_has("#file-panel h2 img")
      |> refute_has("#file-metadata b")
    end
  end

  describe "deleting" do
    test "asks first, then deletes and says so in Activity", context do
      %{conn: conn, org: org, product: product, device: device} = context
      file = insert_file(device)

      session =
        conn
        |> visit(files_path(org, product, device) <> "?file=#{file.id}")
        |> click_button("Delete…")
        |> assert_has("#delete-file-dialog h2", text: "Delete app.log?")
        |> assert_has("#delete-file-dialog", text: "can't be undone")
        |> unwrap(&render_click(&1, "cancel-delete-file"))
        |> refute_has("#delete-file-dialog")
        |> assert_has("#file-panel")

      assert Repo.reload(file)

      session
      |> click_button("Delete…")
      |> click_button("Delete file")
      |> assert_has("div", text: "Deleted app.log.")
      |> assert_path(files_path(org, product, device))
      |> refute_has("#file-panel")
      |> assert_has("#files-empty")

      refute Repo.reload(file)
      assert [%{kind: :file_deleted, description: description}] = AuditLogs.logs_for(device)
      assert description =~ "app.log"
    end

    test "one still uploading can't be", %{conn: conn, org: org, product: product, device: device} do
      file = insert_file(device, uploading(%{}))

      conn
      |> visit(files_path(org, product, device) <> "?file=#{file.id}")
      |> assert_has("#file-panel")
      |> refute_has("button", text: "Delete…")
      |> unwrap(&render_click(&1, "delete-file", %{"id" => file.id}))
      |> assert_has("div", text: "That file has changed since this page showed it, so it wasn't deleted.")

      assert Repo.reload(file)
    end

    test "one that someone else deleted first", %{conn: conn, org: org, product: product, device: device} do
      file = insert_file(device)
      kept = insert_file(device, %{name: "kept.log"})
      session = visit(conn, files_path(org, product, device) <> "?file=#{file.id}")
      Repo.delete!(file)

      session
      |> click_button("Delete…")
      |> assert_has("div", text: "That file has changed since this page showed it, so it wasn't deleted.")
      |> refute_has("#file-panel")
      |> assert_has("#file-#{kept.id}")
    end

    test "only reaches this device's files", %{conn: conn, org: org, product: product, device: device} = context do
      other = Fixtures.device_fixture(org, product, context.firmware)
      file = insert_file(other)

      conn
      |> visit(files_path(org, product, device))
      |> unwrap(&render_click(&1, "delete-file", %{"id" => file.id}))

      assert Repo.reload(file)
    end
  end

  describe "a member who can only look" do
    test "sees the list and the details, and no way to fetch or delete", context do
      %{conn: conn, org: org, product: product, device: device} = context
      as_view_only(context)
      file = insert_file(device, %{name: "dock.png", content_type: "image/png"})

      conn
      |> visit(files_path(org, product, device) <> "?file=#{file.id}")
      |> assert_has("#file-panel h2", text: "dock.png")
      |> refute_has("[href$='/download']")
      |> refute_has("img[src$='/download']")
      |> refute_has("button", text: "Delete…")
    end

    test "is refused when the page is made to ask anyway", context do
      %{conn: conn, org: org, product: product, device: device} = context
      as_view_only(context)
      file = insert_file(device)

      {:ok, view, _html} = live(conn, files_path(org, product, device))

      Process.flag(:trap_exit, true)

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(render_click(view, "delete-file", %{"id" => file.id}))

      assert Repo.reload(file)
    end
  end
end
