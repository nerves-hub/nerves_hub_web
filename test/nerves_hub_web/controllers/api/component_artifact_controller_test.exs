defmodule NervesHubWeb.API.ComponentArtifactControllerTest do
  use NervesHubWeb.APIConnCase, async: false

  alias NervesHub.Accounts
  alias NervesHub.AnalyticsRepo
  alias NervesHub.Fixtures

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

    test "is refused with the current release's firmware, as it was before releases carried artifacts",
         %{conn: conn} = context do
      body = %{deployment: %{"firmware" => context.next_firmware.uuid}}

      assert json_response(put(conn, group_path(context), body), 422)["errors"]["firmware"] == [
               "The current release already has this firmware, archive and components"
             ]
    end
  end
end
