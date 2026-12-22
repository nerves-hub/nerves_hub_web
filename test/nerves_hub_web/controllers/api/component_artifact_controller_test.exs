defmodule NervesHubWeb.API.ComponentArtifactControllerTest do
  use NervesHubWeb.APIConnCase, async: false

  import ExUnit.CaptureLog

  alias NervesHub.Accounts
  alias NervesHub.AnalyticsRepo
  alias NervesHub.AuditLogs
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.Fixtures
  alias NervesHub.Products.ApiKey
  alias NervesHub.Products.ApiKeys
  alias NervesHub.Support.ComponentArtifactFiles, as: Files

  @lock %{namespace: "zwave", vendor: "0129", model: "lock"}

  setup %{user: user, org: org, product: product, tmp_dir: tmp_dir} do
    AnalyticsRepo.query!("TRUNCATE TABLE device_component_history")
    on_exit(fn -> AnalyticsRepo.query!("TRUNCATE TABLE device_component_history") end)

    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.0", dir: tmp_dir})
    next_firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.1", dir: tmp_dir})
    deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user})
    device = Fixtures.device_fixture(org, product, firmware)

    Fixtures.device_components_fixture(device, [
      %{"namespace" => "zwave", "vendor" => "0129", "model" => "lock", "serial" => "a", "versions" => %{}}
    ])

    artifact =
      Fixtures.component_artifact_fixture(product, user, @lock, %{"version" => "2.2.2", "label" => "Relock fix"})

    keypad =
      Fixtures.component_artifact_fixture(product, user, @lock, %{"key" => "keypad_config", "version" => "8"})

    %{
      deployment_group: deployment_group,
      next_firmware: next_firmware,
      artifact: artifact,
      keypad: keypad
    }
  end

  defp artifacts_path(%{org: org, product: product}),
    do: "/api/orgs/#{org.name}/products/#{product.name}/component_artifacts"

  defp releases_path(%{org: org, product: product, deployment_group: deployment_group}),
    do: "/api/orgs/#{org.name}/products/#{product.name}/deployments/#{deployment_group.name}/releases"

  describe "index" do
    test "lists the product's artifacts by model and key", %{conn: conn} = context do
      assert [firmware, keypad] = json_response(get(conn, artifacts_path(context)), 200)["data"]

      assert %{
               "uuid" => uuid,
               "namespace" => "zwave",
               "vendor" => "0129",
               "model" => "lock",
               "key" => "firmware",
               "version" => "2.2.2",
               "label" => "Relock fix",
               "notes" => nil,
               "format" => "binary",
               "filename" => "artifact.bin",
               "size" => _,
               "sha256" => _,
               "inserted_at" => _
             } = firmware

      assert uuid == context.artifact.uuid
      assert %{"key" => "keypad_config", "version" => "8"} = keypad
    end

    test "is open to a member who can only view", %{conn2: conn2, user2: user2, org: org} = context do
      {:ok, _} = Accounts.add_org_user(org, user2, %{role: :view})

      assert [_, _] = json_response(get(conn2, artifacts_path(context)), 200)["data"]
    end
  end

  describe "create, from a file" do
    setup %{product: product, org: org, user: user, tmp_dir: tmp_dir} do
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.2", dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      Fixtures.device_components_fixture(device, [
        %{"namespace" => "mcu", "vendor" => "raspberrypi", "model" => "rp2350", "serial" => "a"},
        %{"namespace" => "zigbee", "vendor" => "1286", "model" => "SNZB-02D", "serial" => "b"},
        %{"namespace" => "container", "vendor" => "ghcr.io", "model" => "nerves-hub/nerves-hub", "serial" => "c"}
      ])

      :ok
    end

    @mcu %{"namespace" => "mcu", "vendor" => "raspberrypi", "model" => "rp2350"}
    @probe %{"namespace" => "zigbee", "vendor" => "1286", "model" => "SNZB-02D"}
    @web %{"namespace" => "container", "vendor" => "ghcr.io", "model" => "nerves-hub/nerves-hub"}

    defp upload(name, contents), do: %Plug.Upload{path: Files.write!(name, contents), filename: name}

    defp body(model, name, contents, params \\ %{}),
      do: model |> Map.merge(params) |> Map.put("file", upload(name, contents))

    test "stores a UF2 file as the version given", %{conn: conn, user: user} = context do
      contents = Files.uf2(family: 0xE48BFF59)
      params = %{"version" => " 1.5.0 ", "key" => "bootloader", "label" => "Spring", "notes" => "why"}

      assert %{
               "uuid" => uuid,
               "namespace" => "mcu",
               "model" => "rp2350",
               "key" => "bootloader",
               "version" => "1.5.0",
               "label" => "Spring",
               "notes" => "why",
               "format" => "uf2",
               "filename" => "power.uf2",
               "reference" => nil,
               "size" => size,
               "sha256" => sha256
             } =
               json_response(post(conn, artifacts_path(context), body(@mcu, "power.uf2", contents, params)), 201)[
                 "data"
               ]

      assert size == byte_size(contents)
      assert sha256 == Base.encode16(:crypto.hash(:sha256, contents), case: :lower)

      artifact = NervesHub.Repo.get_by!(ComponentArtifact, uuid: uuid)
      assert artifact.uploaded_by_id == user.id
      assert File.read!(Path.join(System.tmp_dir(), artifact.storage_key)) == contents

      assert %{"errors" => %{"version" => ["is already uploaded"]}} =
               json_response(post(conn, artifacts_path(context), body(@mcu, "power.uf2", contents, params)), 422)
    end

    test "reads a Zigbee OTA file's version from its header, unless one is given", %{conn: conn} = context do
      ota = Files.zigbee_ota()

      assert %{"key" => "firmware", "version" => "0x00001006", "format" => "zigbee_ota", "label" => nil} =
               json_response(post(conn, artifacts_path(context), body(@probe, "a.ota", ota)), 201)["data"]

      params = %{"version" => "1.0.6", "key" => "ignored"}

      assert %{"key" => "firmware", "version" => "1.0.6"} =
               json_response(post(conn, artifacts_path(context), body(@probe, "a.ota", ota, params)), 201)["data"]
    end

    test "always uses an image archive's own digest", %{conn: conn} = context do
      {archive, %{config_digest: digest}} = Files.image_archive()

      assert %{"key" => "image_id", "version" => ^digest, "label" => "2.6.1", "format" => "docker_archive"} =
               json_response(
                 post(conn, artifacts_path(context), body(@web, "web.tar.gz", archive, %{"version" => "9"})),
                 201
               )["data"]
    end

    test "needs a version for any other file, rather than guess it from its name", %{conn: conn} = context do
      for name <- ["power-1.5.1.bin", "power-1.5.1.uf2"] do
        contents = if String.ends_with?(name, "uf2"), do: Files.uf2(), else: "firmware"

        assert %{"errors" => %{"version" => ["can't be blank"]}} =
                 json_response(post(conn, artifacts_path(context), body(@mcu, name, contents)), 422)
      end

      assert %{"key" => "firmware", "version" => "1.5.1", "format" => "binary"} =
               json_response(
                 post(conn, artifacts_path(context), body(@mcu, "power.bin", "firmware", %{"version" => "1.5.1"})),
                 201
               )["data"]
    end

    test "refuses what it can't store", %{conn: conn} = context do
      refused = fn body -> json_response(post(conn, artifacts_path(context), body), 422)["errors"]["detail"] end
      versioned = %{"version" => "1"}

      assert refused.(@mcu) =~ "Send the file"
      assert refused.(Map.put(@mcu, "file", "text")) =~ "Send the file"
      assert refused.(body(Map.delete(@mcu, "model"), "a.bin", "x", versioned)) =~ "Send the file"
      assert refused.(body(%{@mcu | "vendor" => ["raspberrypi"]}, "a.bin", "x", versioned)) =~ "Send the file"

      assert refused.(body(@mcu, "a.bin", "", versioned)) =~ "is empty"
      assert refused.(body(@mcu, "a.uf2", binary_part(Files.uf2(), 0, 600), versioned)) =~ "cut short"
      assert refused.(body(@probe, "a.ota", Files.zigbee_ota(total_size: 9))) =~ "different size"
      {archive, _digests} = Files.image_archive(compressed: false)
      assert refused.(body(@web, "a.tar", archive)) =~ "isn't gzipped"

      assert refused.(body(@mcu, "a.ota", Files.zigbee_ota())) =~ "for a Zigbee model"
      assert refused.(body(@probe, "a.ota", Files.zigbee_ota(manufacturer_code: 0x1234))) =~ "manufacturer 1234"
      assert refused.(body(@probe, "a.bin", "x", versioned)) =~ "Zigbee OTA files"
      assert refused.(body(@web, "a.bin", "x", versioned)) =~ "updated with an image"
      assert refused.(body(@mcu, "a.uf2", Files.uf2(family: 0xE48BFF56), versioned)) =~ "which the model isn't"

      assert refused.(body(%{@mcu | "model" => "nobody"}, "a.bin", "x", versioned)) =~ "No device"
      assert refused.(body(%{@mcu | "model" => "rp\0"}, "a.bin", "x", versioned)) =~ "No device"
    end

    test "says no more than that it failed when the file can't be stored", %{conn: conn} = context do
      uploads = Application.fetch_env!(:nerves_hub, NervesHub.Uploads.File)
      on_exit(fn -> Application.put_env(:nerves_hub, NervesHub.Uploads.File, uploads) end)
      # A file where the store expects a directory.
      blocked = Files.write!("blocked", "")
      Application.put_env(:nerves_hub, NervesHub.Uploads.File, Keyword.put(uploads, :local_path, blocked))

      log =
        capture_log(fn ->
          conn = post(conn, artifacts_path(context), body(@mcu, "a.bin", "x", %{"version" => "1"}))
          assert json_response(conn, 500)["errors"]["detail"] =~ "unexpected error"
        end)

      assert log =~ "could not store an uploaded component artifact"
      refute NervesHub.Repo.get_by(ComponentArtifact, model: "rp2350")
    end

    # The parser limits every route it isn't told about to 1 MB.
    test "takes a file as large as an archive may be", %{conn: conn} = context do
      uploads = Application.get_env(:nerves_hub, NervesHub.Uploads)
      on_exit(fn -> Application.put_env(:nerves_hub, NervesHub.Uploads, uploads) end)
      Application.put_env(:nerves_hub, NervesHub.Uploads, Keyword.put(uploads, :max_size, 3_000_000))

      multipart = fn bytes ->
        fields =
          for {name, value} <- Map.put(@mcu, "version", "#{bytes}"),
              do: "--b\r\ncontent-disposition: form-data; name=\"#{name}\"\r\n\r\n#{value}\r\n"

        file = ~s(--b\r\ncontent-disposition: form-data; name="file"; filename="a.bin"\r\n\r\n)
        body = IO.iodata_to_binary([fields, file, String.duplicate("x", bytes), "\r\n--b--\r\n"])

        conn
        |> put_req_header("content-type", "multipart/form-data; boundary=b")
        |> post(artifacts_path(context), body)
      end

      assert json_response(multipart.(2_000_000), 201)["data"]["size"] == 2_000_000
      assert_error_sent(413, fn -> multipart.(3_100_000) end)
    end

    test "records no uploader when a product API key uploads it", %{user: user, product: product} = context do
      {:ok, _api_key, token} = ApiKeys.create(product, user, %{"name" => "ci", "role" => "manage"})

      conn =
        build_conn()
        |> put_req_header("accept", "application/json")
        |> put_req_header("authorization", "Bearer #{token}")

      assert %{"uuid" => uuid} =
               json_response(post(conn, artifacts_path(context), body(@probe, "a.ota", Files.zigbee_ota())), 201)[
                 "data"
               ]

      assert %ComponentArtifact{uploaded_by_id: nil} = NervesHub.Repo.get_by!(ComponentArtifact, uuid: uuid)
      assert [%AuditLog{actor_type: ApiKey, description: description} | _] = AuditLogs.logs_for(product)
      assert description =~ "API key ci uploaded"
    end

    test "is refused to a member who can only view", %{conn2: conn2, user2: user2, org: org} = context do
      {:ok, _} = Accounts.add_org_user(org, user2, %{role: :view})

      assert_error_sent(401, fn ->
        post(conn2, artifacts_path(context), body(@probe, "a.ota", Files.zigbee_ota()))
      end)

      refute NervesHub.Repo.get_by(ComponentArtifact, model: "SNZB-02D")
    end
  end

  defp images_path(context), do: artifacts_path(context) <> "/images"

  describe "create_image, from an image's index" do
    setup %{product: product, org: org, user: user, tmp_dir: tmp_dir} do
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.2", dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      Fixtures.device_components_fixture(device, [
        %{"namespace" => "container", "vendor" => "docker.io", "model" => "acme/web", "serial" => "web"}
      ])

      arm64 = "sha256:" <> String.duplicate("a", 64)

      index =
        Jason.encode!(%{
          "schemaVersion" => 2,
          "mediaType" => "application/vnd.oci.image.index.v1+json",
          "manifests" => [
            %{
              "mediaType" => "application/vnd.oci.image.manifest.v1+json",
              "digest" => arm64,
              "size" => 1000,
              "platform" => %{"architecture" => "arm64", "os" => "linux"}
            }
          ]
        })

      digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, index), case: :lower)

      %{index: index, digest: digest, arm64: arm64}
    end

    test "adds it as a version of image_digest", %{conn: conn, index: index, digest: digest, arm64: arm64} = context do
      body = %{
        "vendor" => "docker.io",
        "model" => "acme/web",
        "index" => index,
        "reference" => "1.4.0",
        "label" => "1.4.0"
      }

      assert %{
               "namespace" => "container",
               "key" => "image_digest",
               "version" => ^digest,
               "alternate_versions" => [^arm64],
               "format" => "image_reference",
               "reference" => reference,
               "label" => "1.4.0",
               "filename" => nil
             } = json_response(post(conn, images_path(context), body), 201)["data"]

      assert reference == "docker.io/acme/web@" <> digest

      assert %{"errors" => %{"version" => ["is already added"]}} =
               json_response(post(conn, images_path(context), body), 422)
    end

    test "labels it with the tag unless a label is given", %{conn: conn, index: index} = context do
      body = %{
        "vendor" => "docker.io",
        "model" => "acme/web",
        "index" => index,
        "reference" => "docker.io/acme/web:1.4.0"
      }

      assert %{"label" => "1.4.0"} = json_response(post(conn, images_path(context), body), 201)["data"]
    end

    test "takes a whole reference pinned at the index's digest",
         %{conn: conn, index: index, digest: digest} = context do
      body = %{
        "vendor" => "docker.io",
        "model" => "acme/web",
        "index" => index,
        "reference" => "docker.io/acme/web@" <> digest
      }

      assert %{"version" => ^digest, "label" => nil} =
               json_response(post(conn, images_path(context), body), 201)["data"]
    end

    test "records no uploader when a product API key adds it, and audits the key",
         %{user: user, product: product, index: index} = context do
      {:ok, api_key, token} = ApiKeys.create(product, user, %{"name" => "ci", "role" => "manage"})

      conn =
        build_conn()
        |> put_req_header("accept", "application/json")
        |> put_req_header("authorization", "Bearer #{token}")

      body = %{"vendor" => "docker.io", "model" => "acme/web", "index" => index}
      assert %{"uuid" => uuid} = json_response(post(conn, images_path(context), body), 201)["data"]

      assert %ComponentArtifact{uploaded_by_id: nil} = NervesHub.Repo.get_by!(ComponentArtifact, uuid: uuid)

      assert [%AuditLog{actor_type: ApiKey, actor_id: actor_id, description: description} | _] =
               AuditLogs.logs_for(product)

      assert actor_id == api_key.id
      assert description =~ "API key ci added image docker.io/acme/web@#{context.digest} (#{uuid})"
    end

    test "refuses what it can't add", %{conn: conn, index: index} = context do
      post_index = fn body ->
        body = Map.merge(%{"vendor" => "docker.io", "model" => "acme/web", "index" => index}, body)
        json_response(post(conn, images_path(context), body), 422)["errors"]["detail"]
      end

      assert post_index.(%{"reference" => "@sha256:" <> String.duplicate("0", 64)}) =~ "doesn't match the digest"

      assert post_index.(%{"index" => index <> "\n", "reference" => "@" <> context.digest}) =~
               "doesn't match the digest"

      assert post_index.(%{"reference" => "docker.io/acme/other:1"}) =~ "isn't this model's image"
      assert post_index.(%{"index" => Jason.decode!(index)}) =~ "as a string"
      assert post_index.(%{"model" => "acme/nobody"}) =~ "No device"

      assert post_index.(%{
               "index" => ~s({"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{},"layers":[]})
             }) =~
               "one platform's manifest"

      assert post_index.(%{"index" => "{}"}) =~ "isn't one"
      assert post_index.(%{"reference" => 5}) =~ "as a string"
      assert post_index.(%{"reference" => ["1.0"]}) =~ "as a string"

      attestations_only =
        Jason.encode!(%{
          "manifests" => [
            %{
              "mediaType" => "application/vnd.oci.image.manifest.v1+json",
              "digest" => "sha256:" <> String.duplicate("b", 64),
              "platform" => %{"architecture" => "unknown", "os" => "unknown"}
            }
          ]
        })

      assert post_index.(%{"index" => attestations_only}) =~ "isn't one"
      # A valid index, padded past the limit, so only the limit can refuse it.
      assert post_index.(%{"index" => index <> String.duplicate(" ", 4_194_305)}) =~ "isn't one"
    end

    test "is refused to a member who can only view", %{conn2: conn2, user2: user2, org: org, index: index} = context do
      {:ok, _} = Accounts.add_org_user(org, user2, %{role: :view})
      body = %{"vendor" => "docker.io", "model" => "acme/web", "index" => index}

      assert_error_sent(401, fn -> post(conn2, images_path(context), body) end)
      |> assert_authorization_error(401)
    end
  end

  describe "a release carrying artifacts" do
    test "is made from their UUIDs, and shows them", %{conn: conn} = context do
      body = %{
        "firmware" => context.next_firmware.uuid,
        "component_artifacts" => [context.artifact.uuid, context.keypad.uuid]
      }

      assert %{"component_artifacts" => carried} = json_response(post(conn, releases_path(context), body), 201)["data"]

      assert carried |> Enum.map(&{&1["key"], &1["version"], &1["uuid"]}) |> Enum.sort() == [
               {"firmware", "2.2.2", context.artifact.uuid},
               {"keypad_config", "8", context.keypad.uuid}
             ]

      assert [%{"number" => 2, "component_artifacts" => [_, _]}, %{"component_artifacts" => []}] =
               json_response(get(conn, releases_path(context)), 200)["data"]
    end

    test "is refused for an artifact the product doesn't have", %{conn: conn} = context do
      body = %{"firmware" => context.next_firmware.uuid, "component_artifacts" => [Ecto.UUID.generate()]}

      assert %{"errors" => %{"component_artifacts" => ["does not exist"]}} =
               json_response(post(conn, releases_path(context), body), 422)
    end

    test "is refused when the artifacts aren't a list", %{conn: conn} = context do
      body = %{"firmware" => context.next_firmware.uuid, "component_artifacts" => context.artifact.uuid}

      assert %{"errors" => %{"component_artifacts" => ["must be a list of UUIDs"]}} =
               json_response(post(conn, releases_path(context), body), 422)
    end

    test "is refused with two versions of one key", %{conn: conn, user: user, product: product} = context do
      older = Fixtures.component_artifact_fixture(product, user, @lock, %{"version" => "2.2.1"})

      body = %{
        "firmware" => context.next_firmware.uuid,
        "component_artifacts" => [context.artifact.uuid, older.uuid]
      }

      assert %{"errors" => %{"component_artifacts" => ["can only carry one version of each key of a model"]}} =
               json_response(post(conn, releases_path(context), body), 422)
    end
  end

  describe "a release made by updating the deployment group" do
    setup %{conn: conn} = context do
      body = %{"firmware" => context.next_firmware.uuid, "component_artifacts" => [context.artifact.uuid]}
      assert json_response(post(conn, releases_path(context), body), 201)
      :ok
    end

    defp group_path(%{org: org, product: product, deployment_group: deployment_group}),
      do: "/api/orgs/#{org.name}/products/#{product.name}/deployments/#{deployment_group.name}"

    test "keeps carrying the current release's artifacts, which it can't name",
         %{conn: conn, org: org, user: user, product: product, tmp_dir: tmp_dir} = context do
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.2", dir: tmp_dir})

      assert json_response(put(conn, group_path(context), deployment: %{"firmware" => firmware.uuid}), 200)

      assert [%{"number" => 3, "component_artifacts" => [carried]} | _] =
               json_response(get(conn, releases_path(context)), 200)["data"]

      assert carried["uuid"] == context.artifact.uuid
    end

    test "is refused when the current release has the same firmware and carries the same artifacts",
         %{conn: conn} = context do
      body = %{deployment: %{"firmware" => context.next_firmware.uuid}}

      assert json_response(put(conn, group_path(context), body), 422)["errors"]["firmware"] == [
               "The current release already has this firmware, archive and components"
             ]
    end
  end
end
