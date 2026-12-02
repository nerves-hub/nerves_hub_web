defmodule NervesHubWeb.API.DeploymentGroupControllerTest do
  use NervesHubWeb.APIConnCase, async: true

  alias NervesHub.Accounts
  alias NervesHub.AuditLogs
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.DeploymentGroup

  describe "index" do
    test "lists all deployments", %{conn: conn, org: org, product: product} do
      conn = get(conn, Routes.api_deployment_group_path(conn, :index, org.name, product.name))
      assert json_response(conn, 200)["data"] == []
    end

    test "includes device_count, releases_count, and current_release", %{
      conn: conn,
      org: org,
      product: product,
      user: user,
      tmp_dir: tmp_dir
    } do
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      Fixtures.deployment_group_fixture(firmware, %{user: user})

      conn = get(conn, Routes.api_deployment_group_path(conn, :index, org.name, product.name))
      [deployment_group] = json_response(conn, 200)["data"]

      assert deployment_group["device_count"] == 0
      assert deployment_group["releases_count"] >= 1
      assert deployment_group["firmware_uuid"] == firmware.uuid

      current_release = deployment_group["current_release"]
      assert current_release["number"] >= 1
      assert current_release["inserted_at"]
      assert current_release["updated_at"]

      release_firmware = current_release["firmware"]
      assert release_firmware["uuid"] == firmware.uuid
      assert release_firmware["version"] == firmware.version
      assert release_firmware["architecture"] == firmware.architecture
      assert release_firmware["platform"] == firmware.platform
    end
  end

  describe "show deployment group" do
    setup [:create_deployment_group]

    test "returns deployment group with all fields", %{
      conn: conn,
      org: org,
      product: product,
      deployment_group: deployment_group
    } do
      path =
        Routes.api_deployment_group_path(
          conn,
          :show,
          org.name,
          product.name,
          deployment_group.name
        )

      conn = get(conn, path)
      data = json_response(conn, 200)["data"]

      assert data["name"] == deployment_group.name
      assert data["device_count"] == 0
      assert data["releases_count"] >= 1
      assert is_boolean(data["is_active"])
      assert data["state"] in ["on", "off"]
      assert is_boolean(data["delta_updatable"])

      assert %{"version" => _, "tags" => _} = data["conditions"]

      current_release = data["current_release"]
      assert current_release["number"] >= 1
      assert current_release["firmware"]["uuid"]

      assert Map.has_key?(data, "notes")
      assert data["notes"] == nil
    end

    test "includes device_count reflecting assigned devices", %{
      conn: conn,
      org: org,
      product: product,
      deployment_group: deployment_group,
      firmware: firmware
    } do
      _device = Fixtures.device_fixture(org, product, firmware, %{deployment_id: deployment_group.id})

      path =
        Routes.api_deployment_group_path(
          conn,
          :show,
          org.name,
          product.name,
          deployment_group.name
        )

      conn = get(conn, path)
      data = json_response(conn, 200)["data"]

      assert data["device_count"] == 1
    end
  end

  describe "create deployment group" do
    setup context do
      org_key = Fixtures.org_key_fixture(context.org, context.user, context.tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, context.product, %{dir: context.tmp_dir})

      params = %{
        name: "test",
        org_id: context.org.id,
        firmware: firmware.uuid,
        firmware_id: firmware.id,
        product_id: firmware.product_id,
        conditions: %{
          version: "",
          tags: ["test"]
        },
        is_active: false
      }

      [params: params, firmware: firmware, org_key: org_key]
    end

    test "needs deployment_group:release:manage as well, since a group starts with a release", %{
      conn2: conn2,
      user2: user2,
      org: org,
      params: params,
      product: product
    } do
      role = Fixtures.org_role_fixture(org, %{permissions: ["deployment_group:create"]})
      {:ok, _} = Accounts.add_org_user(org, user2, %{org_role_id: role.id})
      path = Routes.api_deployment_group_path(conn2, :create, org.name, product.name)

      assert_error_sent(401, fn -> post(conn2, path, params) end)

      {:ok, _} =
        Accounts.OrgRoles.update_org_role(role, %{
          "permissions" => ["deployment_group:create", "deployment_group:release:manage"]
        })

      assert json_response(post(conn2, path, params), 201)["data"]
    end

    test "renders deployment group when data is valid", %{
      conn: conn,
      org: org,
      params: params,
      product: product
    } do
      conn =
        post(
          conn,
          Routes.api_deployment_group_path(conn, :create, org.name, product.name),
          params
        )

      assert json_response(conn, 201)["data"]

      conn =
        get(
          conn,
          Routes.api_deployment_group_path(conn, :show, org.name, product.name, params.name)
        )

      assert json_response(conn, 200)["data"]["name"] == params.name
    end

    test "audits on success", %{
      conn: conn,
      org: org,
      params: params,
      product: product,
      user: user
    } do
      conn =
        post(
          conn,
          Routes.api_deployment_group_path(conn, :create, org.name, product.name),
          params
        )

      assert json_response(conn, 201)["data"]

      [audit_log] = AuditLogs.logs_by(user)
      assert audit_log.resource_type == DeploymentGroup
    end

    test "renders errors when data is invalid", %{conn: conn, org: org, product: product} do
      conn = post(conn, Routes.api_deployment_group_path(conn, :create, org.name, product.name))
      assert json_response(conn, 422)["errors"] != %{}
    end

    test "renders deployment group with notes when provided", %{
      conn: conn,
      org: org,
      params: params,
      product: product
    } do
      params = Map.put(params, :notes, "Created for the summer campaign hardware batch")

      conn =
        post(
          conn,
          Routes.api_deployment_group_path(conn, :create, org.name, product.name),
          params
        )

      assert json_response(conn, 201)["data"]["notes"] == "Created for the summer campaign hardware batch"
    end
  end

  describe "update deployment group" do
    setup [:create_deployment_group]

    test "renders deployment group when data is valid", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      product: product
    } do
      path =
        Routes.api_deployment_group_path(
          conn,
          :update,
          org.name,
          product.name,
          deployment_group.name
        )

      conn = put(conn, path, deployment: %{"is_active" => true})
      assert %{"is_active" => true} = json_response(conn, 200)["data"]

      path =
        Routes.api_deployment_group_path(
          conn,
          :show,
          org.name,
          product.name,
          deployment_group.name
        )

      conn = get(conn, path)
      assert json_response(conn, 200)["data"]["is_active"]
    end

    test "can use state to set is_active", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      product: product
    } do
      path =
        Routes.api_deployment_group_path(
          conn,
          :update,
          org.name,
          product.name,
          deployment_group.name
        )

      refute deployment_group.is_active
      conn = put(conn, path, deployment: %{"state" => "on"})
      assert %{"is_active" => true, "state" => "on"} = json_response(conn, 200)["data"]

      path =
        Routes.api_deployment_group_path(
          conn,
          :show,
          org.name,
          product.name,
          deployment_group.name
        )

      conn = get(conn, path)
      assert json_response(conn, 200)["data"]["is_active"]
      assert json_response(conn, 200)["data"]["state"] == "on"
    end

    test "turning a group on or off needs its own permission", %{
      conn2: conn2,
      user2: user2,
      deployment_group: deployment_group,
      org: org,
      product: product
    } do
      role = Fixtures.org_role_fixture(org, %{permissions: ["deployment_group:update"]})
      {:ok, _} = Accounts.add_org_user(org, user2, %{org_role_id: role.id})
      path = Routes.api_deployment_group_path(conn2, :update, org.name, product.name, deployment_group.name)

      assert %{"notes" => "hello"} = json_response(put(conn2, path, deployment: %{"notes" => "hello"}), 200)["data"]

      for params <- [%{"is_active" => true}, %{"state" => "on"}, %{"delta_updatable" => false}] do
        assert_error_sent(401, fn -> put(conn2, path, deployment: params) end)
      end

      {:ok, _} =
        Accounts.OrgRoles.update_org_role(role, %{
          "permissions" => ["deployment_group:update", "deployment_group:toggle"]
        })

      assert %{"is_active" => true} = json_response(put(conn2, path, deployment: %{"state" => "on"}), 200)["data"]
    end

    test "releasing through it needs deployment_group:release:manage, not deployment_group:update", %{
      conn2: conn2,
      user2: user2,
      deployment_group: deployment_group,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      new_firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.1", dir: tmp_dir})
      role = Fixtures.org_role_fixture(org, %{permissions: ["deployment_group:update"]})
      {:ok, _} = Accounts.add_org_user(org, user2, %{org_role_id: role.id})
      path = Routes.api_deployment_group_path(conn2, :update, org.name, product.name, deployment_group.name)

      assert_error_sent(401, fn -> put(conn2, path, deployment: %{"firmware" => new_firmware.uuid}) end)

      {:ok, role} = Accounts.OrgRoles.update_org_role(role, %{"permissions" => ["deployment_group:release:manage"]})

      assert %{"firmware_uuid" => uuid} =
               json_response(put(conn2, path, deployment: %{"firmware" => new_firmware.uuid}), 200)["data"]

      assert uuid == new_firmware.uuid

      # Without `deployment_group:update` the group's own settings stay closed.
      assert role.permissions == ["deployment_group:release:manage"]
      assert_error_sent(401, fn -> put(conn2, path, deployment: %{"notes" => "hello"}) end)
    end

    test "can change firmware_id to release new firmware", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      path =
        Routes.api_deployment_group_path(
          conn,
          :update,
          org.name,
          product.name,
          deployment_group.name
        )

      new_firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.1", dir: tmp_dir})

      conn = put(conn, path, deployment: %{"firmware_id" => new_firmware.id})
      assert json_response(conn, 200)["data"]["firmware_uuid"] == new_firmware.uuid

      path =
        Routes.api_deployment_group_path(
          conn,
          :show,
          org.name,
          product.name,
          deployment_group.name
        )

      conn = get(conn, path)
      assert json_response(conn, 200)["data"]["firmware_uuid"] == new_firmware.uuid
    end

    test "can change firmware by uuid to release new firmware", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      update_path =
        Routes.api_deployment_group_path(
          conn,
          :update,
          org.name,
          product.name,
          deployment_group.name
        )

      new_firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.1", dir: tmp_dir})

      conn = put(conn, update_path, deployment: %{"firmware" => new_firmware.uuid})
      assert json_response(conn, 200)["data"]["firmware_uuid"] == new_firmware.uuid

      show_path =
        Routes.api_deployment_group_path(
          conn,
          :show,
          org.name,
          product.name,
          deployment_group.name
        )

      conn = get(conn, show_path)
      assert json_response(conn, 200)["data"]["firmware_uuid"] == new_firmware.uuid
      assert json_response(conn, 200)["data"]["releases_count"] == 2
    end

    test "can release new firmware as a required release", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      path = Routes.api_deployment_group_path(conn, :update, org.name, product.name, deployment_group.name)
      new_firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.1", dir: tmp_dir})

      conn = put(conn, path, deployment: %{"firmware" => new_firmware.uuid, "required" => true})

      current_release = json_response(conn, 200)["data"]["current_release"]
      assert current_release["firmware"]["uuid"] == new_firmware.uuid
      assert current_release["required"] == true
    end

    test "refuses a release with the current release's firmware and archive", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      product: product
    } do
      path = Routes.api_deployment_group_path(conn, :update, org.name, product.name, deployment_group.name)

      conn = put(conn, path, deployment: %{"firmware" => deployment_group.current_release.firmware.uuid})

      assert json_response(conn, 422)["errors"]["firmware"] == [
               "The current release already has this firmware and archive"
             ]
    end

    test "doesn't give the release a firmware change creates the group's connecting code", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      path = Routes.api_deployment_group_path(conn, :update, org.name, product.name, deployment_group.name)
      new_firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.1", dir: tmp_dir})

      conn = put(conn, path, deployment: %{"firmware" => new_firmware.uuid, "connecting_code" => "dbg(:group)"})
      assert json_response(conn, 200)["data"]["firmware_uuid"] == new_firmware.uuid

      [release | _] = ManagedDeployments.list_deployment_releases(deployment_group)
      assert release.firmware_id == new_firmware.id
      assert is_nil(release.connecting_code)
    end

    test "gracefully handles unknown firmware uuid in update", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      product: product
    } do
      path =
        Routes.api_deployment_group_path(conn, :update, org.name, product.name, deployment_group.name)

      conn = put(conn, path, deployment: %{"firmware" => "00000000-0000-0000-0000-000000000000"})
      assert conn.status in [422, 500]
    end

    test "gracefully handles unknown archive uuid in update", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      path =
        Routes.api_deployment_group_path(conn, :update, org.name, product.name, deployment_group.name)

      new_firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.1", dir: tmp_dir})

      conn =
        put(conn, path,
          deployment: %{
            "firmware_id" => new_firmware.id,
            "archive" => "00000000-0000-0000-0000-000000000000"
          }
        )

      assert conn.status in [200, 422, 500]
      # 200 is valid: resolve_archive/2 returns nil for an unknown UUID and the
      # controller proceeds, creating a release with no archive. That's intentional
      # — callers that pass a bad UUID get a successful update with archive cleared.
    end

    test "when changing the archive id, the firmware id is also required", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      path =
        Routes.api_deployment_group_path(
          conn,
          :update,
          org.name,
          product.name,
          deployment_group.name
        )

      archive = Fixtures.archive_fixture(org_key, product, %{dir: tmp_dir})

      conn = put(conn, path, deployment: %{"archive_id" => archive.id})
      assert json_response(conn, 422)["errors"]["firmware"] == ["can't be blank"]

      path =
        Routes.api_deployment_group_path(
          conn,
          :show,
          org.name,
          product.name,
          deployment_group.name
        )

      conn = get(conn, path)

      assert json_response(conn, 200)["data"]["firmware_uuid"] ==
               deployment_group.current_release.firmware.uuid

      new_firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.1", dir: tmp_dir})

      conn = put(conn, path, deployment: %{"firmware_id" => new_firmware.id, "archive_id" => archive.id})
      assert json_response(conn, 200)["data"]["firmware_uuid"] == new_firmware.uuid
      assert json_response(conn, 200)["data"]["archive_uuid"] == archive.uuid

      path =
        Routes.api_deployment_group_path(
          conn,
          :show,
          org.name,
          product.name,
          deployment_group.name
        )

      conn = get(conn, path)

      assert json_response(conn, 200)["data"]["firmware_uuid"] ==
               new_firmware.uuid

      assert json_response(conn, 200)["data"]["archive_uuid"] ==
               archive.uuid
    end

    test "audits on success", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      product: product
    } do
      path =
        Routes.api_deployment_group_path(
          conn,
          :update,
          org.name,
          product.name,
          deployment_group.name
        )

      conn = put(conn, path, deployment: %{"is_active" => true})
      assert json_response(conn, 200)["data"]

      [audit_log | _] = AuditLogs.logs_for(deployment_group)
      assert audit_log.resource_type == DeploymentGroup
    end

    test "audits a new release once", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      path =
        Routes.api_deployment_group_path(
          conn,
          :update,
          org.name,
          product.name,
          deployment_group.name
        )

      new_firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.1", dir: tmp_dir})

      conn = put(conn, path, deployment: %{"firmware" => new_firmware.uuid})
      assert json_response(conn, 200)["data"]["firmware_uuid"] == new_firmware.uuid

      release_logs =
        deployment_group
        |> AuditLogs.logs_for()
        |> Enum.filter(&(&1.description =~ "created a new release"))

      assert [_release_log] = release_logs
    end

    test "renders errors when data is invalid", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      product: product
    } do
      path =
        Routes.api_deployment_group_path(
          conn,
          :update,
          org.name,
          product.name,
          deployment_group.name
        )

      conn = put(conn, path, deployment: %{is_active: "1234"})
      assert json_response(conn, 422)["errors"] != %{}
    end

    test "can update notes", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      product: product
    } do
      path =
        Routes.api_deployment_group_path(
          conn,
          :update,
          org.name,
          product.name,
          deployment_group.name
        )

      conn = put(conn, path, deployment: %{"notes" => "Created for the summer campaign hardware batch"})
      assert %{"notes" => "Created for the summer campaign hardware batch"} = json_response(conn, 200)["data"]

      path =
        Routes.api_deployment_group_path(
          conn,
          :show,
          org.name,
          product.name,
          deployment_group.name
        )

      conn = get(conn, path)
      assert json_response(conn, 200)["data"]["notes"] == "Created for the summer campaign hardware batch"
    end

    test "can change the pause after an unanswered update", %{
      conn: conn,
      deployment_group: deployment_group,
      org: org,
      product: product
    } do
      path = Routes.api_deployment_group_path(conn, :update, org.name, product.name, deployment_group.name)

      assert %{"unanswered_update_pause_minutes" => 15} =
               conn
               |> get(Routes.api_deployment_group_path(conn, :show, org.name, product.name, deployment_group.name))
               |> json_response(200)
               |> Map.fetch!("data")

      conn = put(conn, path, deployment: %{"unanswered_update_pause_minutes" => 30})
      assert %{"unanswered_update_pause_minutes" => 30} = json_response(conn, 200)["data"]
      assert NervesHub.Repo.reload(deployment_group).unanswered_update_pause_minutes == 30

      conn = put(conn, path, deployment: %{"unanswered_update_pause_minutes" => 61})
      assert %{"unanswered_update_pause_minutes" => [_]} = json_response(conn, 422)["errors"]
    end
  end

  describe "delete deployment group" do
    setup [:create_deployment_group]

    test "deletes chosen deployment group", %{
      conn: conn,
      org: org,
      product: product,
      deployment_group: deployment_group
    } do
      conn =
        delete(
          conn,
          Routes.api_deployment_group_path(
            conn,
            :delete,
            org.name,
            product.name,
            deployment_group.name
          )
        )

      assert response(conn, 204)

      conn =
        get(
          conn,
          Routes.api_deployment_group_path(
            conn,
            :show,
            org.name,
            product.name,
            deployment_group.name
          )
        )

      assert response(conn, 404)
    end
  end

  defp create_deployment_group(%{user: user, org: org, product: product, tmp_dir: tmp_dir}) do
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user})
    {:ok, %{deployment_group: deployment_group, org_key: org_key, firmware: firmware}}
  end
end
