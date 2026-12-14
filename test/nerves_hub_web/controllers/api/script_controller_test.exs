defmodule NervesHubWeb.API.ScriptControllerTest do
  use NervesHubWeb.APIConnCase, async: true
  use Mimic

  alias NervesHub.Fixtures
  alias NervesHub.Scripts.Runner
  alias NervesHub.Scripts.Script

  setup context do
    org_key = Fixtures.org_key_fixture(context.org, context.user, context.tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, context.product, %{dir: context.tmp_dir})
    device = Fixtures.device_fixture(context.org, context.product, firmware)

    Map.put(context, :device, device)
  end

  describe "index" do
    test "lists scripts with device", %{conn: conn, product: product, device: device, user: user} do
      script = Fixtures.support_script_fixture(product, user)
      conn = get(conn, Routes.api_script_path(conn, :index, device))
      data = [script_response] = json_response(conn, 200)["data"]
      assert Enum.count(data) == 1
      assert script_response["id"] == script.id
    end

    test "lists scripts for product", %{conn: conn, org: org, product: product, user: user} do
      script = Fixtures.support_script_fixture(product, user)
      conn = get(conn, Routes.api_script_path(conn, :index, org.name, product.name))
      data = [script_response] = json_response(conn, 200)["data"]
      assert Enum.count(data) == 1
      assert script_response["id"] == script.id
    end

    test "list scripts with tag", %{conn: conn, product: product, device: device, user: user} do
      _script = Fixtures.support_script_fixture(product, user)
      script_with_tags = Fixtures.support_script_fixture(product, user, %{tags: "hello,world"})

      # Assert no filters returns both scripts
      conn = get(conn, Routes.api_script_path(conn, :index, device))
      data = json_response(conn, 200)["data"]
      assert Enum.count(data) == 2

      # Assert filtering on tag returns tagged script
      conn = get(conn, Routes.api_script_path(conn, :index, device), %{filters: %{tags: "hello"}})
      data = [script_response] = json_response(conn, 200)["data"]
      assert Enum.count(data) == 1
      assert script_response["id"] == script_with_tags.id
    end

    test "returns pagination metadata", %{conn: conn, product: product, device: device, user: user} do
      _script = Fixtures.support_script_fixture(product, user)

      conn = get(conn, Routes.api_script_path(conn, :index, device))
      response = json_response(conn, 200)

      assert Map.has_key?(response, "data")
      assert Map.has_key?(response, "pagination")

      pagination = response["pagination"]
      assert pagination["page_number"] == 1
      assert pagination["page_size"] == 25
      assert pagination["total_entries"] == 1
      assert pagination["total_pages"] == 1
    end

    test "respects pagination parameters with device scope", %{conn: conn, product: product, device: device, user: user} do
      # Create 5 scripts
      _scripts = for i <- 1..5, do: Fixtures.support_script_fixture(product, user, %{name: "script#{i}"})

      # Get first page with page_size=2
      conn =
        get(conn, Routes.api_script_path(conn, :index, device), %{
          pagination: %{page: 1, page_size: 2}
        })

      response = json_response(conn, 200)

      assert length(response["data"]) == 2
      assert response["pagination"]["page_number"] == 1
      assert response["pagination"]["page_size"] == 2
      assert response["pagination"]["total_entries"] == 5
      assert response["pagination"]["total_pages"] == 3

      # Get second page with page_size=2
      conn =
        get(conn, Routes.api_script_path(conn, :index, device), %{
          pagination: %{page: 2, page_size: 2}
        })

      response = json_response(conn, 200)

      assert length(response["data"]) == 2
      assert response["pagination"]["page_number"] == 2
      assert response["pagination"]["page_size"] == 2
      assert response["pagination"]["total_entries"] == 5
      assert response["pagination"]["total_pages"] == 3

      # Get third page with page_size=2 (should have 1 item)
      conn =
        get(conn, Routes.api_script_path(conn, :index, device), %{
          pagination: %{page: 3, page_size: 2}
        })

      response = json_response(conn, 200)

      assert length(response["data"]) == 1
      assert response["pagination"]["page_number"] == 3
      assert response["pagination"]["total_entries"] == 5
    end

    test "respects pagination parameters with product scope", %{conn: conn, org: org, product: product, user: user} do
      # Create 3 scripts
      _scripts = for i <- 1..3, do: Fixtures.support_script_fixture(product, user, %{name: "script#{i}"})

      # Get page with custom page_size
      conn =
        get(conn, Routes.api_script_path(conn, :index, org.name, product.name), %{
          pagination: %{page: 1, page_size: 2}
        })

      response = json_response(conn, 200)

      assert length(response["data"]) == 2
      assert response["pagination"]["page_number"] == 1
      assert response["pagination"]["page_size"] == 2
      assert response["pagination"]["total_entries"] == 3
      assert response["pagination"]["total_pages"] == 2
    end

    test "handles string pagination parameters", %{conn: conn, product: product, device: device, user: user} do
      # Create 3 scripts
      _scripts = for i <- 1..3, do: Fixtures.support_script_fixture(product, user, %{name: "script#{i}"})

      # Send pagination params as strings (as they come from URL query params)
      conn =
        get(conn, Routes.api_script_path(conn, :index, device), %{
          pagination: %{"page" => "2", "page_size" => "1"}
        })

      response = json_response(conn, 200)

      assert length(response["data"]) == 1
      assert response["pagination"]["page_number"] == 2
      assert response["pagination"]["page_size"] == 1
      assert response["pagination"]["total_entries"] == 3
    end

    test "lowers a page size over 100 to 100", %{conn: conn, org: org, product: product, device: device, user: user} do
      for _ <- 1..101, do: Fixtures.support_script_fixture(product, user)

      for path <- [
            Routes.api_script_path(conn, :index, org.name, product.name),
            Routes.api_script_path(conn, :index, device)
          ] do
        response = conn |> get(path, %{pagination: %{page_size: "100000"}}) |> json_response(200)

        assert length(response["data"]) == 100

        assert response["pagination"] == %{
                 "page_number" => 1,
                 "page_size" => 100,
                 "total_entries" => 101,
                 "total_pages" => 2
               }

        response = conn |> get(path, %{pagination: %{page: 2, page_size: 1000}}) |> json_response(200)

        assert length(response["data"]) == 1
        assert response["pagination"]["page_size"] == 100
      end
    end

    for {param, value} <- [
          {"page_size", "abc"},
          {"page_size", "1.5"},
          {"page_size", "0"},
          {"page_size", "-5"},
          {"page", "abc"},
          {"page", "0"},
          {"page", "-1"},
          {"page", "99999999999999999999"}
        ] do
      test "refuses pagination[#{param}]=#{value} with a 422", %{conn: conn, org: org, product: product, device: device} do
        for path <- [
              Routes.api_script_path(conn, :index, org.name, product.name),
              Routes.api_script_path(conn, :index, device)
            ] do
          conn = get(conn, path, %{pagination: %{unquote(param) => unquote(value)}})

          assert %{"errors" => %{"detail" => detail}} = json_response(conn, 422)
          assert detail =~ "pagination[#{unquote(param)}]"
          assert detail =~ inspect(unquote(value))
        end
      end
    end

    test "filters by name and search", %{conn: conn, org: org, product: product, user: user} do
      reset = Fixtures.support_script_fixture(product, user, %{name: "Reset network", tags: "network"})
      _other = Fixtures.support_script_fixture(product, user, %{name: "Reboot"})

      for filters <- [%{name: "reset"}, %{search: "network"}] do
        conn = get(conn, Routes.api_script_path(conn, :index, org.name, product.name), %{filters: filters})
        assert [%{"id" => id}] = json_response(conn, 200)["data"]
        assert id == reset.id
      end
    end

    for {filters, message} <- [
          {%{"tag" => "hello"}, "filters[tag] is not a support script filter. The filters are name, tags, search"},
          {%{"inserted_at" => "2026"}, "filters[inserted_at] is not a support script filter"},
          {%{"name" => %{"nested" => "x"}}, "filters[name] must be a string"},
          {%{"tags" => "has space"}, ~s|filters[tags] tags cannot contain spaces, got "has space"|}
        ] do
      test "refuses #{inspect(filters)} with a 422", %{conn: conn, org: org, product: product, device: device} do
        for path <- [
              Routes.api_script_path(conn, :index, org.name, product.name),
              Routes.api_script_path(conn, :index, device)
            ] do
          conn = get(conn, path, %{filters: unquote(Macro.escape(filters))})

          assert %{"errors" => %{"detail" => detail}} = json_response(conn, 422)
          assert detail =~ unquote(message)
        end
      end
    end

    test "refuses filters that aren't an object", %{conn: conn, org: org, product: product} do
      conn = get(conn, Routes.api_script_path(conn, :index, org.name, product.name), %{filters: "reset"})

      assert %{"errors" => %{"detail" => detail}} = json_response(conn, 422)
      assert detail =~ "filters must be an object"
    end
  end

  describe "show" do
    test "returns a script by id", %{conn: conn, org: org, product: product, user: user} do
      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      conn = get(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}")

      assert %{"data" => data} = json_response(conn, 200)
      assert data["name"] == "test-script"
      assert data["created_by"]["name"] == user.name
    end

    test "shows a 404 when script not found", %{conn: conn, org: org, product: product} do
      conn = get(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/boopsnoot")

      assert json_response(conn, 404)
    end

    test "omits created_by when script has no creator", %{conn: conn, org: org, product: product} do
      script =
        Script.validate_changeset(%{name: "test-script", text: "echo hi"})
        |> Ecto.Changeset.put_assoc(:product, product)
        |> NervesHub.Repo.insert!()

      conn = get(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}")

      assert %{"data" => data} = json_response(conn, 200)
      assert data["name"] == "test-script"
      refute Map.has_key?(data, "created_by")
    end

    test "returns a 404 when is not accessible", %{conn2: conn, user: user, org: org, product: product} do
      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      assert_raise Ecto.NoResultsError, fn ->
        get(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}")
      end
    end
  end

  describe "create" do
    test "succeeds with all required fields", %{conn: conn, org: org, product: product, user: user} do
      conn =
        post(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts", %{
          name: "test-script",
          text: "Boop.snoot()"
        })

      assert %{"data" => data} = json_response(conn, 200)
      assert data["name"] == "test-script"
      assert data["text"] == "Boop.snoot()"
      assert data["created_by"]["name"] == user.name
    end

    test "422 error if name or text are missing", %{conn: conn, org: org, product: product} do
      conn = post(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts")

      assert %{"errors" => errors} = json_response(conn, 422)
      assert "can't be blank" in errors["name"]
      assert "can't be blank" in errors["text"]
    end

    test "422 error if another script in the product has the name", %{
      conn: conn,
      org: org,
      product: product,
      user: user
    } do
      Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      conn =
        post(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts", %{
          name: "test-script",
          text: "Boop.snoot()"
        })

      assert %{"errors" => errors} = json_response(conn, 422)
      assert "has already been taken" in errors["name"]
    end

    test "raises an NervesHubWeb.UnauthorizedError when user has :view role", %{
      conn2: conn,
      user2: user,
      org: org,
      product: product
    } do
      NervesHub.Accounts.add_org_user(org, user, %{role: :view})

      assert_raise NervesHubWeb.UnauthorizedError, fn ->
        post(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts", %{
          name: "test-script",
          text: "Boop.snoot()"
        })
      end
    end

    test "does not raises an Ecto.NoResultsError when user has :manage role", %{
      conn2: conn,
      user2: user,
      org: org,
      product: product
    } do
      NervesHub.Accounts.add_org_user(org, user, %{role: :manage})

      conn =
        post(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts", %{
          name: "test-script",
          text: "Boop.snoot()"
        })

      assert %{"data" => data} = json_response(conn, 200)
      assert data["name"] == "test-script"
      assert data["text"] == "Boop.snoot()"
      assert data["created_by"]["name"] == user.name
    end

    test "does not raises an Ecto.NoResultsError when user has :admin role", %{
      conn2: conn,
      user2: user,
      org: org,
      product: product
    } do
      NervesHub.Accounts.add_org_user(org, user, %{role: :admin})

      conn =
        post(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts", %{
          name: "test-script",
          text: "Boop.snoot()"
        })

      assert %{"data" => data} = json_response(conn, 200)
      assert data["name"] == "test-script"
      assert data["text"] == "Boop.snoot()"
      assert data["created_by"]["name"] == user.name
    end

    test "raises an Ecto.NoResultsError when user is not part of the org", %{conn2: conn, org: org, product: product} do
      assert_raise Ecto.NoResultsError, fn ->
        post(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts", %{
          name: "test-script",
          text: "Boop.snoot()"
        })
      end
    end
  end

  describe "update" do
    test "can update name, text, and tags", %{conn: conn, org: org, product: product, user: user} do
      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      conn =
        put(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}", %{
          name: "test-script-updated",
          text: "Boop.snoot()",
          tags: "boop"
        })

      assert %{"data" => data} = json_response(conn, 200)
      assert data["name"] == "test-script-updated"
      assert data["text"] == "Boop.snoot()"
      assert data["tags"] == ["boop"]
    end

    test "cannot have empty name or text", %{conn: conn, org: org, product: product, user: user} do
      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      conn = put(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}", %{name: "", text: ""})

      assert %{"errors" => errors} = json_response(conn, 422)
      assert "can't be blank" in errors["name"]
      assert "can't be blank" in errors["text"]
    end

    test "cannot take another script's name", %{conn: conn, org: org, product: product, user: user} do
      Fixtures.support_script_fixture(product, user, %{name: "test-script"})
      script = Fixtures.support_script_fixture(product, user, %{name: "other-script"})

      conn = put(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}", %{name: "test-script"})

      assert %{"errors" => errors} = json_response(conn, 422)
      assert "has already been taken" in errors["name"]
    end

    test "raises an NervesHubWeb.UnauthorizedError when user has :view role", %{
      conn2: conn,
      user2: user,
      org: org,
      product: product
    } do
      NervesHub.Accounts.add_org_user(org, user, %{role: :view})

      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      assert_raise NervesHubWeb.UnauthorizedError, fn ->
        put(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}", %{
          name: "boop",
          text: "snoot()"
        })
      end
    end

    test "users with :manage role can update support scripts", %{conn2: conn, user2: user, org: org, product: product} do
      {:ok, _} = NervesHub.Accounts.add_org_user(org, user, %{role: :manage})

      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      conn =
        put(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}", %{
          name: "test-script-updated",
          text: "Boop.snoot()",
          tags: "boop"
        })

      assert %{"data" => data} = json_response(conn, 200)
      assert data["name"] == "test-script-updated"
      assert data["text"] == "Boop.snoot()"
      assert data["tags"] == ["boop"]
    end

    test "users with :admin role can update support scripts", %{conn2: conn, user2: user, org: org, product: product} do
      {:ok, _} = NervesHub.Accounts.add_org_user(org, user, %{role: :admin})

      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      conn =
        put(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}", %{
          name: "test-script-updated",
          text: "Boop.snoot()",
          tags: "boop"
        })

      assert %{"data" => data} = json_response(conn, 200)
      assert data["name"] == "test-script-updated"
      assert data["text"] == "Boop.snoot()"
      assert data["tags"] == ["boop"]
    end

    test "raises an Ecto.NoResultsError when user is not part of the org", %{
      conn2: conn,
      user2: user,
      org: org,
      product: product
    } do
      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      assert_raise Ecto.NoResultsError, fn ->
        put(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}")
      end
    end
  end

  describe "delete" do
    test "can delete a support script", %{conn: conn, org: org, product: product, user: user} do
      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      conn = delete(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}")

      assert response(conn, 204) == ""
    end

    test "raises an NervesHubWeb.UnauthorizedError when user has :view role", %{
      conn2: conn,
      user2: user,
      org: org,
      product: product
    } do
      NervesHub.Accounts.add_org_user(org, user, %{role: :view})

      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      assert_raise NervesHubWeb.UnauthorizedError, fn ->
        delete(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}")
      end
    end

    test "users with :manage role can delete support scripts", %{conn2: conn, user2: user, org: org, product: product} do
      {:ok, _} = NervesHub.Accounts.add_org_user(org, user, %{role: :manage})

      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      conn = delete(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}")

      assert response(conn, 204) == ""
    end

    test "users with :admin role can update support scripts", %{conn2: conn, user2: user, org: org, product: product} do
      {:ok, _} = NervesHub.Accounts.add_org_user(org, user, %{role: :admin})

      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      conn = delete(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}")

      assert response(conn, 204) == ""
    end

    test "raises an Ecto.NoResultsError when user is not part of the org", %{
      conn2: conn,
      user: user,
      org: org,
      product: product
    } do
      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      assert_raise Ecto.NoResultsError, fn ->
        delete(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/scripts/#{script.id}")
      end
    end
  end

  describe "send" do
    test "sends script to device by name", %{conn: conn, device: device, product: product, user: user} do
      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})

      path = Routes.api_script_path(conn, :send, device, script.name)

      expect(Runner, :send, fn _, _, _ -> {:ok, "hello"} end)

      conn
      |> post(path)
      |> response(200)
    end

    test "sends script to device by id", %{conn: conn, device: device, product: product, user: user} do
      script = Fixtures.support_script_fixture(product, user)

      path = Routes.api_script_path(conn, :send, device, script.id)

      expect(Runner, :send, fn _, _, _ -> {:ok, "hello"} end)

      conn
      |> post(path)
      |> response(200)
    end

    test "returns error when script not found by name", %{conn: conn, device: device} do
      path = Routes.api_script_path(conn, :send, device, "nonexistent-script")

      resp =
        conn
        |> post(path)
        |> json_response(404)

      assert resp == %{"errors" => %{"detail" => "Resource Not Found or Authorization Insufficient"}}
    end

    test "returns error when script not found by id", %{conn: conn, device: device} do
      path = Routes.api_script_path(conn, :send, device, 99_999)

      resp =
        conn
        |> post(path)
        |> json_response(404)

      assert resp == %{"errors" => %{"detail" => "Resource Not Found or Authorization Insufficient"}}
    end

    test "returns 403 when runner errors", %{conn: conn, device: device, product: product, user: user} do
      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})
      path = Routes.api_script_path(conn, :send, device, script.name)

      expect(Runner, :send, fn _, _, _ -> {:error, :timeout} end)

      resp =
        conn
        |> post(path)
        |> json_response(403)

      assert resp["errors"]["detail"] =~ "device not available"
    end

    test "sends script with integer timeout param", %{conn: conn, device: device, product: product, user: user} do
      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})
      path = Routes.api_script_path(conn, :send, device, script.name)

      expect(Runner, :send, fn _, _, _ -> {:ok, "hello"} end)

      conn
      |> post(path, %{timeout: 5000})
      |> response(200)
    end

    test "accepts a timeout of exactly 60 seconds", %{conn: conn, device: device, product: product, user: user} do
      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})
      path = Routes.api_script_path(conn, :send, device, script.name)

      expect(Runner, :send, fn _, _, 60_000 -> {:ok, "hello"} end)

      conn
      |> post(path, %{timeout: "60000"})
      |> response(200)
    end

    # A timeout past the VM's timer limit once reached the device's connection and
    # took it down. Nothing past 60 seconds is sent to the device at all.
    for timeout <- [60_001, 2 ** 53, 0, -1] do
      test "refuses a timeout of #{timeout} without contacting the device", %{
        conn: conn,
        device: device,
        product: product,
        user: user
      } do
        script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})
        path = Routes.api_script_path(conn, :send, device, script.name)

        reject(Runner, :send, 3)

        resp =
          conn
          |> post(path, %{timeout: to_string(unquote(timeout))})
          |> json_response(422)

        assert resp["errors"]["detail"] =~ "between 1 and 60000 milliseconds"
      end
    end

    test "returns error when timeout param is invalid string", %{
      conn: conn,
      device: device,
      product: product,
      user: user
    } do
      script = Fixtures.support_script_fixture(product, user, %{name: "test-script"})
      path = Routes.api_script_path(conn, :send, device, script.name)

      resp =
        conn
        |> post(path, %{timeout: "not_a_number"})
        |> json_response(422)

      assert resp["errors"]["detail"] == "Invalid timeout value"
    end
  end
end
