defmodule NervesHubWeb.Live.DelploymentGroups.NewTest do
  use NervesHubWeb.ConnCase.Browser, async: true
  use Mimic

  import Ecto.Query, only: [from: 2]

  alias NervesHub.Accounts.OrgRoles
  alias NervesHub.AuditLogs
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentGroup.Conditions
  alias NervesHub.Repo

  setup context do
    conn =
      context.conn
      |> visit("/org/#{context.org.name}/#{context.product.name}/deployment_groups/new")

    %{context | conn: conn}
  end

  describe "previous test suite" do
    test "the happy path, with an audit log", %{
      conn: conn,
      user: user,
      org: org,
      org_key: org_key,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org)

      firmware =
        Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, platform: "taramasalata"})

      conn
      |> visit("/org/#{org.name}/#{product.name}/deployment_groups/new")
      |> assert_has("h1", text: "Add Deployment Group")
      |> assert_has("option", text: "Choose a platform")
      |> select("Platform", option: firmware.platform)
      |> select("Architecture", option: firmware.architecture)
      |> fill_in("Name", with: "Moussaka")
      |> fill_in("Tag(s) distributed to", with: "josh, lars")
      |> select("Firmware", option: firmware.uuid, exact_option: false)
      |> click_button("Save changes")
      |> assert_path(URI.encode("/org/#{org.name}/#{product.name}/deployment_groups/Moussaka"))
      |> assert_has("div", text: "Deployment Group created")
      |> assert_has("h1", text: "Moussaka")

      [%{resource_type: DeploymentGroup}, %{resource_type: DeploymentGroup}] = AuditLogs.logs_by(user)
    end

    test "error message displayed if invalid firmware is selected", %{
      conn: conn,
      user: user,
      org: org,
      org_key: org_key,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org)

      firmware =
        Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, platform: "snoot", architecture: "boop"})

      conn
      |> visit("/org/#{org.name}/#{product.name}/deployment_groups/new")
      |> select("Platform", option: firmware.platform)
      |> select("Architecture", option: firmware.architecture)
      |> unwrap(fn view ->
        view
        |> element("#new-deployment")
        |> render_submit(%{deployment_group: %{"firmware_id" => -1}})
      end)
      |> assert_path("/org/#{org.name}/#{product.name}/deployment_groups/new")
      |> assert_has("span", text: "can't be blank")
    end

    test "redirects to firmware upload firmware_id is passed and no firmwares are found" do
      user = Fixtures.user_fixture(%{email: "new@org.com"})
      org = Fixtures.org_fixture(user, %{name: "empty_org"})
      product = Fixtures.product_fixture(user, org)

      token = NervesHub.Accounts.create_user_session_token(user)

      conn =
        build_conn()
        |> Map.put(:assigns, %{org: org})
        |> init_test_session(%{"user_token" => token})

      conn
      |> visit(~p"/org/#{org}/#{product}/deployment_groups/new")
      |> assert_has("span", text: "Please upload your first firmware before creating a deployment group.")
    end
  end

  describe "a role that can create groups but not manage releases" do
    setup %{org: org, user: user} do
      role = Fixtures.org_role_fixture(org, %{permissions: ["deployment_group:create"]})
      {:ok, _} = NervesHub.Accounts.change_org_user_role(NervesHub.Accounts.get_org_user!(org, user.id), role)
      %{role: role}
    end

    test "isn't offered New, and can't create one by sending the event", %{
      conn: conn,
      org: org,
      product: product,
      fixture: fixture
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/deployment_groups")
      |> refute_has("a", text: "New")

      session = visit(conn, "/org/#{org.name}/#{product.name}/deployment_groups/new")
      Process.flag(:trap_exit, true)

      params = %{
        "name" => "Sneaky",
        "platform" => fixture.firmware.platform,
        "architecture" => fixture.firmware.architecture,
        "firmware" => fixture.firmware.id,
        "conditions" => %{"tags" => "prod", "version" => ""}
      }

      assert {{%NervesHubWeb.UnauthorizedError{}, _}, _} =
               catch_exit(render_submit(session.view, "create-deployment-group", %{"deployment_group" => params}))

      refute Repo.get_by(DeploymentGroup, name: "Sneaky")
    end

    test "can create one once the role can manage releases too", %{
      conn: conn,
      org: org,
      product: product,
      role: role,
      fixture: fixture
    } do
      {:ok, _} =
        OrgRoles.update_org_role(role, %{
          "permissions" => ["deployment_group:create", "deployment_group:release:manage"]
        })

      conn
      |> visit("/org/#{org.name}/#{product.name}/deployment_groups/new")
      |> select("Platform", option: fixture.firmware.platform)
      |> select("Architecture", option: fixture.firmware.architecture)
      |> fill_in("Name", with: "Allowed")
      |> fill_in("Tag(s) distributed to", with: "prod")
      |> select("Firmware", option: fixture.firmware.uuid, exact_option: false)
      |> click_button("Save changes")
      |> assert_has("div", text: "Deployment Group created")
    end
  end

  test "delta updates are enabled by default", %{conn: conn, org: org, product: product} do
    conn
    |> assert_has("input[name='deployment_group[delta_updatable]']", value: "true")
    |> fill_in("Name", with: "Canaries")
    |> select("Platform", option: "platform")
    |> select("Architecture", option: "x86_64")
    |> select("Firmware", option: "1.0.0", exact_option: false)
    |> submit()
    |> assert_path(~p"/org/#{org}/#{product}/deployment_groups/Canaries")

    deployment_group = Repo.one!(from(d in DeploymentGroup, where: d.name == "Canaries"))
    assert deployment_group.delta_updatable
  end

  test "disable delta updates when creating a deployment group", %{conn: conn, org: org, product: product} do
    conn
    |> assert_has("input[name='deployment_group[delta_updatable]']", checked: true)
    |> fill_in("Name", with: "Canaries")
    |> uncheck("Delta updates")
    |> select("Platform", option: "platform")
    |> select("Architecture", option: "x86_64")
    |> select("Firmware", option: "1.0.0", exact_option: false)
    |> submit()
    |> assert_path("/org/#{org.name}/#{product.name}/deployment_groups/Canaries")

    deployment_group = Repo.one!(from(d in DeploymentGroup, where: d.name == "Canaries"))
    refute deployment_group.delta_updatable
  end

  test "can update only version", %{conn: conn, org: org, product: product, fixture: fixture} do
    conn
    |> fill_in("Name", with: "Canaries")
    |> select("Platform", option: "platform")
    |> select("Architecture", option: "x86_64")
    |> select("Firmware", option: "1.0.0", exact_option: false)
    |> fill_in("Tag(s) distributed to", with: "a, b")
    |> fill_in("Version requirement", with: "1.2.3")
    |> submit()
    |> assert_path("/org/#{org.name}/#{product.name}/deployment_groups/Canaries")

    deployment_group = ManagedDeployments.get_by_product_and_name!(product, "Canaries")

    assert deployment_group.current_release.firmware_id == fixture.firmware.id
    assert deployment_group.conditions == %Conditions{version: "1.2.3", tags: ["a", "b"]}
  end

  test "errors display for invalid version", %{conn: conn, org: org, product: product} do
    conn
    |> fill_in("Name", with: "Canaries")
    |> select("Platform", option: "platform")
    |> select("Architecture", option: "x86_64")
    |> select("Firmware", option: "1.0.0", exact_option: false)
    |> fill_in("Tag(s) distributed to", with: "a, b")
    |> fill_in("Version requirement", with: "1.0")
    |> submit()
    |> assert_path("/org/#{org.name}/#{product.name}/deployment_groups/new")
    |> assert_has("p", text: "must be valid Elixir version requirement string")
  end

  test "can set notes when creating a deployment group", %{conn: conn, org: org, product: product} do
    conn
    |> fill_in("Name", with: "Canaries")
    |> fill_in("Notes", with: "Created for the summer campaign hardware batch")
    |> select("Platform", option: "platform")
    |> select("Architecture", option: "x86_64")
    |> select("Firmware", option: "1.0.0", exact_option: false)
    |> submit()
    |> assert_path(~p"/org/#{org}/#{product}/deployment_groups/Canaries")

    deployment_group = Repo.one!(from(d in DeploymentGroup, where: d.name == "Canaries"))
    assert deployment_group.notes == "Created for the summer campaign hardware batch"
  end

  test "notes is optional when creating a deployment group", %{conn: conn, org: org, product: product} do
    conn
    |> fill_in("Name", with: "Canaries")
    |> select("Platform", option: "platform")
    |> select("Architecture", option: "x86_64")
    |> select("Firmware", option: "1.0.0", exact_option: false)
    |> submit()
    |> assert_path(~p"/org/#{org}/#{product}/deployment_groups/Canaries")

    deployment_group = Repo.one!(from(d in DeploymentGroup, where: d.name == "Canaries"))
    assert deployment_group.notes == nil
  end

  describe "recover-form" do
    test "restores platform and architecture from form params", %{conn: conn} do
      conn
      |> unwrap(fn view ->
        render_change(view, "recover-form", %{
          "deployment_group" => %{
            "platform" => "platform",
            "architecture" => "x86_64"
          }
        })
      end)
      |> assert_has("select[name='deployment_group[architecture]'] option", text: "x86_64")
      |> assert_has("select[name='deployment_group[firmware]'] option", exact: false)
    end

    test "handles recover-form with no platform set (empty platform branch)", %{conn: conn} do
      conn
      |> unwrap(fn view ->
        render_change(view, "recover-form", %{
          "deployment_group" => %{
            "platform" => "",
            "architecture" => ""
          }
        })
      end)
      |> assert_has("h1", text: "Add Deployment Group")
    end
  end

  describe "firmware_dropdown_options with invalid semver" do
    test "page renders when a firmware has a non-semver version", %{
      conn: conn,
      org: org,
      product: product
    } do
      from(f in Firmware, where: f.product_id == ^product.id)
      |> Repo.update_all(set: [version: "not-valid-semver"])

      conn
      |> visit("/org/#{org.name}/#{product.name}/deployment_groups/new")
      |> assert_has("h1", text: "Add Deployment Group")
      |> select("Platform", option: "platform")
      |> select("Architecture", option: "x86_64")
      |> assert_has("select[name='deployment_group[firmware]'] option", exact: false)
    end
  end

  describe "update-form platform and architecture events" do
    test "selecting platform loads architecture options", %{
      conn: conn,
      org: org,
      product: product
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/deployment_groups/new")
      |> unwrap(fn view ->
        render_change(view, "update-form", %{
          "_target" => ["deployment_group", "platform"],
          "deployment_group" => %{"platform" => "platform"}
        })
      end)
      |> assert_has("option", text: "x86_64")
    end

    test "selecting architecture loads firmware options", %{
      conn: conn,
      org: org,
      product: product
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/deployment_groups/new")
      |> unwrap(fn view ->
        render_change(view, "update-form", %{
          "_target" => ["deployment_group", "platform"],
          "deployment_group" => %{"platform" => "platform"}
        })
      end)
      |> unwrap(fn view ->
        render_change(view, "update-form", %{
          "_target" => ["deployment_group", "architecture"],
          "deployment_group" => %{"platform" => "platform", "architecture" => "x86_64"}
        })
      end)
      |> assert_has("option", text: "1.0.0", exact: false)
    end

    test "update-form for other fields is a noop", %{
      conn: conn,
      org: org,
      product: product
    } do
      conn
      |> visit("/org/#{org.name}/#{product.name}/deployment_groups/new")
      |> unwrap(fn view ->
        render_change(view, "update-form", %{
          "_target" => ["deployment_group", "name"],
          "deployment_group" => %{"name" => "some name"}
        })
      end)
      |> assert_has("h1", text: "Add Deployment Group")
    end
  end

  describe "how each release rolls out" do
    test "counts the devices in no group that would match", %{
      conn: conn,
      org: org,
      product: product,
      fixture: fixture
    } do
      Fixtures.device_fixture(org, product, fixture.firmware, %{tags: ["prod"]})

      conn
      |> select("Platform", option: fixture.firmware.platform)
      |> select("Architecture", option: fixture.firmware.architecture)
      |> assert_has("#matching-devices", text: "2 devices with no group match today", timeout: 1_000)
      |> fill_in("Tag(s) distributed to", with: "prod")
      |> assert_has("#matching-devices", text: "1 device with no group matches today", timeout: 1_000)
      |> assert_has("#rollout", text: "Worked out for the 1 device that matches today.", timeout: 1_000)
      |> fill_in("Version requirement", with: "> 99.0.0")
      |> assert_has("#matching-devices", text: "0 devices with no group match today", timeout: 1_000)
    end

    test "a group made with a template walks it from its next release", %{
      conn: conn,
      product: product,
      fixture: fixture
    } do
      conn
      |> select("Platform", option: fixture.firmware.platform)
      |> select("Architecture", option: fixture.firmware.architecture)
      |> fill_in("Name", with: "Canaries first")
      |> select("Firmware", option: fixture.firmware.uuid, exact_option: false)
      |> refute_has("#rollout-steps")
      |> choose("#rollout-canary input", "Canary, then everyone", exact: false)
      |> assert_has("#rollout", text: "The steps apply from the group's second release")
      |> assert_has("#rollout-steps", text: "Canary 5%")
      |> assert_has("#rollout-steps", text: "Watch canaries")
      |> click_button("Save changes")
      |> assert_has("div", text: "Deployment Group created")

      deployment_group =
        DeploymentGroup
        |> Repo.get_by!(name: "Canaries first", product_id: product.id)
        |> Repo.preload(current_release: :steps)

      assert Enum.map(deployment_group.workflow_definition["steps"], & &1["name"]) ==
               ["Canary 5%", "Watch canaries", "Remaining devices"]

      # The group is empty until devices join it, so its first release has
      # no steps to share them out with.
      assert deployment_group.current_release.steps == []
    end

    test "All at once makes a group without a workflow", %{conn: conn, product: product, fixture: fixture} do
      conn
      |> select("Platform", option: fixture.firmware.platform)
      |> select("Architecture", option: fixture.firmware.architecture)
      |> fill_in("Name", with: "Everyone")
      |> select("Firmware", option: fixture.firmware.uuid, exact_option: false)
      |> assert_has("#rollout-all_at_once input[checked]")
      |> click_button("Save changes")
      |> assert_has("div", text: "Deployment Group created")

      assert %{workflow_definition: nil} = Repo.get_by!(DeploymentGroup, name: "Everyone", product_id: product.id)
    end
  end

  describe "starting from a firmware" do
    test "the firmware list's link starts with that firmware chosen", %{
      conn: conn,
      user: user,
      org: org,
      org_key: org_key,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org)

      firmware =
        Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, platform: "taramasalata"})

      conn
      |> visit("/org/#{org.name}/#{product.name}/deployment_groups/new?firmware=#{firmware.uuid}")
      |> assert_has("option[selected]", text: firmware.platform)
      |> assert_has("option[selected]", text: firmware.architecture)
      |> assert_has("option[selected]", text: firmware.uuid, exact: false)
      |> fill_in("Name", with: "Moussaka")
      |> fill_in("Tag(s) distributed to", with: "josh")
      |> click_button("Save changes")
      |> assert_has("h1", text: "Moussaka")

      assert %{firmware_id: firmware_id} =
               DeploymentGroup
               |> Repo.get_by!(name: "Moussaka")
               |> Repo.preload(:current_release)
               |> Map.get(:current_release)

      assert firmware_id == firmware.id
    end

    test "an unknown or deleted firmware starts with nothing chosen", %{
      conn: conn,
      user: user,
      org: org,
      org_key: org_key,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      {:ok, _} = NervesHub.Firmwares.delete_firmware(firmware, user)
      _other = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "2.0.0"})

      for uuid <- [firmware.uuid, Ecto.UUID.generate()] do
        conn
        |> visit("/org/#{org.name}/#{product.name}/deployment_groups/new?firmware=#{uuid}")
        |> assert_has("h1", text: "Add Deployment Group")
        |> refute_has("select[name$='[platform]'] option[selected]")
        |> refute_has("select[name$='[firmware]'] option[selected]")
      end
    end
  end
end
