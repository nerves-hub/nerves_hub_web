defmodule NervesHubWeb.Live.Product.ComponentModelTest do
  use NervesHubWeb.ConnCase.Browser, async: false

  alias NervesHub.Accounts
  alias NervesHub.AnalyticsRepo
  alias NervesHub.ComponentArtifacts
  alias NervesHub.ComponentArtifacts.ImageRegistry
  alias NervesHub.ComponentUpdates
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Components
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.Support.ComponentArtifactFiles, as: Files
  alias NervesHubWeb.Plugs.Attack

  @rp2350 %{namespace: "mcu", vendor: "raspberrypi", model: "rp2350"}

  setup %{product: product, device: device} do
    AnalyticsRepo.query!("TRUNCATE TABLE device_component_history")
    on_exit(fn -> AnalyticsRepo.query!("TRUNCATE TABLE device_component_history") end)

    {:ok, product} = product |> Product.changeset(%{"extensions" => %{"components" => true}}) |> Repo.update()

    sync(device, [
      %{
        "namespace" => "mcu",
        "vendor" => "raspberrypi",
        "model" => "rp2350",
        "model_name" => "RP2350",
        "vendor_name" => "Raspberry Pi",
        "serial" => "e661",
        "versions" => %{"firmware" => "1.4.2", "power_profile" => "3"}
      },
      %{
        "namespace" => "zigbee",
        "vendor" => "1286",
        "model" => "SNZB-02D",
        "vendor_name" => "Sonoff",
        "serial" => "00:12:4b:00:2a:3f:91:c7",
        "versions" => %{"firmware" => "0x00001004"}
      }
    ])

    %{product: product}
  end

  defp sync(device, components) do
    info = %DeviceInfo{
      device_id: device.id,
      device_identifier: device.identifier,
      org_id: device.org_id,
      product_id: device.product_id
    }

    now = DateTime.utc_now()
    {:ok, entries} = Components.parse(components, now)
    :ok = Components.sync_snapshot(info, entries, now)
  end

  defp upload!(product, user, name, contents, params) do
    path = Files.write!(name, contents)
    {:ok, info} = ComponentArtifacts.inspect_file(path, name)
    {:ok, artifact} = ComponentArtifacts.create(product, user, @rp2350, info, path, params)
    artifact
  end

  defp model_path(org, product), do: "/org/#{org.name}/#{product.name}/components/mcu/raspberrypi/rp2350"

  test "lists the versions uploaded and the ones reported", %{conn: conn, org: org, product: product, user: user} do
    upload!(product, user, "power-1.5.0.uf2", Files.uf2(), %{"key" => "firmware", "version" => "1.5.0"})

    upload!(product, user, "power-profile-4.bin", "winter", %{
      "key" => "power_profile",
      "version" => "4",
      "label" => "Winter"
    })

    conn
    |> visit(model_path(org, product))
    |> assert_has("h1, nav", text: "Raspberry Pi RP2350")
    |> assert_has("#model-working", text: "1")
    |> assert_has("#versions-firmware", text: "1 uploaded · 1 running")
    |> assert_has("#versions-firmware", text: "1.5.0")
    |> assert_has("#versions-firmware", text: "power-1.5.0.uf2")
    |> assert_has("#versions-firmware", text: "No release yet")
    |> assert_has("#versions-firmware", text: "1.4.2")
    |> assert_has("#versions-firmware", text: "Not uploaded")
    |> assert_has("#versions-power_profile", text: "Winter")
    |> assert_has("#model-distribution", text: "1.4.2")
  end

  test "counts the versions only once the page connects", %{conn: conn, org: org, product: product} do
    html = conn |> get(model_path(org, product)) |> html_response(200)

    assert html =~ ~s(id="model-working")
    refute html =~ ~s(id="model-versions")
  end

  test "is reached from its row on the Components page", %{conn: conn, org: org, product: product} do
    conn
    |> visit("/org/#{org.name}/#{product.name}/components")
    |> click_link("Raspberry Pi RP2350")
    |> assert_path(model_path(org, product))
  end

  test "keeps a model with a slash in its name to one segment, as a container's repository has",
       %{conn: conn, org: org, product: product, device: device} do
    sync(device, [
      %{
        "namespace" => "custom",
        "vendor" => "acme",
        "model" => "acme/web",
        "vendor_name" => "Acme",
        "model_name" => "Web",
        "serial" => "web",
        "versions" => %{"firmware" => "1.0.0"}
      }
    ])

    path = "/org/#{org.name}/#{product.name}/components/custom/acme/acme%2Fweb"

    conn
    |> visit("/org/#{org.name}/#{product.name}/components")
    |> click_link("Acme Web")
    |> assert_path(path)
    |> assert_has("#model-working", text: "1")
    |> click_link("Upload version")
    |> assert_has("#upload-component-artifact")
    |> unwrap(&render_patch(&1, path))
    |> refute_has("#upload-component-artifact")
    |> assert_has("#versions-firmware", text: "1.0.0")
  end

  test "a model no device reports isn't found", %{conn: conn, org: org, product: product} do
    assert_raise Ecto.NoResultsError, fn ->
      visit(conn, "/org/#{org.name}/#{product.name}/components/mcu/raspberrypi/rp2040")
    end
  end

  test "isn't found while the product's components are off", %{conn: conn, org: org, product: product} do
    {:ok, _product} = product |> Product.changeset(%{"extensions" => %{"components" => false}}) |> Repo.update()

    assert_raise Ecto.NoResultsError, fn -> visit(conn, model_path(org, product)) end
  end

  test "uploads a UF2 file as a version", %{conn: conn, org: org, product: product} do
    path = Files.write!("power-controller-1.5.1.uf2", Files.uf2())

    conn
    |> visit(model_path(org, product))
    |> click_link("Upload version")
    |> upload("Choose a file", path, exact: false)
    |> assert_has("#component-artifact-file", text: "UF2 file")
    |> assert_has("#upload-component-artifact", text: "The rp2350 this model is")
    |> assert_has("#component-artifact-form_version[value='1.5.1']")
    |> fill_in("Label", with: "Brown-out fix", exact: false)
    |> click_button("#component-artifact-form button[type=submit]", "Upload")
    |> assert_has("#versions-firmware", text: "Brown-out fix")
    |> assert_has("#versions-firmware", text: "1.5.1")

    assert [%{version: "1.5.1", label: "Brown-out fix", format: :uf2}] =
             ComponentArtifacts.list_for_model(product, @rp2350)
  end

  test "says the device checks what can't be read from a file", %{conn: conn, org: org, product: product} do
    unknown_family = Files.write!("power-controller.uf2", Files.uf2(family: nil))
    binary = Files.write!("power-profile-4.bin", "winter")

    conn
    |> visit(model_path(org, product) <> "?upload=version")
    |> upload("Choose a file", unknown_family, exact: false)
    |> assert_has("#upload-component-artifact",
      text: "Can't tell from its family. The device checks it before flashing."
    )
    |> click_button("Change")
    |> upload("Choose a file", binary, exact: false)
    |> assert_has("#upload-component-artifact", text: "so it's handed to the device as it is.")
  end

  test "says why a file can't be for the model", %{conn: conn, org: org, product: product} do
    path = Files.write!("rp2040.uf2", Files.uf2(family: 0xE48BFF56))

    conn
    |> visit(model_path(org, product) <> "?upload=version")
    |> upload("Choose a file", path, exact: false)
    |> assert_has("#component-artifact-file-error", text: "This file is for RP2040, and Raspberry Pi RP2350 is rp2350.")
  end

  test "removes the files it refuses or lets go of", %{conn: conn, org: org, product: product} do
    refused = Files.write!("rp2040.uf2", Files.uf2(family: 0xE48BFF56))
    path = Files.write!("power-controller-1.5.1.uf2", Files.uf2())

    session =
      conn
      |> visit(model_path(org, product) <> "?upload=version")
      |> upload("Choose a file", refused, exact: false)
      |> assert_has("#component-artifact-file-error")

    assert held_files(session) == []

    session =
      session
      |> upload("Choose a file", path, exact: false)
      |> assert_has("#component-artifact-file")

    assert [_held] = held_files(session)

    session =
      session
      |> click_button("Change")
      |> upload("Choose a file", path, exact: false)
      |> assert_has("#component-artifact-file")

    assert [_held] = held_files(session)

    session = unwrap(session, &render_patch(&1, model_path(org, product)))
    assert held_files(session) == []
  end

  # The temporary files the page's process holds that are still on disk.
  defp held_files(session) do
    unwrap(session, fn view ->
      send(self(), {:page, view.pid})
      render(view)
    end)

    assert_received {:page, pid}
    for {_pid, %{path: path}} <- :ets.lookup(Briefly.Entry.Path, pid), File.exists?(path), do: path
  end

  test "uploads a Zigbee OTA file from the Components page, matched by its manufacturer",
       %{conn: conn, org: org, product: product} do
    path = Files.write!("SNZB-02D_v1006.ota", Files.zigbee_ota())

    conn
    |> visit("/org/#{org.name}/#{product.name}/components")
    |> click_link("Upload artifact")
    |> upload("Choose a file", path, exact: false)
    |> assert_has("#component-artifact-file", text: "Zigbee OTA file")
    |> assert_has("#component-artifact-model", text: "Sonoff SNZB-02D")
    |> assert_has("#component-artifact-form_version[value='0x00001006']")
    |> click_button("#component-artifact-form button[type=submit]", "Upload")
    |> assert_path("/org/#{org.name}/#{product.name}/components/zigbee/1286/SNZB-02D")
    |> assert_has("#versions-firmware", text: "0x00001006")
  end

  test "deletes a version", %{conn: conn, org: org, product: product, user: user} do
    upload!(product, user, "power-1.5.0.uf2", Files.uf2(), %{"key" => "firmware", "version" => "1.5.0"})

    conn
    |> visit(model_path(org, product))
    |> click_button("Delete 1.5.0")
    |> assert_has("#delete-artifact", text: "is deleted, and no release can send it.")
    |> within("#delete-artifact", &click_button(&1, "Delete"))
    |> refute_has("#versions-firmware", text: "power-1.5.0.uf2")

    assert ComponentArtifacts.list_for_model(product, @rp2350) == []
  end

  test "won't delete a version a release carries", context do
    %{conn: conn, org: org, product: product, user: user, deployment_group: deployment_group, firmware: firmware} =
      context

    artifact = upload!(product, user, "power-1.5.0.uf2", Files.uf2(), %{"key" => "firmware", "version" => "1.5.0"})
    deployment_group = ManagedDeployments.load_current_release(deployment_group)

    {:ok, _} =
      ManagedDeployments.create_deployment_release(deployment_group, firmware, nil, user, %{},
        component_artifacts: [artifact]
      )

    conn
    |> visit(model_path(org, product))
    |> click_button("Delete 1.5.0")
    |> within("#delete-artifact", &click_button(&1, "Delete"))
    |> assert_has("[role=alert], p", text: "Version 1.5.0 is in a release, so it can't be deleted.")
    |> assert_has("#versions-firmware", text: "1.5.0")
  end

  test "says when somebody else deleted the version first", %{conn: conn, org: org, product: product, user: user} do
    artifact = upload!(product, user, "power-1.5.0.uf2", Files.uf2(), %{"key" => "firmware", "version" => "1.5.0"})

    session =
      conn
      |> visit(model_path(org, product))
      |> click_button("Delete 1.5.0")

    {:ok, _artifact} = ComponentArtifacts.delete(product, user, artifact)

    session
    |> within("#delete-artifact", &click_button(&1, "Delete"))
    |> assert_has("#flash-info", text: "Version 1.5.0 was already deleted.")
    |> refute_has("#versions-firmware", text: "power-1.5.0.uf2")
  end

  test "a member who can't upload sees no way to", %{conn: conn, org: org, product: product, user: user} do
    {:ok, _} = Accounts.change_org_user_role(Accounts.get_org_user!(org, user.id), :view)

    conn
    |> visit(model_path(org, product) <> "?upload=version")
    |> refute_has("a", text: "Upload version")
    |> refute_has("#upload-component-artifact")
  end

  describe "updates sent by releases" do
    setup context do
      %{org: org, product: product, user: user, firmware: firmware, deployment_group: deployment_group} = context

      deployment_group = deployment_group |> Ecto.Changeset.change(is_active: true) |> Repo.update!()
      device = Fixtures.device_fixture(org, product, firmware, %{deployment_id: deployment_group.id})

      sync(device, [
        %{
          "namespace" => "mcu",
          "vendor" => "raspberrypi",
          "model" => "rp2350",
          "serial" => "f00d",
          "versions" => %{"firmware" => "1.4.2"}
        }
      ])

      artifact = upload!(product, user, "power-1.5.0.uf2", Files.uf2(), %{"key" => "firmware", "version" => "1.5.0"})

      {:ok, _} =
        deployment_group
        |> ManagedDeployments.load_current_release()
        |> ManagedDeployments.create_deployment_release(firmware, nil, user, %{}, component_artifacts: [artifact])

      %{deployment_group: deployment_group, in_group: device, artifact: artifact}
    end

    defp fail!(device, detail, serial \\ "f00d") do
      {:ok, [%{"update_id" => update_id}]} = ComponentUpdates.target_versions(device.id)

      info = %DeviceInfo{device_id: device.id, org_id: device.org_id, product_id: device.product_id}

      :ok =
        ComponentUpdates.record_status(info, %{
          "update_id" => update_id,
          "serial" => serial,
          "status" => "failed",
          "reason" => "checksum_mismatch",
          "detail" => detail
        })
    end

    test "says which group's current release sends a version", context do
      %{conn: conn, org: org, product: product, deployment_group: deployment_group, firmware: firmware} = context

      conn
      |> visit(model_path(org, product))
      |> assert_has("#artifact-#{context.artifact.uuid}", text: deployment_group.name)
      |> assert_has("#artifact-#{context.artifact.uuid}", text: "current release #{firmware.version}")
    end

    test "lists the components whose update failed, and retries them all", context do
      %{conn: conn, org: org, product: product, in_group: device, deployment_group: deployment_group} = context
      fail!(device, "bootloader refused the image")

      conn
      |> visit(model_path(org, product))
      |> assert_has("#model-failures", text: "Didn’t update")
      |> assert_has("#model-failures", text: "Updates that failed. Other components on each device aren’t affected.")
      |> assert_has("#model-failures", text: device.identifier)
      |> assert_has("#model-failures", text: "f00d")
      |> assert_has("#model-failures", text: deployment_group.name)
      |> assert_has("#model-failures", text: "1.4.2 → 1.5.0")
      |> assert_has("#model-failures", text: "Checksum mismatch: bootloader refused the image")
      |> click_button("Retry all 1")
      |> assert_has("[role=alert], p", text: "Sent again to 1 device.")
      |> refute_has("#model-failures")
    end

    test "says when nothing is left to retry by the time it's asked", context do
      %{conn: conn, org: org, product: product, user: user, in_group: device} = context
      fail!(device, nil)

      session =
        conn
        |> visit(model_path(org, product))
        |> assert_has("#model-failures", text: "Checksum mismatch")

      {:ok, 1} =
        ComponentUpdates.retry_failures(product, %{namespace: "mcu", vendor: "raspberrypi", model: "rp2350"}, user)

      session
      |> click_button("Retry all 1")
      |> assert_has("[role=alert], p",
        text: "Nothing to retry. Each failed update was already sent again or no longer applies."
      )
    end

    test "past the first ten, says Retry all sends the rest only to a member who can use it", context do
      %{conn: conn, org: org, product: product, user: user, firmware: firmware} = context
      %{deployment_group: deployment_group, in_group: device} = context

      for _i <- 1..10 do
        other = Fixtures.device_fixture(org, product, firmware, %{deployment_id: deployment_group.id})

        sync(other, [
          %{
            "namespace" => "mcu",
            "vendor" => "raspberrypi",
            "model" => "rp2350",
            "serial" => "f00d",
            "versions" => %{"firmware" => "1.4.2"}
          }
        ])

        fail!(other, nil)
      end

      fail!(device, nil)

      conn
      |> visit(model_path(org, product))
      |> assert_has("#model-failures p", text: "And 1 more")
      |> assert_has("#model-failures p", text: "which Retry all sends again too")

      {:ok, _} = Accounts.change_org_user_role(Accounts.get_org_user!(org, user.id), :view)

      conn
      |> visit(model_path(org, product))
      |> assert_has("#model-failures p", text: "And 1 more")
      |> refute_has("#model-failures", text: "Retry all")
    end

    test "a member who can't manage releases can't retry", context do
      %{conn: conn, org: org, product: product, user: user, in_group: device} = context
      fail!(device, nil)
      {:ok, _} = Accounts.change_org_user_role(Accounts.get_org_user!(org, user.id), :view)

      conn
      |> visit(model_path(org, product))
      |> assert_has("#model-failures", text: "Checksum mismatch")
      |> refute_has("button", text: "Retry all")
    end
  end

  describe "a container model" do
    @web %{namespace: "container", vendor: "ghcr.io", model: "nerves-hub/nerves-hub"}

    setup %{device: device} do
      sync(device, [web(%{"image" => "ghcr.io/nerves-hub/nerves-hub:2.6.0", "image_id" => digest("2.6.0")})])
      :ok
    end

    defp web(versions) do
      %{
        "namespace" => "container",
        "vendor" => "ghcr.io",
        "model" => "nerves-hub/nerves-hub",
        "serial" => "web",
        "versions" => versions
      }
    end

    defp digest(data), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, data), case: :lower)

    defp container_path(org, product) do
      "/org/#{org.name}/#{product.name}/components/container/ghcr.io/" <>
        URI.encode(@web.model, &URI.char_unreserved?/1)
    end

    # A registry answering for `tag`: an index of amd64 and arm64 manifests.
    defp stub_registry(tag \\ "2.6.1") do
      config = Jason.encode!(%{"os" => "linux", "architecture" => "amd64"})

      manifest =
        Jason.encode!(%{
          "mediaType" => "application/vnd.oci.image.manifest.v1+json",
          "config" => %{"digest" => digest(config), "size" => byte_size(config)},
          "layers" => [%{"digest" => digest("layer"), "size" => 2_400_000}]
        })

      index =
        Jason.encode!(%{
          "mediaType" => "application/vnd.oci.image.index.v1+json",
          "manifests" =>
            for architecture <- ["amd64", "arm64"] do
              %{
                "mediaType" => "application/vnd.oci.image.manifest.v1+json",
                "digest" => digest(manifest),
                "platform" => %{"os" => "linux", "architecture" => architecture}
              }
            end
        })

      Req.Test.stub(ImageRegistry, fn conn ->
        case conn.request_path do
          "/v2/nerves-hub/nerves-hub/manifests/" <> wanted when wanted == tag ->
            conn
            |> Plug.Conn.put_resp_content_type("application/vnd.oci.image.index.v1+json", nil)
            |> Plug.Conn.send_resp(200, index)

          "/v2/nerves-hub/nerves-hub/manifests/sha256:" <> _digest ->
            conn
            |> Plug.Conn.put_resp_content_type("application/vnd.oci.image.manifest.v1+json", nil)
            |> Plug.Conn.send_resp(200, manifest)

          _other ->
            Plug.Conn.send_resp(conn, 404, "")
        end
      end)

      digest(index)
    end

    test "lists what its containers run that nobody added", %{conn: conn, org: org, product: product} do
      conn
      |> visit(container_path(org, product))
      |> assert_has("h1, nav", text: "ghcr.io nerves-hub/nerves-hub")
      |> assert_has("a", text: "Add version")
      |> assert_has("#model-versions", text: "1 running · 0 added")
      |> assert_has("#model-versions", text: "ghcr.io/nerves-hub/nerves-hub:2.6.0")
      |> assert_has("#model-versions", text: "Not added")
    end

    test "counts its images only once the page connects", %{conn: conn, org: org, product: product} do
      html = conn |> get(container_path(org, product)) |> html_response(200)

      assert html =~ ~s(id="model-working")
      refute html =~ ~s(id="model-versions")
    end

    test "adds an image from its registry by tag", %{conn: conn, org: org, product: product, user: user} do
      index = stub_registry()

      {archive, _digests} = Files.image_archive()
      path = Files.write!("web-2.6.0.tar.gz", archive)
      {:ok, info} = ComponentArtifacts.inspect_file(path, "web-2.6.0.tar.gz")
      {:ok, older} = ComponentArtifacts.create(product, user, @web, info, path, %{"label" => "2.6.0"})

      conn
      |> visit(container_path(org, product) <> "?upload=version")
      |> assert_has("#component-artifact-source-registry[aria-pressed=true]")
      |> fill_in("Image reference", with: "2.6.1")
      |> assert_has("#component-artifact-image", text: "linux/amd64, linux/arm64", timeout: 1_000)
      |> assert_has("#component-artifact-image", text: "The architecture this model's devices run")
      |> assert_has("input[name='image[label]'][value='2.6.1']")
      |> click_button("#component-artifact-image-form button[type=submit]", "Add version")
      |> assert_has("#model-versions", text: "1 running · 2 added")
      |> assert_has("#model-versions > div:nth-of-type(3)", text: "pulled from ghcr.io")
      |> assert_has("#model-versions > div:nth-of-type(3)", text: "Newest")
      |> assert_has("#model-versions > div:nth-of-type(4)", text: "web-2.6.0.tar.gz")
      |> refute_has("#artifact-#{older.uuid}", text: "Newest")

      assert %{format: :image_reference, key: "image_digest", version: ^index, label: "2.6.1"} =
               product |> ComponentArtifacts.list_for_model(@web) |> Enum.find(&(&1.format == :image_reference))
    end

    test "doesn't suggest a tag too long to be a label", %{conn: conn, org: org, product: product} do
      tag = String.duplicate("a", 65)
      stub_registry(tag)

      conn
      |> visit(container_path(org, product) <> "?upload=version")
      |> fill_in("Image reference", with: tag)
      |> assert_has("#component-artifact-image", text: "linux/amd64, linux/arm64", timeout: 1_000)
      |> assert_has("input[name='image[label]']")
      |> refute_has("input[name='image[label]'][value='#{tag}']")
    end

    test "stops looking images up for a member who has looked up too many", context do
      %{conn: conn, org: org, product: product, user: user} = context
      stub_registry()
      for _ <- 1..30, do: Attack.image_lookup_throttle(user.id)

      conn
      |> visit(container_path(org, product) <> "?upload=version")
      |> fill_in("Image reference", with: "2.6.1")
      |> assert_has("#component-artifact-lookup-error", text: "Too many lookups.")
      |> refute_has("#component-artifact-looking-up")
      |> refute_has("#component-artifact-image")
    end

    test "doesn't count a reference that isn't the model's image as a lookup", context do
      %{conn: conn, org: org, product: product, user: user} = context
      stub_registry()
      for _ <- 1..29, do: Attack.image_lookup_throttle(user.id)

      conn
      |> visit(container_path(org, product) <> "?upload=version")
      |> fill_in("Image reference", with: "ghcr.io/nerves-hub/other:1")
      |> assert_has("#component-artifact-lookup-error", text: "ghcr.io/nerves-hub/other", timeout: 1_000)
      |> fill_in("Image reference", with: "ghcr.io/")
      |> assert_has("#component-artifact-lookup-error", text: "That isn't an image reference", timeout: 1_000)
      |> fill_in("Image reference", with: "2.6.1")
      |> assert_has("#component-artifact-image", text: "linux/amd64, linux/arm64", timeout: 1_000)
    end

    test "says when a reference isn't the model's image", %{conn: conn, org: org, product: product} do
      conn
      |> visit(container_path(org, product) <> "?upload=version")
      |> fill_in("Image reference", with: "ghcr.io/nerves-hub/other:1")
      |> assert_has("#component-artifact-lookup-error", text: "ghcr.io/nerves-hub/other", timeout: 1_000)
      |> assert_has("#component-artifact-image-form button[type=submit][disabled]")
    end

    test "looks a reference up again once its lookup failed", %{conn: conn, org: org, product: product} do
      test_pid = self()

      Req.Test.stub(ImageRegistry, fn conn ->
        send(test_pid, :looked_up)
        Plug.Conn.send_resp(conn, 404, "")
      end)

      session =
        conn
        |> visit(container_path(org, product) <> "?upload=version")
        |> fill_in("Image reference", with: "2.6.1")
        |> assert_has("#component-artifact-lookup-error", timeout: 1_000)

      assert flush_lookups() > 0

      fill_in(session, "Image reference", with: "2.6.1 ")
      assert_receive :looked_up, 1_000
    end

    test "cancels a lookup when the reference changes or is cleared, without an error", context do
      %{conn: conn, org: org, product: product} = context
      test_pid = self()

      Req.Test.stub(ImageRegistry, fn conn ->
        send(test_pid, {:looking_up, self()})

        receive do
          :answer -> Plug.Conn.send_resp(conn, 404, "")
        end
      end)

      session =
        conn
        |> visit(container_path(org, product) <> "?upload=version")
        |> fill_in("Image reference", with: "2.6.0")

      assert_receive {:looking_up, first}, 1_000
      first_ref = Process.monitor(first)

      session = fill_in(session, "Image reference", with: "2.6.1")
      assert_receive {:DOWN, ^first_ref, :process, _pid, {:shutdown, :cancel}}, 1_000
      assert_receive {:looking_up, second}, 1_000
      second_ref = Process.monitor(second)

      session = fill_in(session, "Image reference", with: "")
      assert_receive {:DOWN, ^second_ref, :process, _pid, {:shutdown, :cancel}}, 1_000

      refute_has(session, "#component-artifact-lookup-error")
    end

    defp flush_lookups(count \\ 0) do
      receive do
        :looked_up -> flush_lookups(count + 1)
      after
        0 -> count
      end
    end

    test "adds a private image from its index, without asking its registry", context do
      %{conn: conn, org: org, product: product} = context

      # No registry stub: anything sent to one would fail the test.
      index =
        Jason.encode!(
          %{
            "schemaVersion" => 2,
            "mediaType" => "application/vnd.oci.image.index.v1+json",
            "manifests" => [
              %{
                "mediaType" => "application/vnd.oci.image.manifest.v1+json",
                "digest" => digest("amd64"),
                "size" => 1000,
                "platform" => %{"architecture" => "amd64", "os" => "linux"}
              }
            ]
          },
          pretty: true
        )

      path = Files.write!("index.json", index)

      conn
      |> visit(container_path(org, product) <> "?upload=version")
      |> click_button("#component-artifact-source-index", "From its index")
      |> upload("Choose the index", path, exact: false)
      |> assert_has("#component-artifact-index-filename", text: "index.json")
      |> assert_has("#component-artifact-image", text: "Read from the index")
      |> assert_has("#component-artifact-image", text: "linux/amd64")
      |> fill_in("Tag or digest", with: "2.6.1", exact: false)
      |> assert_has("input[name='image[label]'][value='2.6.1']")
      |> fill_in("Tag or digest", with: "@" <> digest("another index"), exact: false)
      |> assert_has("#component-artifact-index-error", text: "doesn't match the digest you gave")
      |> fill_in("Tag or digest", with: "@" <> digest(index), exact: false)
      |> refute_has("#component-artifact-index-error")
      |> click_button("#component-artifact-index-form button[type=submit]", "Add version")
      |> assert_has("#model-versions", text: "pulled from ghcr.io")

      index_digest = digest(index)
      amd64 = digest("amd64")

      assert [%{format: :image_reference, version: ^index_digest, alternate_versions: [^amd64], label: "2.6.1"}] =
               ComponentArtifacts.list_for_model(product, @web)
    end

    test "never adds an image found one way after switching to another", context do
      %{conn: conn, org: org, product: product} = context
      stub_registry()

      index =
        Jason.encode!(%{
          "manifests" => [
            %{
              "mediaType" => "application/vnd.oci.image.manifest.v1+json",
              "digest" => digest("arm64"),
              "platform" => %{"architecture" => "arm64", "os" => "linux"}
            }
          ]
        })

      path = Files.write!("index.json", index)

      conn
      |> visit(container_path(org, product) <> "?upload=version")
      |> fill_in("Image reference", with: "2.6.1")
      |> assert_has("#component-artifact-image", text: "linux/amd64, linux/arm64", timeout: 1_000)
      # The registry's image isn't carried over to an index not yet picked.
      |> click_button("#component-artifact-source-index", "From its index")
      |> refute_has("#component-artifact-image")
      |> assert_has("#component-artifact-index-form button[type=submit][disabled]")
      |> upload("Choose the index", path, exact: false)
      |> assert_has("#component-artifact-image", text: "Read from the index")
      # Nor is the index's carried back to the registry, which looks up anew.
      |> click_button("#component-artifact-source-registry", "From its registry")
      |> refute_has("#component-artifact-image")
      |> assert_has("input#image_reference[value='']")
      # And the index picked is read again on the way back to it.
      |> click_button("#component-artifact-source-index", "From its index")
      |> assert_has("#component-artifact-image", text: "linux/arm64")
    end

    test "lets a label filled in from the tag be cleared", %{conn: conn, org: org, product: product} do
      index =
        Jason.encode!(%{
          "manifests" => [
            %{
              "mediaType" => "application/vnd.oci.image.manifest.v1+json",
              "digest" => digest("arm64"),
              "platform" => %{"architecture" => "arm64", "os" => "linux"}
            }
          ]
        })

      path = Files.write!("index.json", index)

      conn
      |> visit(container_path(org, product) <> "?upload=version")
      |> click_button("#component-artifact-source-index", "From its index")
      |> fill_in("Tag or digest", with: "2.6.1", exact: false)
      |> upload("Choose the index", path, exact: false)
      |> assert_has("input[name='image[label]'][value='2.6.1']")
      |> fill_in("Label", with: "", exact: false)
      |> fill_in("Notes", with: "For the kiosks", exact: false)
      |> refute_has("input[name='image[label]'][value='2.6.1']")
    end

    test "drops a label filled in from another image's tag, but keeps one typed", context do
      %{conn: conn, org: org, product: product} = context
      stub_registry()

      index =
        Jason.encode!(%{
          "manifests" => [
            %{
              "mediaType" => "application/vnd.oci.image.manifest.v1+json",
              "digest" => digest("arm64"),
              "platform" => %{"architecture" => "arm64", "os" => "linux"}
            }
          ]
        })

      path = Files.write!("index.json", index)

      conn
      |> visit(container_path(org, product) <> "?upload=version")
      |> fill_in("Image reference", with: "2.6.1")
      |> assert_has("input[name='image[label]'][value='2.6.1']", timeout: 1_000)
      # The index has no tag, so the registry tag's label isn't its.
      |> click_button("#component-artifact-source-index", "From its index")
      |> upload("Choose the index", path, exact: false)
      |> assert_has("#component-artifact-image", text: "Read from the index")
      |> assert_has("input[name='image[label]']")
      |> refute_has("input[name='image[label]'][value='2.6.1']")
      # A label typed is kept for whichever image is added.
      |> fill_in("Label", with: "kiosk build", exact: false)
      |> click_button("#component-artifact-source-registry", "From its registry")
      |> fill_in("Image reference", with: "2.6.1")
      |> assert_has("input[name='image[label]'][value='kiosk build']", timeout: 1_000)
    end

    test "says when the file is one platform's manifest, not the index", %{conn: conn, org: org, product: product} do
      manifest =
        Jason.encode!(%{
          "mediaType" => "application/vnd.oci.image.manifest.v1+json",
          "config" => %{"digest" => digest("config"), "size" => 10},
          "layers" => []
        })

      path = Files.write!("manifest.json", manifest)

      conn
      |> visit(container_path(org, product) <> "?upload=version")
      |> click_button("#component-artifact-source-index", "From its index")
      |> upload("Choose the index", path, exact: false)
      |> assert_has("#component-artifact-index-error", text: "one platform's manifest")
      |> assert_has("#component-artifact-index-form button[type=submit][disabled]")
    end

    test "adds an image from an uploaded archive", %{conn: conn, org: org, product: product} do
      {archive, digests} = Files.image_archive(store: :containerd)
      path = Files.write!("web-2.6.1.tar.gz", archive)

      conn
      |> visit(container_path(org, product) <> "?upload=version")
      |> click_button("#component-artifact-source-archive", "From an uploaded archive")
      |> upload("Choose a file", path, exact: false)
      |> assert_has("#component-artifact-file", text: "Image archive")
      |> assert_has("#component-artifact-image", text: "linux/arm64")
      |> assert_has("#component-artifact-image", text: "The 1 amd64 device can't run it.")
      |> click_button("#component-artifact-form button[type=submit]", "Add version")
      |> assert_has("#model-versions", text: "web-2.6.1.tar.gz")

      config_digest = digests.config_digest
      index_digest = digests.index_digest

      assert [%{format: :docker_archive, key: "image_id", version: ^config_digest, alternate_versions: [^index_digest]}] =
               ComponentArtifacts.list_for_model(product, @web)
    end

    test "says when an archive's image is already added", %{conn: conn, org: org, product: product, user: user} do
      {archive, _digests} = Files.image_archive(store: :containerd)
      path = Files.write!("web.tar.gz", archive)
      {:ok, info} = ComponentArtifacts.inspect_file(path, "web.tar.gz")
      {:ok, _artifact} = ComponentArtifacts.create(product, user, @web, info, path, %{})

      conn
      |> visit(container_path(org, product) <> "?upload=version")
      |> click_button("#component-artifact-source-archive", "From an uploaded archive")
      |> upload("Choose a file", path, exact: false)
      |> click_button("#component-artifact-form button[type=submit]", "Add version")
      |> assert_has("#component-artifact-save-error", text: "This image is already added to this model.")

      assert [_one] = ComponentArtifacts.list_for_model(product, @web)
    end

    test "counts a container reporting either digest as running a version", context do
      %{conn: conn, org: org, product: product, user: user, device: device} = context
      {archive, digests} = Files.image_archive(store: :containerd)
      path = Files.write!("web.tar.gz", archive)
      {:ok, info} = ComponentArtifacts.inspect_file(path, "web.tar.gz")
      {:ok, artifact} = ComponentArtifacts.create(product, user, @web, info, path, %{"label" => "2.6.1"})

      sync(device, [web(%{"image" => "ghcr.io/nerves-hub/nerves-hub:2.6.1", "image_id" => digests.index_digest})])

      conn
      |> visit(container_path(org, product))
      |> assert_has("#artifact-#{artifact.uuid}", text: "2.6.1")
      |> assert_has("#artifact-#{artifact.uuid}", text: "100%")
      |> refute_has("#model-versions", text: "Not added")
    end

    test "lists a container that didn't update by its tags, not its digests", context do
      %{conn: conn, org: org, product: product, user: user, firmware: firmware} = context
      {archive, _digests} = Files.image_archive()
      path = Files.write!("web.tar.gz", archive)
      {:ok, info} = ComponentArtifacts.inspect_file(path, "web.tar.gz")
      {:ok, artifact} = ComponentArtifacts.create(product, user, @web, info, path, %{"label" => "2.6.1"})

      deployment_group = context.deployment_group |> Ecto.Changeset.change(is_active: true) |> Repo.update!()
      device = Fixtures.device_fixture(org, product, firmware, %{deployment_id: deployment_group.id})
      sync(device, [web(%{"image" => "2.6.0", "image_id" => digest("2.6.0")})])

      {:ok, _} =
        deployment_group
        |> ManagedDeployments.load_current_release()
        |> ManagedDeployments.create_deployment_release(firmware, nil, user, %{}, component_artifacts: [artifact])

      fail!(device, "health check failed after 90 s", "web")

      conn
      |> visit(container_path(org, product))
      |> assert_has("#model-failures", text: device.identifier)
      |> assert_has("#model-failures", text: "#{deployment_group.name} · 2.6.0 → 2.6.1")
      |> assert_has("#model-failures", text: "Checksum mismatch: health check failed after 90 s")
      |> refute_has("#model-failures", text: "image_id")
      |> refute_has("#model-failures", text: "sha256")
    end
  end
end
