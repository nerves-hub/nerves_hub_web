defmodule NervesHubWeb.API.ComponentArtifactControllerTest do
  use NervesHubWeb.APIConnCase, async: false

  alias NervesHub.Accounts
  alias NervesHub.AnalyticsRepo
  alias NervesHub.AuditLogs
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.Fixtures
  alias NervesHub.Products.ApiKey
  alias NervesHub.Products.ApiKeys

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
