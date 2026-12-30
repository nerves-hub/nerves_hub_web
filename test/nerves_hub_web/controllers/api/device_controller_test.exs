defmodule NervesHubWeb.API.DeviceControllerTest do
  use NervesHubWeb.APIConnCase, async: true
  use Mimic
  use AssertEventually, timeout: 500, interval: 50

  import Phoenix.ChannelTest

  alias NervesHub.Accounts
  alias NervesHub.AdvancedQueryFixtures
  alias NervesHub.AuditLogs
  alias NervesHub.DeploymentOrchestratorEvents
  alias NervesHub.Devices
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceFiltering
  alias NervesHub.Devices.Pinning
  alias NervesHub.Devices.Updates
  alias NervesHub.Fixtures
  alias NervesHub.Products.ApiKeys
  alias NervesHub.Products.Notification
  alias NervesHub.Repo
  alias NervesHub.Scripts.Runner
  alias NervesHubWeb.API.Schemas.DeviceSchemas
  alias Phoenix.Socket.Broadcast

  describe "create devices" do
    test "renders device when data is valid", %{conn: conn, org: org, product: product} do
      identifier = "api-device-1234"

      device = %{
        identifier: identifier,
        description: "test device",
        tags: ["test"],
        update_mode: :automatic
      }

      conn = post(conn, Routes.api_device_path(conn, :create, org.name, product.name), device)
      assert json_response(conn, 201)["data"]

      conn =
        get(conn, Routes.api_device_path(conn, :show, org.name, product.name, device.identifier))

      assert json_response(conn, 200)["data"]["identifier"] == identifier
      assert json_response(conn, 200)["data"]["updates_enabled"] == true
    end

    test "renders errors when data is invalid", %{conn: conn, org: org} do
      conn = post(conn, Routes.api_key_path(conn, :create, org.name))
      assert json_response(conn, 422)["errors"] != %{}
    end

    test "with shared_secret, also returns the device's own key and secret, and audits it", %{
      conn: conn,
      org: org,
      product: product,
      user: user
    } do
      params = %{identifier: "api-device-with-secret", shared_secret: true}

      data =
        conn
        |> post(Routes.api_device_path(conn, :create, org.name, product.name), params)
        |> json_response(201)
        |> Map.fetch!("data")

      assert data["identifier"] == "api-device-with-secret"
      assert %{"key" => "nhd_" <> _ = key, "secret" => secret} = data["shared_secret"]

      assert {:ok, auth} = Devices.get_shared_secret_auth(key)
      assert auth.secret == secret
      assert auth.device.identifier == "api-device-with-secret"
      assert [%{actor_id: actor_id}] = NervesHub.AuditLogs.logs_for(auth.device)
      assert actor_id == user.id

      shown =
        conn
        |> get(Routes.api_device_path(conn, :show, org.name, product.name, "api-device-with-secret"))
        |> json_response(200)
        |> Map.fetch!("data")

      refute Map.has_key?(shown, "shared_secret")
    end

    test ~s(accepts shared_secret as the string "true", as form params send it), %{
      conn: conn,
      org: org,
      product: product
    } do
      params = %{identifier: "api-device-form", shared_secret: "true"}

      data =
        conn
        |> post(Routes.api_device_path(conn, :create, org.name, product.name), params)
        |> json_response(201)
        |> Map.fetch!("data")

      assert %{"key" => "nhd_" <> _} = data["shared_secret"]
    end

    test ~s(accepts shared_secret as "1", as the device's boolean fields do), %{
      conn: conn,
      org: org,
      product: product
    } do
      params = %{identifier: "api-device-one", shared_secret: "1"}

      data =
        conn
        |> post(Routes.api_device_path(conn, :create, org.name, product.name), params)
        |> json_response(201)
        |> Map.fetch!("data")

      assert %{"key" => "nhd_" <> _} = data["shared_secret"]
    end

    test "refuses a shared_secret that isn't a boolean, and creates no device", %{
      conn: conn,
      org: org,
      product: product
    } do
      params = %{identifier: "api-device-on", shared_secret: "on"}

      assert conn
             |> post(Routes.api_device_path(conn, :create, org.name, product.name), params)
             |> json_response(422) ==
               %{"errors" => %{"detail" => ~s(shared_secret must be true or false, got "on".)}}

      assert {:error, :not_found} = Devices.get_device_by(identifier: "api-device-on")
    end

    test "without shared_secret, creates no shared secret", %{conn: conn, org: org, product: product} do
      data =
        conn
        |> post(Routes.api_device_path(conn, :create, org.name, product.name), %{identifier: "api-device-plain"})
        |> json_response(201)
        |> Map.fetch!("data")

      refute Map.has_key?(data, "shared_secret")
      assert Repo.aggregate(Devices.SharedSecretAuth, :count) == 0
    end

    test "with shared_secret, creates no secret when the device cannot be created", %{
      conn: conn,
      org: org,
      product: product
    } do
      params = %{identifier: "api-device-taken", shared_secret: true}
      path = Routes.api_device_path(conn, :create, org.name, product.name)

      assert conn |> post(path, params) |> json_response(201)
      assert conn |> post(path, params) |> json_response(422)

      assert Repo.aggregate(Devices.SharedSecretAuth, :count) == 1
    end

    test "with shared_secret, creates nothing when shared secrets aren't enabled", %{
      conn: conn,
      org: org,
      product: product
    } do
      stub(NervesHub.DeviceLink, :shared_secrets_enabled?, fn -> false end)
      params = %{identifier: "api-device-disabled", shared_secret: true}

      assert %{"errors" => %{"detail" => "Device shared secrets are not enabled" <> _}} =
               conn
               |> post(Routes.api_device_path(conn, :create, org.name, product.name), params)
               |> json_response(422)

      assert {:error, :not_found} = Devices.get_device_by(identifier: "api-device-disabled")
    end

    test "creates the device in the documented example", %{conn: conn, org: org, product: product} do
      %{"device" => fields} = example = DeviceSchemas.DeviceCreationRequest.schema().example

      conn
      |> post(Routes.api_device_path(conn, :create, org.name, product.name), example)
      |> json_response(201)

      device = Repo.get_by!(Device, identifier: fields["identifier"])
      assert device.product_id == product.id
      assert device.description == fields["description"]
      assert device.tags == fields["tags"]
      assert to_string(device.update_mode) == fields["update_mode"]
      assert device.managed_updates_allowed == fields["managed_updates_allowed"]
    end

    test "saves each documented field, from a device object or the top level", %{
      conn: conn,
      org: org,
      product: product
    } do
      fields = %{
        description: "on the bench",
        tags: "bench, rev-b",
        update_mode: "device_managed",
        connecting_code: "IO.puts(:hello)",
        managed_updates_allowed: true
      }

      for {shape, wrap} <- body_shapes() do
        identifier = "api-device-#{shape}"

        conn
        |> post(
          Routes.api_device_path(conn, :create, org.name, product.name),
          wrap.(Map.put(fields, :identifier, identifier))
        )
        |> json_response(201)

        device = Repo.get_by!(Device, identifier: identifier)
        assert device.description == "on the bench"
        assert device.tags == ["bench", "rev-b"]
        assert device.update_mode == :device_managed
        assert device.connecting_code == "IO.puts(:hello)"
        assert device.managed_updates_allowed
      end
    end

    test "reads only the device object when the body has one", %{conn: conn, org: org, product: product} do
      params = %{
        device: %{identifier: "api-device-in-object"},
        identifier: "api-device-at-top-level",
        description: "at the top level"
      }

      conn
      |> post(Routes.api_device_path(conn, :create, org.name, product.name), params)
      |> json_response(201)

      assert is_nil(Repo.get_by!(Device, identifier: "api-device-in-object").description)
      refute Repo.get_by(Device, identifier: "api-device-at-top-level")
    end

    test "with shared_secret beside a device object, also returns the device's own key and secret", %{
      conn: conn,
      org: org,
      product: product
    } do
      params = %{
        device: %{identifier: "api-device-object-with-secret", managed_updates_allowed: true},
        shared_secret: true
      }

      data =
        conn
        |> post(Routes.api_device_path(conn, :create, org.name, product.name), params)
        |> json_response(201)
        |> Map.fetch!("data")

      assert data["identifier"] == "api-device-object-with-secret"
      assert data["managed_updates_allowed"] == true
      assert %{"key" => "nhd_" <> _ = key} = data["shared_secret"]
      assert {:ok, auth} = Devices.get_shared_secret_auth(key)
      assert auth.device.identifier == "api-device-object-with-secret"
      assert auth.device.managed_updates_allowed
    end

    test "sets managed_updates_allowed, auditing it when it isn't the product's default", %{
      conn: conn,
      org: org,
      product: product,
      user: user
    } do
      refute product.default_managed_updates_allowed
      path = Routes.api_device_path(conn, :create, org.name, product.name)

      conn |> post(path, %{identifier: "api-device-granted", managed_updates_allowed: true}) |> json_response(201)
      conn |> post(path, %{identifier: "api-device-default", managed_updates_allowed: false}) |> json_response(201)

      granted = Repo.get_by!(Device, identifier: "api-device-granted")
      assert granted.managed_updates_allowed

      assert [%{actor_id: actor_id, description: description}] = AuditLogs.logs_for(granted)
      assert actor_id == user.id
      assert description == "User #{user.name} allowed device-managed updates for device api-device-granted"

      default = Repo.get_by!(Device, identifier: "api-device-default")
      refute default.managed_updates_allowed
      assert AuditLogs.logs_for(default) == []
    end

    test "refuses a managed_updates_allowed that isn't a boolean, and creates no device", %{
      conn: conn,
      org: org,
      product: product
    } do
      params = %{identifier: "api-device-sometimes", managed_updates_allowed: "sometimes"}

      assert conn
             |> post(Routes.api_device_path(conn, :create, org.name, product.name), params)
             |> json_response(422) ==
               %{"errors" => %{"detail" => ~s(managed_updates_allowed must be true or false, got "sometimes".)}}

      refute Repo.get_by(Device, identifier: "api-device-sometimes")
    end

    test "creates no device when managed_updates_allowed can't be saved", %{conn: conn, org: org, product: product} do
      expect(Updates, :set_managed_updates_allowed, fn device, true, _user ->
        changeset =
          device
          |> Ecto.Changeset.change()
          |> Ecto.Changeset.add_error(:managed_updates_allowed, "could not be saved")

        {:error, :update_with_audit, changeset, %{}}
      end)

      params = %{identifier: "api-device-unsaved-grant", managed_updates_allowed: true}

      assert conn
             |> post(Routes.api_device_path(conn, :create, org.name, product.name), params)
             |> json_response(422) ==
               %{"errors" => %{"managed_updates_allowed" => ["could not be saved"]}}

      refute Repo.get_by(Device, identifier: "api-device-unsaved-grant")
    end

    # `deployment_group_id` and `updates_enabled` were documented here once but
    # never saved.
    test "ignores fields a caller may not set, from a device object or the top level", %{
      conn: conn,
      org: org,
      product: product,
      tmp_dir: tmp_dir
    } do
      other_user = Fixtures.user_fixture()
      other_org = Fixtures.org_fixture(other_user)
      other_product = Fixtures.product_fixture(other_user, other_org)
      other_org_key = Fixtures.org_key_fixture(other_org, other_user, tmp_dir)
      other_firmware = Fixtures.firmware_fixture(other_org_key, other_product, %{dir: tmp_dir})
      other_deployment_group = Fixtures.deployment_group_fixture(other_firmware, %{user: other_user})

      for {shape, wrap} <- body_shapes() do
        identifier = "api-device-planted-#{shape}"

        params = %{
          identifier: identifier,
          org_id: other_org.id,
          product_id: other_product.id,
          deployment_id: other_deployment_group.id,
          deployment_group_id: other_deployment_group.id,
          updates_enabled: false,
          status: "provisioned",
          deleted_at: DateTime.to_iso8601(DateTime.utc_now())
        }

        conn
        |> post(Routes.api_device_path(conn, :create, org.name, product.name), wrap.(params))
        |> json_response(201)

        device = Repo.get_by!(Device, identifier: identifier)
        assert device.org_id == org.id
        assert device.product_id == product.id
        assert is_nil(device.deployment_id)
        assert device.update_mode == :automatic
        assert device.status == :registered
        assert is_nil(device.deleted_at)
      end
    end
  end

  describe "bulk create devices (async processing)" do
    test "all devices are successfully imported", %{conn: conn, org: org, product: product} do
      json_import_data = File.read!("test/fixtures/devices_bulk_create/microchip_trust_and_go_manifest.json")

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("format", "microchip_trust_and_go")
        |> post(Routes.api_device_path(conn, :bulk_import, org.name, product.name), json_import_data)

      assert response(conn, 201)

      eventually assert Repo.aggregate(Device, :count) == 5
      eventually assert Repo.aggregate(Notification, :count) == 1
    end

    test "all devices are successfully imported, with tags set", %{conn: conn, org: org, product: product} do
      json_import_data = File.read!("test/fixtures/devices_bulk_create/microchip_trust_and_go_manifest.json")

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("format", "microchip_trust_and_go")
        |> put_req_header("tags", "snoot-boop")
        |> post(Routes.api_device_path(conn, :bulk_import, org.name, product.name), json_import_data)

      assert response(conn, 201)

      eventually assert Repo.aggregate(Device, :count) == 5
      eventually assert Repo.aggregate(Notification, :count) == 1

      assert Repo.all(Device) |> Enum.all?(fn d -> d.tags == ["snoot-boop"] end)
    end

    test "not all devices are successfully imported", %{conn: conn, org: org, product: product} do
      # Two entries carry a certificate that decodes but isn't valid X.509: the
      # manifest is accepted, and they count as failed in the notification.
      json_import_data =
        File.read!("test/fixtures/devices_bulk_create/microchip_trust_and_go_manifest_two_failures.json")

      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("format", "microchip_trust_and_go")
        |> post(Routes.api_device_path(conn, :bulk_import, org.name, product.name), json_import_data)

      assert response(conn, 201)

      eventually assert Repo.aggregate(Device, :count) == 5
      eventually assert Repo.aggregate(Notification, :count) == 1

      assert %{"created" => 5, "failed" => 2} = Repo.one!(Notification).metadata
    end

    test "the format defaults to microchip_trust_and_go", %{conn: conn, org: org, product: product} do
      conn = post_manifest(conn, org, product, manifest(), format: nil)

      assert response(conn, 201) == ""

      eventually assert Repo.aggregate(Device, :count) == 5
    end

    test "a non-object in publicKeySet.keys before the key with x5c is skipped",
         %{conn: conn, org: org, product: product} do
      entries =
        List.update_at(manifest(), 2, fn entry ->
          update_payload(entry, fn payload ->
            update_in(payload, ["publicKeySet", "keys"], &["not a key", 7 | &1])
          end)
        end)

      assert response(post_manifest(conn, org, product, entries), 201)

      eventually assert Repo.aggregate(Device, :count) == 5
    end

    # Each breaks the third entry of an otherwise valid manifest:
    # {what, where (the entry or its decoded payload), keys, new value or :delete,
    # the error's key, its message}
    @malformed_entries [
      {"no header", :entry, ["header"], :delete, "entries[2].header", "is required"},
      {"a header that isn't an object", :entry, ["header"], "SN1234", "entries[2].header", "must be an object"},
      {"no uniqueId", :entry, ["header", "uniqueId"], :delete, "entries[2].header.uniqueId",
       "must be a non-empty string"},
      {"a uniqueId that isn't a string", :entry, ["header", "uniqueId"], 1234, "entries[2].header.uniqueId",
       "must be a non-empty string"},
      {"no payload", :entry, ["payload"], :delete, "entries[2].payload", "is required"},
      {"a payload that isn't a string", :entry, ["payload"], %{"publicKeySet" => %{}}, "entries[2].payload",
       "must be a string"},
      {"a payload that isn't base64", :entry, ["payload"], "not base64!", "entries[2].payload", "is not valid base64"},
      {"a payload that isn't JSON", :entry, ["payload"], {:base64, "not json"}, "entries[2].payload",
       "does not decode to a JSON object"},
      {"a payload that is a JSON array", :entry, ["payload"], {:base64, "[1, 2]"}, "entries[2].payload",
       "does not decode to a JSON object"},
      {"no publicKeySet", :payload, ["publicKeySet"], :delete, "entries[2].payload.publicKeySet.keys",
       "must be a list"},
      {"publicKeySet.keys that isn't a list", :payload, ["publicKeySet", "keys"], %{"x5c" => []},
       "entries[2].payload.publicKeySet.keys", "must be a list"},
      {"no key with x5c", :payload, ["publicKeySet", "keys"], [%{"kty" => "EC"}, "junk"],
       "entries[2].payload.publicKeySet.keys", "has no key with an x5c certificate chain"},
      {"an empty x5c", :payload, ["publicKeySet", "keys"], [%{"x5c" => []}], "entries[2].payload.publicKeySet.keys.x5c",
       "must be a non-empty list of base64-encoded certificates"},
      {"an x5c that isn't a list", :payload, ["publicKeySet", "keys"], [%{"x5c" => "MIIB"}],
       "entries[2].payload.publicKeySet.keys.x5c", "must be a non-empty list of base64-encoded certificates"},
      {"an x5c holding a non-string", :payload, ["publicKeySet", "keys"], [%{"x5c" => [42]}],
       "entries[2].payload.publicKeySet.keys.x5c", "must be a non-empty list of base64-encoded certificates"},
      {"an x5c certificate that isn't base64", :payload, ["publicKeySet", "keys"], [%{"x5c" => ["not base64!"]}],
       "entries[2].payload.publicKeySet.keys.x5c[0]", "is not valid base64"}
    ]

    for {what, where, keys, value, key, message} <- @malformed_entries do
      test "an entry with #{what} is refused, and nothing is imported", %{conn: conn, org: org, product: product} do
        entries =
          List.update_at(
            manifest(),
            2,
            &break_entry(&1, unquote(where), unquote(keys), unquote(Macro.escape(value)))
          )

        conn = post_manifest(conn, org, product, entries)

        assert json_response(conn, 422) == %{"errors" => %{unquote(key) => [unquote(message)]}}
        assert_nothing_imported()
      end
    end

    test "an entry that isn't an object is refused", %{conn: conn, org: org, product: product} do
      entries = List.replace_at(manifest(), 2, "SN1234")

      conn = post_manifest(conn, org, product, entries)

      assert json_response(conn, 422) == %{"errors" => %{"entries[2]" => ["must be an object"]}}
      assert_nothing_imported()
    end

    test "every malformed entry is named", %{conn: conn, org: org, product: product} do
      entries =
        manifest()
        |> List.update_at(0, &Map.delete(&1, "payload"))
        |> List.update_at(4, &break_entry(&1, :payload, ["publicKeySet"], :delete))

      conn = post_manifest(conn, org, product, entries)

      assert json_response(conn, 422) == %{
               "errors" => %{
                 "entries[0].payload" => ["is required"],
                 "entries[4].payload.publicKeySet.keys" => ["must be a list"]
               }
             }

      assert_nothing_imported()
    end

    test "an unknown format is refused", %{conn: conn, org: org, product: product} do
      conn = post_manifest(conn, org, product, manifest(), format: "spreadsheet")

      assert json_response(conn, 422) == %{"errors" => %{"format" => ["must be one of: microchip_trust_and_go, csv"]}}
      assert_nothing_imported()
    end

    test "the csv format needs the CSV sent as text/csv", %{conn: conn, org: org, product: product} do
      conn = post_manifest(conn, org, product, manifest(), format: "csv")

      assert json_response(conn, 422) == %{
               "errors" => %{"entries" => ["must be the devices CSV, sent as Content-Type: text/csv"]}
             }

      assert_nothing_imported()
    end

    test "tags that can't be tags are refused", %{conn: conn, org: org, product: product} do
      conn =
        conn
        |> put_req_header("tags", "has space")
        |> post_manifest(org, product, manifest())

      assert json_response(conn, 422) == %{"errors" => %{"tags" => ["tags cannot contain spaces"]}}
      assert_nothing_imported()
    end

    test "a body that isn't a list is refused", %{conn: conn, org: org, product: product} do
      for body <- [%{"header" => %{"uniqueId" => "SN1234"}}, "SN1234", 42] do
        conn = post_manifest(conn, org, product, body)

        assert json_response(conn, 422) == %{"errors" => %{"entries" => ["must be a JSON array of manifest entries"]}}
      end

      assert_nothing_imported()
    end

    test "an empty list is refused", %{conn: conn, org: org, product: product} do
      conn = post_manifest(conn, org, product, [])

      assert json_response(conn, 422) == %{"errors" => %{"entries" => ["must have at least one entry"]}}
      assert_nothing_imported()
    end
  end

  describe "export" do
    setup %{user: user, org: org, product: product, tmp_dir: tmp_dir} do
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      prod =
        Fixtures.device_fixture(org, product, firmware, %{
          identifier: "export-b",
          description: "In, prod",
          tags: ["prod"]
        })

      beta = Fixtures.device_fixture(org, product, firmware, %{identifier: "export-a", tags: ["beta"]})
      %{db_cert: db_cert} = Fixtures.device_certificate_fixture(prod, X509.PrivateKey.new_ec(:secp256r1))

      %{prod: prod, beta: beta, db_cert: db_cert}
    end

    test "sends every device as the devices CSV, sorted by identifier", %{conn: conn, org: org, product: product} do
      conn = get(conn, Routes.api_device_path(conn, :export, org.name, product.name))

      assert response_content_type(conn, :csv) =~ "text/csv"
      assert [~s(attachment; filename="#{product.name}-devices.csv")] == get_resp_header(conn, "content-disposition")

      assert parse_csv(response(conn, 200)) == [
               ["identifier", "description", "tags", "product", "org"],
               ["export-a", "", "beta", product.name, org.name],
               ["export-b", "In, prod", "prod", product.name, org.name]
             ]
    end

    test "answers a client that asks for CSV, with refusals as JSON", %{conn: conn, org: org, product: product} do
      conn = put_req_header(conn, "accept", "text/csv")
      path = Routes.api_device_path(conn, :export, org.name, product.name)

      assert [_header, ["export-a" | _], ["export-b" | _]] = conn |> get(path) |> response(200) |> parse_csv()

      refused = get(conn, path, %{include_certificates: "maybe"})
      assert response_content_type(refused, :json)

      assert %{"errors" => %{"detail" => "include_certificates must be true or false" <> _}} =
               json_response(refused, 422)

      # Every other route answers JSON only.
      assert_error_sent(406, fn -> get(conn, Routes.api_device_path(conn, :index, org.name, product.name)) end)
    end

    test "filters and sorts as the devices list does", %{conn: conn, org: org, product: product} do
      path = Routes.api_device_path(conn, :export, org.name, product.name)

      assert [_header, ["export-b" | _]] =
               conn |> get(path, %{filters: %{tags: "prod"}}) |> response(200) |> parse_csv()

      assert [_header, ["export-b" | _], ["export-a" | _]] =
               conn |> get(path, %{sort: "identifier", sort_direction: "desc"}) |> response(200) |> parse_csv()

      assert [_header, ["export-a" | _]] =
               conn
               |> get(path, %{filters: %{advanced_query: ~s(tags contains "beta")}})
               |> response(200)
               |> parse_csv()
    end

    test "adds each device's certificates when asked", %{conn: conn, org: org, product: product, db_cert: db_cert} do
      csv =
        conn
        |> get(Routes.api_device_path(conn, :export, org.name, product.name), %{include_certificates: "true"})
        |> response(200)

      assert [header, ["export-a" | a], ["export-b" | b]] = parse_csv(csv)
      assert List.last(header) == "certificates"
      assert List.last(a) == ""
      assert b |> List.last() |> X509.Certificate.from_pem!() |> X509.Certificate.to_der() == db_cert.der
    end

    test "refuses what it can't use with a 422", %{conn: conn, org: org, product: product} do
      path = Routes.api_device_path(conn, :export, org.name, product.name)

      assert %{"errors" => %{"detail" => "include_certificates must be true or false, got \"maybe\"."}} =
               conn |> get(path, %{include_certificates: "maybe"}) |> json_response(422)

      assert %{"errors" => %{"detail" => "filters[tag] is not a device filter." <> _}} =
               conn |> get(path, %{filters: %{tag: "prod"}}) |> json_response(422)

      assert %{"errors" => %{"detail" => "sort must be one of " <> _}} =
               conn |> get(path, %{sort: "inserted_at"}) |> json_response(422)

      assert %{"errors" => %{"detail" => "invalid advanced query: " <> _}} =
               conn |> get(path, %{filters: %{advanced_query: ~s(tags contains)}}) |> json_response(422)
    end
  end

  describe "bulk create devices from a devices CSV" do
    setup %{user: user, org: org, product: product, tmp_dir: tmp_dir} do
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      %{firmware: Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})}
    end

    test "creates each device with its description, tags and certificates", %{conn: conn, org: org, product: product} do
      certificate = X509.Certificate.self_signed(X509.PrivateKey.new_ec(:secp256r1), "/CN=csv-1")

      csv =
        csv([
          ["identifier", "description", "tags", "product", "org", "certificates"],
          ["csv-1", "Kitchen, left", "prod,eu", "elsewhere", "ignored", X509.Certificate.to_pem(certificate)],
          ["csv-2", "", "", "elsewhere", "ignored", ""]
        ])

      conn = post_csv(conn, org, product, csv)
      assert response(conn, 201) == ""

      eventually assert Repo.aggregate(Notification, :count) == 1
      assert %{"created" => 2, "failed" => 0, "format" => "csv"} = Repo.one!(Notification).metadata

      one = Device |> Repo.get_by!(identifier: "csv-1") |> Repo.preload(:device_certificates)
      assert %{description: "Kitchen, left", tags: ["prod", "eu"], product_id: product_id} = one
      assert product_id == product.id
      assert [%{der: der}] = one.device_certificates
      assert der == X509.Certificate.to_der(certificate)

      assert %{description: nil, tags: []} = Repo.get_by!(Device, identifier: "csv-2")
    end

    test "adds the tags header to each device's own tags", %{conn: conn, org: org, product: product} do
      conn =
        conn
        |> put_req_header("tags", "batch-7,prod")
        |> post_csv(org, product, csv([["identifier", "tags"], ["csv-tagged", "prod,eu"]]))

      assert response(conn, 201)

      eventually assert Repo.aggregate(Notification, :count) == 1
      assert Repo.get_by!(Device, identifier: "csv-tagged").tags == ["prod", "eu", "batch-7"]
    end

    test "counts a device that can't be created as failed", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware
    } do
      Fixtures.device_fixture(org, product, firmware, %{identifier: "csv-taken"})

      conn = post_csv(conn, org, product, csv([["identifier"], ["csv-taken"], ["csv-new"]]))
      assert response(conn, 201)

      eventually assert Repo.aggregate(Notification, :count) == 1
      assert %{"created" => 1, "failed" => 1} = Repo.one!(Notification).metadata
    end

    test "refuses a CSV it can't read, naming each problem", %{conn: conn, org: org, product: product} do
      assert %{"errors" => %{"header" => ["has columns an import doesn't read: colour. The columns are " <> _]}} =
               conn |> post_csv(org, product, csv([["identifier", "colour"], ["csv-1", "red"]])) |> json_response(422)

      rows = [["identifier", "tags", "certificates"], [" ", "prod", ""], ["csv-2", "a b", ""], ["csv-3", "", "nope"]]

      assert conn |> post_csv(org, product, csv(rows)) |> json_response(422) == %{
               "errors" => %{
                 "entries[0].identifier" => ["must not be empty"],
                 "entries[1].tags" => ["tags cannot contain spaces"],
                 "entries[2].certificates" => [
                   "has text that is neither a PEM certificate nor a JSON certificate record"
                 ]
               }
             }

      assert_nothing_imported()
    end

    test "lists the first 100 problems and counts the rest", %{conn: conn, org: org, product: product} do
      rows = [["identifier", "tags"] | Enum.map(1..150, &["csv-#{&1}", "a b"])]

      assert %{"errors" => errors} = conn |> post_csv(org, product, csv(rows)) |> json_response(422)

      assert map_size(errors) == 101
      assert errors["entries[0].tags"] == ["tags cannot contain spaces"]
      assert errors["entries[99].tags"] == ["tags cannot contain spaces"]
      refute Map.has_key?(errors, "entries[100].tags")
      assert errors["entries"] == ["has 50 more problems, not listed here"]

      assert_nothing_imported()
    end

    test "counts one problem past the first 100 as one", %{conn: conn, org: org, product: product} do
      rows = [["identifier", "tags"] | Enum.map(1..101, &["csv-#{&1}", "a b"])]

      assert %{"errors" => errors} = conn |> post_csv(org, product, csv(rows)) |> json_response(422)

      assert errors["entries"] == ["has 1 more problem, not listed here"]
      assert_nothing_imported()
    end

    test "refuses a CSV over 32 MB", %{conn: conn, org: org, product: product} do
      csv = "identifier\n" <> String.duplicate("a", 32_000_000)

      assert %{"errors" => %{"detail" => "A devices CSV can be at most 32 MB." <> _}} =
               conn |> post_csv(org, product, csv) |> json_response(413)

      assert_nothing_imported()
    end

    test "imports an export into another product as it was", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      firmware: firmware
    } do
      device = Fixtures.device_fixture(org, product, firmware, %{identifier: "rt-api", description: "Round, trip"})
      _ = Fixtures.device_certificate_fixture(device, X509.PrivateKey.new_ec(:secp256r1))

      exported =
        conn
        |> get(Routes.api_device_path(conn, :export, org.name, product.name), %{include_certificates: true})
        |> response(200)

      # Identifiers and certificates are unique across an instance, so the
      # device has to be gone, as it would be when moving to another instance.
      Repo.delete_all(Devices.DeviceCertificate)
      Repo.delete_all(Device)

      other_product = Fixtures.product_fixture(user, org, %{name: "Imported"})
      assert conn |> post_csv(org, other_product, exported) |> response(201)
      eventually assert Repo.aggregate(Notification, :count) == 1

      reexported =
        conn
        |> get(Routes.api_device_path(conn, :export, org.name, other_product.name), %{include_certificates: true})
        |> response(200)

      without_product = fn csv -> csv |> parse_csv() |> Enum.map(&List.delete_at(&1, 3)) end
      assert without_product.(reexported) == without_product.(exported)
    end
  end

  defp parse_csv(csv), do: NimbleCSV.RFC4180.parse_string(csv, skip_headers: false)

  defp csv(rows), do: rows |> NimbleCSV.RFC4180.dump_to_iodata() |> IO.iodata_to_binary()

  defp post_csv(conn, org, product, csv) do
    conn
    |> put_req_header("content-type", "text/csv")
    |> post(Routes.api_device_path(conn, :bulk_import, org.name, product.name), csv)
  end

  defp manifest() do
    "test/fixtures/devices_bulk_create/microchip_trust_and_go_manifest.json"
    |> File.read!()
    |> JSON.decode!()
  end

  defp post_manifest(conn, org, product, entries, opts \\ []) do
    format = Keyword.get(opts, :format, "microchip_trust_and_go")

    conn
    |> put_req_header("content-type", "application/json")
    |> then(&if(format, do: put_req_header(&1, "format", format), else: &1))
    |> post(Routes.api_device_path(conn, :bulk_import, org.name, product.name), JSON.encode!(entries))
  end

  defp break_entry(entry, :entry, keys, value), do: put_or_delete(entry, keys, value)

  defp break_entry(entry, :payload, keys, value) do
    update_payload(entry, &put_or_delete(&1, keys, value))
  end

  defp update_payload(entry, fun) do
    payload = entry["payload"] |> Base.decode64!(padding: false) |> JSON.decode!() |> fun.()
    Map.put(entry, "payload", payload |> JSON.encode!() |> Base.encode64(padding: false))
  end

  defp put_or_delete(map, keys, :delete), do: map |> pop_in(keys) |> elem(1)
  defp put_or_delete(map, keys, {:base64, raw}), do: put_in(map, keys, Base.encode64(raw, padding: false))
  defp put_or_delete(map, keys, value), do: put_in(map, keys, value)

  # The manifest is refused before the import starts, so there is no task to
  # wait for.
  defp assert_nothing_imported() do
    assert Repo.aggregate(Device, :count) == 0
    assert Repo.aggregate(Notification, :count) == 0
  end

  describe "index" do
    test "lists all devices for an org", %{conn: conn, user: user, tmp_dir: tmp_dir} do
      org = Fixtures.org_fixture(user, %{name: "AllTheBoops"})
      product = Fixtures.product_fixture(user, org, %{name: "auto_boops"})
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      device = Fixtures.device_fixture(org, product, firmware)

      conn = get(conn, Routes.api_device_path(conn, :index, org.name, product.name))

      assert json_response(conn, 200) == %{
               "data" => [
                 %{
                   "connection_status" => "not_seen",
                   "sleep" => nil,
                   "deleted" => false,
                   "deployment_group" => nil,
                   "description" => nil,
                   "firmware_metadata" => %{
                     "architecture" => "x86_64",
                     "author" => "me",
                     "description" => "D ",
                     "fwup_version" => "1.0.0",
                     "id" => device.firmware_metadata.id,
                     "misc" => nil,
                     "platform" => "platform",
                     "product" => "auto_boops",
                     "uuid" => firmware.uuid,
                     "vcs_identifier" => nil,
                     "version" => "1.0.0"
                   },
                   "identifier" => device.identifier,
                   "last_communication" => "never",
                   "managed_updates_allowed" => false,
                   "online" => "not_seen",
                   "org_name" => "AllTheBoops",
                   "product_name" => "auto_boops",
                   "tags" => ["beta", "beta-edge"],
                   "update_mode" => "automatic",
                   "updates_blocked_until" => nil,
                   "updates_enabled" => true,
                   "version" => "1.0.0"
                 }
               ],
               "pagination" => %{
                 "page_number" => 1,
                 "page_size" => 10,
                 "total_entries" => 1,
                 "total_pages" => 1
               }
             }

      assert Enum.find(conn.assigns.devices, fn %{identifier: identifier} ->
               device.identifier == identifier
             end)
    end

    test "includes deployment group information", %{conn: conn, user: user, tmp_dir: tmp_dir} do
      org = Fixtures.org_fixture(user, %{name: "DeployedOrg"})
      product = Fixtures.product_fixture(user, org, %{name: "deployed_product"})
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      device = Fixtures.device_fixture(org, product, firmware)
      deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user})

      {:ok, _device} =
        Devices.update_device(device, %{deployment_id: deployment_group.id})

      conn = get(conn, Routes.api_device_path(conn, :index, org.name, product.name))

      assert %{"data" => [device_data]} = json_response(conn, 200)
      assert device_data["identifier"] == device.identifier
      assert device_data["deployment_group"]["name"] == deployment_group.name
    end

    test "allows for page size and current page to be specified", %{conn: conn, user: user, tmp_dir: tmp_dir} do
      org = Fixtures.org_fixture(user, %{name: "DeployedOrg"})
      product = Fixtures.product_fixture(user, org, %{name: "deployed_product"})
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      for _ <- 1..20 do
        Fixtures.device_fixture(org, product, firmware)
      end

      conn = get(conn, Routes.api_device_path(conn, :index, org.name, product.name, %{pagination: %{page_size: 5}}))

      assert %{"pagination" => %{"total_entries" => 20, "page_size" => 5, "page_number" => 1, "total_pages" => 4}} =
               json_response(conn, 200)

      conn =
        get(
          conn,
          Routes.api_device_path(conn, :index, org.name, product.name, %{pagination: %{page_size: 10, page: 2}})
        )

      assert %{"pagination" => %{"total_entries" => 20, "page_size" => 10, "page_number" => 2, "total_pages" => 2}} =
               json_response(conn, 200)
    end

    test "allows for sorting to be specified", %{conn: conn, user: user, tmp_dir: tmp_dir} do
      org = Fixtures.org_fixture(user, %{name: "DeployedOrg"})
      product = Fixtures.product_fixture(user, org, %{name: "deployed_product"})
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      for num <- 1..20 do
        Fixtures.device_fixture(org, product, firmware, %{identifier: "sorting-#{num}"})
      end

      conn =
        get(
          conn,
          Routes.api_device_path(conn, :index, org.name, product.name, %{sort: "identifier", sort_direction: "asc"})
        )

      assert %{"data" => [first_device | _], "pagination" => %{"total_entries" => 20}} = json_response(conn, 200)
      assert first_device["identifier"] == "sorting-1"

      conn =
        get(
          conn,
          Routes.api_device_path(conn, :index, org.name, product.name, %{sort: "identifier", sort_direction: "desc"})
        )

      assert %{"data" => [first_device | _], "pagination" => %{"total_entries" => 20}} = json_response(conn, 200)
      assert first_device["identifier"] == "sorting-9"
    end

    test "allows for filtering: identifier", %{conn: conn, user: user, tmp_dir: tmp_dir} do
      org = Fixtures.org_fixture(user, %{name: "DeployedOrg"})
      product = Fixtures.product_fixture(user, org, %{name: "deployed_product"})
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      for num <- 1..20 do
        Fixtures.device_fixture(org, product, firmware, %{identifier: "identifier-filtering-#{num}"})
      end

      conn =
        get(
          conn,
          Routes.api_device_path(conn, :index, org.name, product.name, %{
            filters: %{identifier: "identifier-filtering-1"}
          })
        )

      assert %{"pagination" => %{"total_entries" => 11}} = json_response(conn, 200)
    end

    test "allows for filtering: connection", %{conn: conn, user: user, tmp_dir: tmp_dir} do
      org = Fixtures.org_fixture(user, %{name: "DeployedOrg"})
      product = Fixtures.product_fixture(user, org, %{name: "deployed_product"})
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      for _ <- 1..20 do
        Fixtures.device_fixture(org, product, firmware)
      end

      conn =
        get(
          conn,
          Routes.api_device_path(conn, :index, org.name, product.name, %{filters: %{connection: "not_seen"}})
        )

      assert %{"pagination" => %{"total_entries" => 20}} = json_response(conn, 200)
    end

    test "allows for filtering: health_status", %{conn: conn, user: user, tmp_dir: tmp_dir} do
      org = Fixtures.org_fixture(user, %{name: "DeployedOrg"})
      product = Fixtures.product_fixture(user, org, %{name: "deployed_product"})
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      for num <- 1..20 do
        Fixtures.device_fixture(org, product, firmware, %{identifier: "health-status-#{num}"})
      end

      conn =
        get(
          conn,
          Routes.api_device_path(conn, :index, org.name, product.name, %{filters: %{health_status: "unknown"}})
        )

      assert %{"pagination" => %{"total_entries" => 20}} = json_response(conn, 200)
    end

    # Pins are the web UI's, so the API ignores the web UI's Pinned only filter
    # as it does any other filter it can't apply.
    test "ignores the is_pinned filter", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      pinned = Fixtures.device_fixture(org, product, firmware)
      unpinned = Fixtures.device_fixture(org, product, firmware)
      {:ok, _} = Pinning.pin_device(user.id, pinned.id)

      conn =
        get(conn, Routes.api_device_path(conn, :index, org.name, product.name, %{filters: %{is_pinned: "true"}}))

      identifiers = json_response(conn, 200)["data"] |> Enum.map(& &1["identifier"]) |> Enum.sort()
      assert identifiers == Enum.sort([pinned.identifier, unpinned.identifier])
    end

    test "lists soft-deleted devices only when display_deleted asks", %{
      conn: conn,
      user: user,
      org: org,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      live = Fixtures.device_fixture(org, product, firmware, %{identifier: "kept-live"})

      {:ok, deleted} =
        org
        |> Fixtures.device_fixture(product, firmware, %{identifier: "kept-deleted"})
        |> Devices.update_device(%{deleted_at: DateTime.utc_now()})

      listed = fn params ->
        conn
        |> get(Routes.api_device_path(conn, :index, org.name, product.name, params))
        |> json_response(200)
        |> Map.fetch!("data")
        |> Enum.map(&{&1["identifier"], &1["deleted"]})
      end

      assert listed.(%{}) == [{live.identifier, false}]
      assert listed.(%{filters: %{display_deleted: "exclude"}}) == [{live.identifier, false}]

      assert listed.(%{filters: %{display_deleted: "include"}}) == [
               {deleted.identifier, true},
               {live.identifier, false}
             ]

      assert listed.(%{filters: %{display_deleted: "only"}}) == [{deleted.identifier, true}]
    end
  end

  describe "index: advanced query" do
    setup %{conn: conn, user: user, tmp_dir: tmp_dir} do
      org = Fixtures.org_fixture(user, %{name: "AdvancedQueryOrg"})
      product = Fixtures.product_fixture(user, org, %{name: "advanced_query_product"})
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      hot = Fixtures.device_fixture(org, product, firmware, %{identifier: "aq-hot", tags: ["prod"]})
      cool = Fixtures.device_fixture(org, product, firmware, %{identifier: "aq-cool", tags: ["staging"]})

      %{conn: conn, org: org, product: product, firmware: firmware, hot: hot, cool: cool}
    end

    defp index_identifiers(conn, org, product, query) do
      conn =
        get(
          conn,
          Routes.api_device_path(conn, :index, org.name, product.name, %{filters: %{advanced_query: query}})
        )

      json_response(conn, 200)["data"] |> Enum.map(& &1["identifier"]) |> Enum.sort()
    end

    test "filters on each device's latest custom health metric value", %{
      conn: conn,
      org: org,
      product: product,
      hot: hot,
      cool: cool
    } do
      # Only the latest reading per device counts: "cool" once ran hot, but its
      # latest reading is below the threshold.
      AdvancedQueryFixtures.save_metric(hot, "cpu_temp", 80.0, 10)
      AdvancedQueryFixtures.save_metric(hot, "cpu_temp", 40.0, 100)
      AdvancedQueryFixtures.save_metric(cool, "cpu_temp", 30.0, 10)
      AdvancedQueryFixtures.save_metric(cool, "cpu_temp", 90.0, 100)

      assert index_identifiers(conn, org, product, ~s|metric:cpu_temp > 50|) == ["aq-hot"]
      assert index_identifiers(conn, org, product, ~s|metric:cpu_temp <= 50|) == ["aq-cool"]
    end

    test "supports boolean expressions combining metrics and other columns", %{
      conn: conn,
      org: org,
      product: product,
      hot: hot,
      cool: cool
    } do
      AdvancedQueryFixtures.save_metric(hot, "battery_soc", 15.0, 10)
      AdvancedQueryFixtures.save_metric(cool, "battery_soc", 80.0, 10)

      assert index_identifiers(
               conn,
               org,
               product,
               ~s|metric:battery_soc < 20 and tags contains "prod"|
             ) == ["aq-hot"]

      assert index_identifiers(
               conn,
               org,
               product,
               ~s|metric:battery_soc < 20 or tags contains "staging"|
             ) == ["aq-cool", "aq-hot"]
    end

    test "exercises columns that need the extra joins", %{conn: conn, org: org, product: product} do
      # update_status compiles against the inflight_update binding; neither
      # device has an inflight update.
      assert index_identifiers(conn, org, product, ~s|update_status is "not updating"|) == ["aq-cool", "aq-hot"]
      assert index_identifiers(conn, org, product, ~s|update_status is "updating"|) == []
    end

    test "filters on alarms, in the query and as filters", %{conn: conn, org: org, product: product, hot: hot} do
      # The alarm filters correlate an EXISTS against `device_alarms` back to
      # the listed device by its `:device` binding.
      Fixtures.device_alarms_fixture(hot, %{"CableDown" => "no link on the cable"})

      assert index_identifiers(conn, org, product, ~s|alarm_status = "with"|) == ["aq-hot"]
      assert index_identifiers(conn, org, product, ~s|alarm_status = "without"|) == ["aq-cool"]

      for filters <- [%{alarm_status: "with"}, %{alarm: "CableDown"}] do
        conn = get(conn, Routes.api_device_path(conn, :index, org.name, product.name, %{filters: filters}))
        assert [%{"identifier" => "aq-hot"}] = json_response(conn, 200)["data"]
      end
    end

    test "treats non-query input as a free-text search", %{conn: conn, org: org, product: product} do
      assert index_identifiers(conn, org, product, "aq-ho") == ["aq-hot"]
    end

    test "lets `deleted` in the query control soft-deleted visibility", %{
      conn: conn,
      org: org,
      product: product,
      cool: cool
    } do
      {:ok, _} = Devices.update_device(cool, %{deleted_at: DateTime.utc_now()})

      assert index_identifiers(conn, org, product, ~s|deleted = "true"|) == ["aq-cool"]
      assert index_identifiers(conn, org, product, ~s|deleted = "false"|) == ["aq-hot"]
      # without the query, the default exclusion still applies
      conn = get(conn, Routes.api_device_path(conn, :index, org.name, product.name))
      assert json_response(conn, 200)["data"] |> Enum.map(& &1["identifier"]) == ["aq-hot"]
    end

    test "rejects an invalid query expression with the parse error", %{conn: conn, org: org, product: product} do
      conn =
        get(
          conn,
          Routes.api_device_path(conn, :index, org.name, product.name, %{
            filters: %{advanced_query: ~s|bogus_column = "x"|}
          })
        )

      assert %{"errors" => %{"detail" => detail}} = json_response(conn, 422)
      assert detail =~ "invalid advanced query"
      assert detail =~ "bogus_column"
    end
  end

  describe "index: pagination limits" do
    setup %{org: org, product: product, user: user, tmp_dir: tmp_dir} do
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      %{firmware: Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})}
    end

    test "lowers a page size over 100 to 100", %{conn: conn, org: org, product: product, firmware: firmware} do
      for _ <- 1..101, do: Fixtures.device_fixture(org, product, firmware)

      conn =
        get(conn, Routes.api_device_path(conn, :index, org.name, product.name, %{pagination: %{page_size: "100000"}}))

      assert %{"data" => data, "pagination" => pagination} = json_response(conn, 200)
      assert length(data) == 100
      assert pagination == %{"page_number" => 1, "page_size" => 100, "total_entries" => 101, "total_pages" => 2}

      conn =
        get(
          conn,
          Routes.api_device_path(conn, :index, org.name, product.name, %{pagination: %{page: 2, page_size: 1000}})
        )

      assert %{"data" => [_last], "pagination" => %{"page_number" => 2, "page_size" => 100, "total_pages" => 2}} =
               json_response(conn, 200)
    end

    test "uses the default page size when pagination is left out or empty", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware
    } do
      for _ <- 1..11, do: Fixtures.device_fixture(org, product, firmware)

      for params <- [%{}, %{pagination: %{page: "", page_size: ""}}] do
        conn = get(conn, Routes.api_device_path(conn, :index, org.name, product.name, params))

        assert %{"data" => data, "pagination" => %{"page_size" => 10, "total_pages" => 2}} = json_response(conn, 200)
        assert length(data) == 10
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
      test "refuses pagination[#{param}]=#{value} with a 422", %{conn: conn, org: org, product: product} do
        conn =
          get(
            conn,
            Routes.api_device_path(conn, :index, org.name, product.name, %{
              pagination: %{unquote(param) => unquote(value)}
            })
          )

        assert %{"errors" => %{"detail" => detail}} = json_response(conn, 422)
        assert detail =~ "pagination[#{unquote(param)}]"
        assert detail =~ inspect(unquote(value))
      end
    end

    test "refuses a pagination param that isn't an object", %{conn: conn, org: org, product: product} do
      conn = get(conn, Routes.api_device_path(conn, :index, org.name, product.name, %{pagination: "50"}))

      assert %{"errors" => %{"detail" => detail}} = json_response(conn, 422)
      assert detail =~ "pagination must be an object"
    end
  end

  describe "index: filter and sort params" do
    # A value each filter the web UI takes can be given.
    @usable_filters %{
      advanced_query: ~s|connection = "connected"|,
      alarm: "CableDown,Overheat",
      alarm_status: "with",
      connection: "connected,asleep",
      connection_type: "wifi",
      deployment_id: "-1",
      display_deleted: "include",
      firmware_validation_status: "validated",
      firmware_version: "1.0.0,Unknown",
      has_no_tags: "true",
      health_status: "healthy,warning",
      healthy: "true",
      identifier: "sn",
      is_pinned: "true",
      metrics_key: "cpu_temp",
      metrics_operator: "lt",
      metrics_value: "70.5",
      only_updating: "false",
      platform: "Unknown",
      reason: "failing",
      search: "sn",
      signer_ca: "1234",
      state: "attention",
      tags: "prod, beta",
      updates: "updating,penalty-box"
    }

    setup %{org: org, product: product, user: user, tmp_dir: tmp_dir} do
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      %{firmware: Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})}
    end

    defp list_devices(conn, org, product, params) do
      get(conn, Routes.api_device_path(conn, :index, org.name, product.name, params))
    end

    defp listed_identifiers(conn) do
      json_response(conn, 200)["data"] |> Enum.map(& &1["identifier"]) |> Enum.sort()
    end

    defp refusal(conn) do
      assert %{"errors" => %{"detail" => detail}} = json_response(conn, 422)
      detail
    end

    test "takes every filter the web UI takes", %{conn: conn, org: org, product: product} do
      assert Enum.sort(Map.keys(@usable_filters)) == Enum.sort(Map.keys(DeviceFiltering.default_filters()))

      for {key, value} <- @usable_filters do
        conn = list_devices(conn, org, product, %{filters: %{key => value}})
        assert json_response(conn, 200)["data"] == [], "filters[#{key}]=#{value}"
      end

      conn = list_devices(conn, org, product, %{filters: @usable_filters})
      assert json_response(conn, 200)["data"] == []
    end

    test "takes each choice a filter lists", %{conn: conn, org: org, product: product} do
      for key <- Map.keys(DeviceFiltering.default_filters()),
          value <- DeviceFiltering.filter_values(key) || [] do
        conn = list_devices(conn, org, product, %{filters: %{key => value}})
        assert json_response(conn, 200)["data"] == [], "filters[#{key}]=#{value}"
      end
    end

    test "refuses a key that isn't a filter, naming the filters", %{conn: conn, org: org, product: product} do
      # `inserted_at` names an atom the server has, and the last names none.
      for key <- ["tag", "inserted_at", "no_such_filter_#{System.unique_integer([:positive])}"] do
        detail = conn |> list_devices(org, product, %{filters: %{key => "prod"}}) |> refusal()

        assert detail =~ "filters[#{key}] is not a device filter"
        assert detail =~ "advanced_query, alarm, alarm_status"
      end
    end

    for {key, value, message} <- [
          {"has_no_tags", "maybe", "must be true or false"},
          {"only_updating", "yes", "must be true or false"},
          {"connection", "online", "must be one or more of connected, offline, asleep"},
          {"health_status", "healthy,sickly", "must be one or more of healthy, warning"},
          {"state", "asleep", "must be one of attention, online, updating, offline"},
          # There's no Outliers state: devices unlike their peers are the
          # peers reason, and its metric families aren't reasons.
          {"state", "outliers", "must be one of attention, online, updating, offline"},
          {"reason", "memory", "must be one of unhealthy, failing, anomaly, peers"},
          {"reason", "broken", "must be one of unhealthy, failing, anomaly, peers"},
          # Not being seen is a connection filter, not a reason.
          {"reason", "not_seen", "must be one of unhealthy, failing, anomaly, peers"},
          {"display_deleted", "everything", "must be one of exclude, include, only"},
          {"metrics_operator", "eq", "must be one of gt, lt"},
          {"metrics_value", "hot", "must be a number"},
          {"deployment_id", "abc", "must be a deployment group's ID"},
          {"deployment_id", "0", "must be a deployment group's ID"},
          {"deployment_id", "99999999999999999999", "must be a deployment group's ID"},
          {"tags", "has space", "tags cannot contain spaces"}
        ] do
      test "refuses filters[#{key}]=#{value} with a 422", %{conn: conn, org: org, product: product} do
        detail = conn |> list_devices(org, product, %{filters: %{unquote(key) => unquote(value)}}) |> refusal()

        assert detail =~ "filters[#{unquote(key)}] #{unquote(message)}"
        assert detail =~ inspect(unquote(value))
      end
    end

    test "refuses a filter value that isn't a string", %{conn: conn, org: org, product: product} do
      detail = conn |> list_devices(org, product, %{filters: %{identifier: %{nested: "sn"}}}) |> refusal()

      assert detail =~ "filters[identifier] must be a string"
    end

    test "refuses filters that aren't an object", %{conn: conn, org: org, product: product} do
      detail = conn |> list_devices(org, product, %{filters: "prod"}) |> refusal()

      assert detail =~ "filters must be an object"
    end

    test "an empty value leaves its filter unset", %{conn: conn, org: org, product: product, firmware: firmware} do
      device = Fixtures.device_fixture(org, product, firmware)

      conn = list_devices(conn, org, product, %{filters: %{has_no_tags: "", state: "", deployment_id: ""}})

      assert listed_identifiers(conn) == [device.identifier]
    end

    test "only_updating=true lists only devices installing an update", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware
    } do
      updating = Fixtures.device_fixture(org, product, firmware)
      idle = Fixtures.device_fixture(org, product, firmware)
      {:ok, _} = Fixtures.inflight_update(updating, firmware)

      conn = list_devices(conn, org, product, %{filters: %{only_updating: "true"}})
      assert listed_identifiers(conn) == [updating.identifier]

      conn = list_devices(conn, org, product, %{filters: %{only_updating: "false"}})
      assert listed_identifiers(conn) == Enum.sort([updating.identifier, idle.identifier])
    end

    test "has_no_tags=false doesn't filter", %{conn: conn, org: org, product: product, firmware: firmware} do
      tagged = Fixtures.device_fixture(org, product, firmware, %{tags: ["prod"]})
      untagged = Fixtures.device_fixture(org, product, firmware, %{tags: []})

      conn = list_devices(conn, org, product, %{filters: %{has_no_tags: "false"}})
      assert listed_identifiers(conn) == Enum.sort([tagged.identifier, untagged.identifier])

      conn = list_devices(conn, org, product, %{filters: %{has_no_tags: "true"}})
      assert listed_identifiers(conn) == [untagged.identifier]
    end

    test "deployment_id=-1 lists devices in no deployment group, as in the web UI", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware,
      user: user
    } do
      deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user})
      grouped = Fixtures.device_fixture(org, product, firmware, %{deployment_id: deployment_group.id})
      ungrouped = Fixtures.device_fixture(org, product, firmware)

      conn = list_devices(conn, org, product, %{filters: %{deployment_id: "-1"}})
      assert listed_identifiers(conn) == [ungrouped.identifier]

      conn = list_devices(conn, org, product, %{filters: %{deployment_id: to_string(deployment_group.id)}})
      assert listed_identifiers(conn) == [grouped.identifier]
    end

    test "sorts by each field it documents, either way", %{conn: conn, org: org, product: product} do
      for field <- DeviceFiltering.sort_fields(), direction <- ["asc", "desc"] do
        conn = list_devices(conn, org, product, %{sort: field, sort_direction: direction})
        assert json_response(conn, 200)["data"] == [], "sort=#{field}&sort_direction=#{direction}"
      end
    end

    test "sorts by identifier when given only a direction", %{
      conn: conn,
      org: org,
      product: product,
      firmware: firmware
    } do
      Fixtures.device_fixture(org, product, firmware, %{identifier: "sort-a"})
      Fixtures.device_fixture(org, product, firmware, %{identifier: "sort-b"})

      conn = list_devices(conn, org, product, %{sort_direction: "desc"})

      assert json_response(conn, 200)["data"] |> Enum.map(& &1["identifier"]) == ["sort-b", "sort-a"]
    end

    test "refuses a sort field it doesn't document, naming the fields", %{conn: conn, org: org, product: product} do
      # `inserted_at` names an atom the server has, and the last names none.
      for field <- ["inserted_at", "no_such_field_#{System.unique_integer([:positive])}"] do
        detail = conn |> list_devices(org, product, %{sort: field}) |> refusal()

        assert detail =~ "sort must be one of identifier, connection_established_at, connection_last_seen_at, tags"
        assert detail =~ inspect(field)
      end
    end

    test "refuses a sort direction other than asc or desc", %{conn: conn, org: org, product: product} do
      detail = conn |> list_devices(org, product, %{sort: "identifier", sort_direction: "up"}) |> refusal()

      assert detail =~ ~s|sort_direction must be asc or desc, got "up"|
    end
  end

  describe "show" do
    test "device that the user has access to, using nested url", %{
      conn: conn,
      user: user,
      org: org,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      device = Fixtures.device_fixture(org, product, firmware)

      conn =
        get(conn, Routes.api_device_path(conn, :show, org.name, product.name, device.identifier))

      assert json_response(conn, 200)["data"]

      assert json_response(conn, 200)["data"]["identifier"] == device.identifier
    end

    test "says when a sleeping device is due back", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      wake_at = DateTime.add(DateTime.utc_now(), 5, :minute)
      {:ok, connection} = Connections.device_connecting(org.id, product.id, device.id)
      :ok = Connections.device_leaving(connection.id, :light_sleep, wake_at)
      :ok = Connections.device_disconnected(connection.id)

      conn = get(conn, Routes.api_device_path(conn, :show, org.name, product.name, device.identifier))

      assert %{"state" => "asleep", "mode" => "light", "expected_wake_at" => expected_wake_at} =
               json_response(conn, 200)["data"]["sleep"]

      assert {:ok, ^wake_at, 0} = DateTime.from_iso8601(expected_wake_at)
    end

    test "has no sleep for a device that is not asleep", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      conn = get(conn, Routes.api_device_path(conn, :show, org.name, product.name, device.identifier))

      assert %{"sleep" => nil} = json_response(conn, 200)["data"]
    end

    test "device that the user does not have access to, using nested url", %{
      conn: conn,
      user: user,
      org: org
    } do
      product = Fixtures.product_fixture(user, org)

      assert_error_sent(404, fn ->
        get(conn, Routes.api_device_path(conn, :show, org.name, product.name, "abcd"))
      end)
      |> assert_authorization_error(404)
    end

    test "device that the user has access to, using short url", %{
      conn: conn,
      user: user,
      org: org,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      device = Fixtures.device_fixture(org, product, firmware)

      conn =
        get(conn, Routes.api_device_path(conn, :show, device.identifier))

      assert json_response(conn, 200)["data"]

      assert json_response(conn, 200)["data"]["identifier"] == device.identifier
    end

    test "device that the user does not have access to, using short url", %{conn: conn} do
      assert_error_sent(404, fn ->
        get(conn, Routes.api_device_path(conn, :show, "abcd"))
      end)
      |> assert_authorization_error(404)
    end

    test "device from another product in the same org, using nested url", %{
      conn: conn,
      user: user,
      org: org,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org, %{name: "Owning"})
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      sibling = Fixtures.product_fixture(user, org, %{name: "Sibling"})

      assert_error_sent(404, fn ->
        get(conn, Routes.api_device_path(conn, :show, org.name, sibling.name, device.identifier))
      end)
      |> assert_authorization_error(404)
    end

    test "short url resolves a device even when the org has other products", %{
      conn: conn,
      user: user,
      org: org,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org, %{name: "Owning"})
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      # No product in this URL, so nothing to scope to. Guards the conditional
      # in Devices.scope_to_product/2.
      _sibling = Fixtures.product_fixture(user, org, %{name: "Sibling"})

      conn = get(conn, Routes.api_device_path(conn, :show, device.identifier))

      assert json_response(conn, 200)["data"]["identifier"] == device.identifier
    end

    test "deleted device can be queried", %{
      conn: conn,
      user: user,
      org: org,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      {:ok, device} =
        Fixtures.device_fixture(org, product, firmware)
        |> Devices.update_device(%{deleted_at: DateTime.utc_now()})

      conn =
        get(conn, Routes.api_device_path(conn, :show, device.identifier))

      assert json_response(conn, 200)["data"]

      assert json_response(conn, 200)["data"]["identifier"] == device.identifier
    end

    test "device indicates if it has been deleted", %{
      conn: conn,
      user: user,
      org: org,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      {:ok, device} =
        Fixtures.device_fixture(org, product, firmware)
        |> Devices.update_device(%{deleted_at: DateTime.utc_now()})

      conn =
        get(conn, Routes.api_device_path(conn, :show, device.identifier))

      assert json_response(conn, 200)["data"]

      assert json_response(conn, 200)["data"]["deleted"] == true

      {:ok, device} = Devices.update_device(device, %{deleted_at: nil})

      conn =
        get(conn, Routes.api_device_path(conn, :show, device.identifier))

      assert json_response(conn, 200)["data"]["deleted"] == false
    end
  end

  describe "delete devices" do
    test "deletes chosen device", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      to_delete = Fixtures.device_fixture(org, product, firmware)

      # fully load all the associations
      to_delete = Devices.get_complete_device(to_delete.id)

      conn =
        delete(
          conn,
          Routes.api_device_path(conn, :delete, org.name, product.name, to_delete.identifier)
        )

      assert response(conn, 204)
    end

    test "does not have required role to delete chosen device", %{
      conn: conn,
      user: user,
      conn2: other_user_conn,
      org: org,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      to_delete = Fixtures.device_fixture(org, product, firmware)

      # fully load all the associations
      to_delete = Devices.get_complete_device(to_delete.id)

      assert_error_sent(404, fn ->
        delete(
          other_user_conn,
          Routes.api_device_path(conn, :delete, org.name, product.name, to_delete.identifier)
        )
      end)
      |> assert_authorization_error(404)
    end
  end

  describe "update devices" do
    test "updates chosen device", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user})
      device = Fixtures.device_fixture(org, product, firmware)

      {:ok, device} =
        Devices.update_device(device, %{deployment_id: deployment_group.id})

      conn =
        put(
          conn,
          Routes.api_device_path(conn, :update, org.name, product.name, device.identifier),
          %{
            tags: ["a", "b", "c", "d"]
          }
        )

      assert json_response(conn, 201)["data"]

      conn =
        get(
          conn,
          Routes.api_device_path(conn, :show, org.name, product.name, device.identifier)
        )

      assert json_response(conn, 200)
      assert conn.assigns.device.tags == ["a", "b", "c", "d"]
    end

    # `Device.changeset/2` casts the org, product and deployment group, so an
    # update passing the body straight through could move a device into
    # another org or onto another org's deployment group.
    # `deployment_group_id` and `updates_enabled` were documented here once but
    # never saved.
    test "ignores fields a caller may not set, from a device object or the top level", %{
      conn: conn,
      user: user,
      org: org,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org)
      device = firmware_device_fixture(user, org, product, tmp_dir)

      other_user = Fixtures.user_fixture()
      other_org = Fixtures.org_fixture(other_user)
      other_product = Fixtures.product_fixture(other_user, other_org)
      other_org_key = Fixtures.org_key_fixture(other_org, other_user, tmp_dir)
      other_firmware = Fixtures.firmware_fixture(other_org_key, other_product, %{dir: tmp_dir})
      other_deployment_group = Fixtures.deployment_group_fixture(other_firmware, %{user: other_user})

      for {shape, wrap} <- body_shapes() do
        params = %{
          description: "still mine, #{shape}",
          org_id: other_org.id,
          product_id: other_product.id,
          deployment_id: other_deployment_group.id,
          deployment_group_id: other_deployment_group.id,
          updates_enabled: false
        }

        conn
        |> put(Routes.api_device_path(conn, :update, org.name, product.name, device.identifier), wrap.(params))
        |> json_response(201)

        device = Repo.reload(device)
        assert device.description == "still mine, #{shape}"
        assert device.org_id == org.id
        assert device.product_id == product.id
        assert is_nil(device.deployment_id)
        assert device.update_mode == :automatic
      end
    end

    test "updates the device in the documented example", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      tmp_dir: tmp_dir
    } do
      device = firmware_device_fixture(user, org, product, tmp_dir)
      %{"device" => fields} = example = DeviceSchemas.DeviceUpdateRequest.schema().example

      conn
      |> put(Routes.api_device_path(conn, :update, org.name, product.name, device.identifier), example)
      |> json_response(201)

      device = Repo.reload(device)
      assert device.description == fields["description"]
      assert device.tags == fields["tags"]
      assert to_string(device.update_mode) == fields["update_mode"]
      assert device.managed_updates_allowed == fields["managed_updates_allowed"]
    end

    test "saves each documented field, from a device object or the top level", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      tmp_dir: tmp_dir
    } do
      device = firmware_device_fixture(user, org, product, tmp_dir)
      path = Routes.api_device_path(conn, :update, org.name, product.name, device.identifier)

      for {shape, wrap} <- body_shapes() do
        fields = %{
          description: "on the bench, #{shape}",
          tags: ["bench", to_string(shape)],
          update_mode: "off",
          connecting_code: "IO.puts(:#{shape})"
        }

        conn |> put(path, wrap.(fields)) |> json_response(201)

        device = Repo.reload(device)
        assert device.description == "on the bench, #{shape}"
        assert device.tags == ["bench", to_string(shape)]
        assert device.update_mode == :off
        assert device.connecting_code == "IO.puts(:#{shape})"
      end
    end

    test "allows and forbids the device managing its own updates, auditing each change", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      tmp_dir: tmp_dir
    } do
      device = firmware_device_fixture(user, org, product, tmp_dir)
      refute device.managed_updates_allowed
      path = Routes.api_device_path(conn, :update, org.name, product.name, device.identifier)

      data = conn |> put(path, %{managed_updates_allowed: true}) |> json_response(201) |> Map.fetch!("data")
      assert data["managed_updates_allowed"] == true
      assert Repo.reload(device).managed_updates_allowed

      conn |> put(path, %{device: %{managed_updates_allowed: false}}) |> json_response(201)
      refute Repo.reload(device).managed_updates_allowed

      descriptions = device |> AuditLogs.logs_for() |> Enum.map(& &1.description)
      assert "User #{user.name} allowed device-managed updates for device #{device.identifier}" in descriptions
      assert "User #{user.name} disallowed device-managed updates for device #{device.identifier}" in descriptions
    end

    test "writes no managed_updates_allowed audit entry when it doesn't change", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      tmp_dir: tmp_dir
    } do
      device = firmware_device_fixture(user, org, product, tmp_dir)
      refute device.managed_updates_allowed

      conn
      |> put(Routes.api_device_path(conn, :update, org.name, product.name, device.identifier), %{
        managed_updates_allowed: false
      })
      |> json_response(201)

      refute device |> AuditLogs.logs_for() |> Enum.any?(&(&1.description =~ "device-managed updates"))
    end

    test "refuses a managed_updates_allowed that isn't a boolean, and changes nothing", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      tmp_dir: tmp_dir
    } do
      device = firmware_device_fixture(user, org, product, tmp_dir)

      assert conn
             |> put(Routes.api_device_path(conn, :update, org.name, product.name, device.identifier), %{
               description: "changed",
               managed_updates_allowed: "sometimes"
             })
             |> json_response(422) ==
               %{"errors" => %{"detail" => ~s(managed_updates_allowed must be true or false, got "sometimes".)}}

      assert Repo.reload(device).description == device.description
      assert AuditLogs.logs_for(device) == []
    end

    test "saves the other fields only if managed_updates_allowed is saved too", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      tmp_dir: tmp_dir
    } do
      device = firmware_device_fixture(user, org, product, tmp_dir)

      expect(Updates, :set_managed_updates_allowed, fn device, true, _user ->
        changeset =
          device
          |> Ecto.Changeset.change()
          |> Ecto.Changeset.add_error(:managed_updates_allowed, "could not be saved")

        {:error, :update_with_audit, changeset, %{}}
      end)

      assert conn
             |> put(Routes.api_device_path(conn, :update, org.name, product.name, device.identifier), %{
               description: "changed",
               managed_updates_allowed: true
             })
             |> json_response(422) ==
               %{"errors" => %{"managed_updates_allowed" => ["could not be saved"]}}

      assert Repo.reload(device).description == device.description
      assert AuditLogs.logs_for(device) == []
    end

    test "moving to automatic resets the update attempts, audits the mode, and tells the orchestrator after the commit",
         %{conn: conn, user: user, org: org, product: product, tmp_dir: tmp_dir} do
      device = deployed_device_fixture(user, org, product, tmp_dir, %{update_mode: :off})
      failure = Fixtures.ended_update_attempt(device, :failed, DateTime.add(DateTime.utc_now(), -60, :second))

      # The orchestrator reads the device from the database when it is told, so
      # telling it before the commit would have it find the device still off.
      expect(DeploymentOrchestratorEvents, :device_updated, fn told ->
        refute Repo.in_transaction?()
        assert told.id == device.id
        assert told.update_mode == :automatic
        :ok
      end)

      data =
        conn
        |> put(Routes.api_device_path(conn, :update, org.name, product.name, device.identifier), %{
          device: %{update_mode: "automatic"}
        })
        |> json_response(201)
        |> Map.fetch!("data")

      assert data["update_mode"] == "automatic"

      device = Repo.reload(device)
      assert device.update_mode == :automatic
      assert DateTime.after?(device.update_attempts_reset_at, failure.ended_at)

      descriptions = device |> AuditLogs.logs_for() |> Enum.map(& &1.description)
      assert "User #{user.name} set the update mode for device #{device.identifier} to automatic" in descriptions
    end

    test "moving out of automatic audits the mode and leaves the orchestrator alone", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      tmp_dir: tmp_dir
    } do
      device = deployed_device_fixture(user, org, product, tmp_dir, %{update_mode: :automatic})
      reject(DeploymentOrchestratorEvents, :device_updated, 1)

      conn
      |> put(Routes.api_device_path(conn, :update, org.name, product.name, device.identifier), %{
        update_mode: "device_managed"
      })
      |> json_response(201)

      assert Repo.reload(device).update_mode == :device_managed

      descriptions = device |> AuditLogs.logs_for() |> Enum.map(& &1.description)
      assert "User #{user.name} set the update mode for device #{device.identifier} to device_managed" in descriptions
    end

    test "writes no update mode audit entry, and tells the orchestrator nothing, when the mode doesn't change", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      tmp_dir: tmp_dir
    } do
      device = deployed_device_fixture(user, org, product, tmp_dir, %{update_mode: :automatic})
      reject(DeploymentOrchestratorEvents, :device_updated, 1)

      conn
      |> put(Routes.api_device_path(conn, :update, org.name, product.name, device.identifier), %{
        update_mode: "automatic"
      })
      |> json_response(201)

      refute device |> AuditLogs.logs_for() |> Enum.any?(&(&1.description =~ "update mode"))
    end

    test "refuses an update_mode that isn't a mode, and changes nothing", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      tmp_dir: tmp_dir
    } do
      device = firmware_device_fixture(user, org, product, tmp_dir)
      path = Routes.api_device_path(conn, :update, org.name, product.name, device.identifier)

      assert conn |> put(path, %{description: "changed", update_mode: "sometimes"}) |> json_response(422) ==
               %{"errors" => %{"update_mode" => ["is invalid"]}}

      assert conn |> put(path, %{description: "changed", update_mode: nil}) |> json_response(422) ==
               %{"errors" => %{"update_mode" => ["can't be blank"]}}

      device = Repo.reload(device)
      assert device.description != "changed"
      assert device.update_mode == :automatic
      assert AuditLogs.logs_for(device) == []
    end

    test "saves the other fields only if the update mode is saved too", %{
      conn: conn,
      user: user,
      org: org,
      product: product,
      tmp_dir: tmp_dir
    } do
      device = deployed_device_fixture(user, org, product, tmp_dir, %{update_mode: :off})
      reject(DeploymentOrchestratorEvents, :device_updated, 1)

      expect(Updates, :save_update_mode, fn device, :automatic, _user ->
        changeset =
          device
          |> Ecto.Changeset.change()
          |> Ecto.Changeset.add_error(:update_mode, "could not be saved")

        {:error, :update_with_audit, changeset, %{}}
      end)

      assert conn
             |> put(Routes.api_device_path(conn, :update, org.name, product.name, device.identifier), %{
               description: "changed",
               update_mode: "automatic"
             })
             |> json_response(422) ==
               %{"errors" => %{"update_mode" => ["could not be saved"]}}

      device = Repo.reload(device)
      assert device.description != "changed"
      assert device.update_mode == :off
      assert AuditLogs.logs_for(device) == []
    end
  end

  describe "authenticate devices" do
    test "valid certificate", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      device = Fixtures.device_fixture(org, product, firmware)
      %{cert: ca, key: ca_key} = Fixtures.ca_certificate_fixture(org)

      cert =
        X509.PrivateKey.new_ec(:secp256r1)
        |> X509.PublicKey.derive()
        |> X509.Certificate.new("CN=#{device.identifier}", ca, ca_key)

      _device_certificate = Fixtures.device_certificate_fixture(device, cert)

      cert64 =
        cert
        |> X509.Certificate.to_pem()
        |> Base.encode64()

      conn =
        post(conn, Routes.api_device_path(conn, :auth, org.name, product.name), %{
          "certificate" => cert64
        })

      assert json_response(conn, 200)["data"]
    end

    test "refuses a device in another of the org's products", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      other_product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, other_product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, other_product, firmware)
      cert64 = device_cert64(org, device)

      conn = post(conn, Routes.api_device_path(conn, :auth, org.name, product.name), %{"certificate" => cert64})
      assert Jason.decode!(response(conn, 403)) == %{"status" => "Unauthorized"}

      conn = post(conn, Routes.api_device_path(conn, :auth, org.name, other_product.name), %{"certificate" => cert64})
      assert json_response(conn, 200)["data"]["identifier"] == device.identifier
    end

    test "a product API key doesn't match a device in another of the org's products",
         %{user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      other_product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, other_product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, other_product, firmware)
      cert64 = device_cert64(org, device)

      {:ok, _api_key, token} = ApiKeys.create(product, user, %{"name" => "CI", "role" => "view"})
      conn = build_auth_conn(token)

      conn = post(conn, Routes.api_device_path(conn, :auth, org.name, product.name), %{"certificate" => cert64})
      assert Jason.decode!(response(conn, 403)) == %{"status" => "Unauthorized"}
    end

    test "an unknown certificate gets the same 403", %{conn: conn, user: user, org: org} do
      product = Fixtures.product_fixture(user, org)
      %{cert: ca, key: ca_key} = Fixtures.ca_certificate_fixture(org)

      cert64 =
        X509.PrivateKey.new_ec(:secp256r1)
        |> X509.PublicKey.derive()
        |> X509.Certificate.new("CN=unknown", ca, ca_key)
        |> X509.Certificate.to_pem()
        |> Base.encode64()

      conn = post(conn, Routes.api_device_path(conn, :auth, org.name, product.name), %{"certificate" => cert64})
      assert Jason.decode!(response(conn, 403)) == %{"status" => "Unauthorized"}
    end

    test "a body without a certificate is a 422", %{conn: conn, user: user, org: org} do
      product = Fixtures.product_fixture(user, org)
      path = Routes.api_device_path(conn, :auth, org.name, product.name)

      for body <- [%{}, %{"certificate" => 42}, %{"cert" => "abc"}] do
        assert json_response(post(conn, path, body), 422) == %{
                 "errors" => %{"certificate" => ["must be a base64-encoded PEM certificate"]}
               }
      end
    end
  end

  defp device_cert64(org, device) do
    %{cert: ca, key: ca_key} = Fixtures.ca_certificate_fixture(org)

    cert =
      X509.PrivateKey.new_ec(:secp256r1)
      |> X509.PublicKey.derive()
      |> X509.Certificate.new("CN=#{device.identifier}", ca, ca_key)

    _device_certificate = Fixtures.device_certificate_fixture(device, cert)

    cert |> X509.Certificate.to_pem() |> Base.encode64()
  end

  describe "upgrade firmware" do
    test "pushing new firmware to a device", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware_one = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      firmware_two = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      device = Fixtures.device_fixture(org, product, firmware_one)

      Phoenix.PubSub.subscribe(NervesHub.PubSub, "device:#{device.id}")

      url = Routes.api_device_path(conn, :upgrade, org.name, product.name, device.identifier)
      conn = post(conn, url, %{"uuid" => firmware_two.uuid})

      assert response(conn, 204)
      assert_broadcast("update", %{})
    end
  end

  describe "clear penalty box" do
    test "success, with nested url", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      {:ok, device} = Devices.update_device(device, %{updates_blocked_until: DateTime.utc_now()})

      conn =
        delete(
          conn,
          Routes.api_device_path(conn, :penalty, org.name, product.name, device.identifier)
        )

      assert response(conn, 204)

      assert device.updates_blocked_until
      device = Repo.reload(device)
      refute device.updates_blocked_until
    end

    test "auth failure, with nested url", %{conn2: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      {:ok, device} = Devices.update_device(device, %{updates_blocked_until: DateTime.utc_now()})

      assert_error_sent(404, fn ->
        delete(
          conn,
          Routes.api_device_path(conn, :penalty, org.name, product.name, device.identifier)
        )
      end)
      |> assert_authorization_error(404)
    end

    test "success, with short url", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      {:ok, device} = Devices.update_device(device, %{updates_blocked_until: DateTime.utc_now()})

      conn =
        delete(
          conn,
          Routes.api_device_path(conn, :penalty, device.identifier)
        )

      assert response(conn, 204)

      assert device.updates_blocked_until
      device = Repo.reload(device)
      refute device.updates_blocked_until
    end

    test "auth failure, with short url", %{conn2: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      {:ok, device} = Devices.update_device(device, %{updates_blocked_until: DateTime.utc_now()})

      assert_error_sent(404, fn ->
        delete(
          conn,
          Routes.api_device_path(conn, :penalty, device.identifier)
        )
      end)
      |> assert_authorization_error(404)
    end
  end

  describe "reboot" do
    test "success, with nested url", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      conn =
        post(
          conn,
          Routes.api_device_path(conn, :reboot, org.name, product.name, device.identifier)
        )

      assert response(conn, 204)
    end

    test "auth failure, with nested url", %{conn2: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      assert_error_sent(404, fn ->
        post(
          conn,
          Routes.api_device_path(conn, :reboot, org.name, product.name, device.identifier)
        )
      end)
      |> assert_authorization_error(404)
    end

    test "success, with short url", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      conn = post(conn, Routes.api_device_path(conn, :reboot, device.identifier))

      assert response(conn, 204)
    end

    test "auth failure, with short url", %{conn2: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      assert_error_sent(404, fn ->
        post(
          conn,
          Routes.api_device_path(conn, :reconnect, device.identifier)
        )
      end)
      |> assert_authorization_error(404)
    end
  end

  describe "a member with a custom role" do
    setup %{user: user, user2: user2, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)
      role = Fixtures.org_role_fixture(org, %{permissions: ["device:reboot"]})
      {:ok, _} = Accounts.add_org_user(org, user2, %{org_role_id: role.id})

      %{device: device, product: product}
    end

    test "can do what the role grants, with the short url", %{conn2: conn, device: device} do
      assert response(post(conn, Routes.api_device_path(conn, :reboot, device.identifier)), 204)

      assert_error_sent(401, fn ->
        post(conn, Routes.api_device_path(conn, :reconnect, device.identifier))
      end)
    end

    test "can do what the role grants, with the nested url", %{conn2: conn, org: org, product: product, device: device} do
      assert response(
               post(conn, Routes.api_device_path(conn, :reboot, org.name, product.name, device.identifier)),
               204
             )

      assert_error_sent(401, fn ->
        post(conn, Routes.api_device_path(conn, :reconnect, org.name, product.name, device.identifier))
      end)
    end

    test "can read the device", %{conn2: conn, device: device} do
      assert json_response(get(conn, Routes.api_device_path(conn, :show, device.identifier)), 200)
    end
  end

  describe "a member limited to tagged devices" do
    setup %{user: user, user2: user2, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      visible = Fixtures.device_fixture(org, product, firmware, %{tags: ["support"]})
      hidden = Fixtures.device_fixture(org, product, firmware, %{tags: ["production"]})

      role =
        Fixtures.org_role_fixture(org, %{device_tags: ["support"], permissions: ["device:update", "device:reboot"]})

      {:ok, _} = Accounts.add_org_user(org, user2, %{org_role_id: role.id})

      %{product: product, visible: visible, hidden: hidden}
    end

    test "lists only the devices the role's tags match", %{conn2: conn, org: org, product: product, visible: visible} do
      conn = get(conn, Routes.api_device_path(conn, :index, org.name, product.name))

      assert [%{"identifier" => identifier}] = json_response(conn, 200)["data"]
      assert identifier == visible.identifier
    end

    test "exports only the devices the role's tags match", %{conn2: conn, org: org, product: product, visible: visible} do
      csv = conn |> get(Routes.api_device_path(conn, :export, org.name, product.name)) |> response(200)

      assert [_header, [identifier | _]] = NimbleCSV.RFC4180.parse_string(csv, skip_headers: false)
      assert identifier == visible.identifier
    end

    test "can't reach any other device", %{conn2: conn, org: org, product: product, visible: visible, hidden: hidden} do
      assert response(post(conn, Routes.api_device_path(conn, :reboot, visible.identifier)), 204)

      assert_error_sent(404, fn -> get(conn, Routes.api_device_path(conn, :show, hidden.identifier)) end)

      assert_error_sent(404, fn ->
        post(conn, Routes.api_device_path(conn, :reboot, org.name, product.name, hidden.identifier))
      end)
    end

    test "can't change tags without the permission for it", %{conn2: conn, org: org, product: product, visible: visible} do
      path = Routes.api_device_path(conn, :update, org.name, product.name, visible.identifier)

      assert json_response(put(conn, path, %{"description" => "on the bench"}), 201)
      assert_error_sent(401, fn -> put(conn, path, %{"tags" => "production"}) end)
      assert_error_sent(401, fn -> put(conn, path, %{"device" => %{"tags" => "production"}}) end)

      assert Repo.reload!(visible).tags == ["support"]
    end

    test "can't list the product's firmware", %{conn2: conn, org: org, product: product} do
      assert_error_sent(401, fn -> get(conn, Routes.api_firmware_path(conn, :index, org.name, product.name)) end)
    end

    test "can't list the product's archives", %{conn2: conn, org: org, product: product} do
      assert_error_sent(401, fn -> get(conn, Routes.api_archive_path(conn, :index, org.name, product.name)) end)
    end

    test "can't look up a device it can't see by its certificate",
         %{conn2: conn, org: org, product: product, visible: visible, hidden: hidden} do
      %{cert: ca, key: ca_key} = Fixtures.ca_certificate_fixture(org)

      [visible_cert64, hidden_cert64] =
        for device <- [visible, hidden] do
          cert =
            X509.PrivateKey.new_ec(:secp256r1)
            |> X509.PublicKey.derive()
            |> X509.Certificate.new("CN=#{device.identifier}", ca, ca_key)

          _device_certificate = Fixtures.device_certificate_fixture(device, cert)

          cert |> X509.Certificate.to_pem() |> Base.encode64()
        end

      path = Routes.api_device_path(conn, :auth, org.name, product.name)

      assert json_response(post(conn, path, %{"certificate" => visible_cert64}), 200)["data"]["identifier"] ==
               visible.identifier

      assert response(post(conn, path, %{"certificate" => hidden_cert64}), 403)
    end
  end

  describe "changing a device's tags" do
    setup %{user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware, %{tags: ["bench"]})

      %{device: device, product: product}
    end

    defp give_role(org, user, permissions) do
      role = Fixtures.org_role_fixture(org, %{permissions: permissions})
      {:ok, _} = Accounts.add_org_user(org, user, %{org_role_id: role.id})
      :ok
    end

    test "needs device:tags, wherever the body puts the tags",
         %{conn2: conn, user2: user2, org: org, product: product, device: device} do
      :ok = give_role(org, user2, ["device:update"])
      path = Routes.api_device_path(conn, :update, org.name, product.name, device.identifier)

      assert_error_sent(401, fn -> put(conn, path, %{"device" => %{"tags" => "production"}}) end)
      assert_error_sent(401, fn -> put(conn, path, %{"tags" => "production"}) end)

      # Top-level tags beside a "device" object aren't saved, so they don't
      # need the permission; the nested ones are what's checked.
      body = %{"tags" => "production", "device" => %{"description" => "on the bench"}}
      assert json_response(put(conn, path, body), 201)["data"]["tags"] == ["bench"]

      assert_error_sent(401, fn ->
        put(conn, path, %{"tags" => "bench", "device" => %{"tags" => "production"}})
      end)

      assert Repo.reload!(device).tags == ["bench"]
    end

    test "changes them with device:tags, wherever the body puts the tags",
         %{conn2: conn, user2: user2, org: org, product: product, device: device} do
      :ok = give_role(org, user2, ["device:update", "device:tags"])
      path = Routes.api_device_path(conn, :update, org.name, product.name, device.identifier)

      assert json_response(put(conn, path, %{"device" => %{"tags" => "nested"}}), 201)["data"]["tags"] == ["nested"]
      assert json_response(put(conn, path, %{"tags" => "top-level"}), 201)["data"]["tags"] == ["top-level"]
    end

    test "aren't needed to add a device with tags", %{conn2: conn, user2: user2, org: org, product: product} do
      :ok = give_role(org, user2, ["device:create"])
      path = Routes.api_device_path(conn, :create, org.name, product.name)

      body = %{"device" => %{"identifier" => "new-tagged", "tags" => "bench"}}
      assert json_response(post(conn, path, body), 201)["data"]["tags"] == ["bench"]
    end
  end

  describe "reconnect" do
    test "success, with nested url", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      conn =
        post(
          conn,
          Routes.api_device_path(conn, :reconnect, org.name, product.name, device.identifier)
        )

      assert response(conn, 204)
    end

    test "auth failure, with nested url", %{conn2: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      assert_error_sent(404, fn ->
        post(
          conn,
          Routes.api_device_path(conn, :reconnect, org.name, product.name, device.identifier)
        )
      end)
      |> assert_authorization_error(404)
    end

    test "success, with short url", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      conn = post(conn, Routes.api_device_path(conn, :reconnect, device.identifier))

      assert response(conn, 204)
    end

    test "auth failure, with short url", %{conn2: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      assert_error_sent(404, fn ->
        post(
          conn,
          Routes.api_device_path(conn, :reconnect, device.identifier)
        )
      end)
      |> assert_authorization_error(404)
    end
  end

  describe "code" do
    test "success, with nested url", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      conn =
        post(
          conn,
          Routes.api_device_path(conn, :code, org.name, product.name, device.identifier),
          %{body: "boop"}
        )

      assert response(conn, 204)
    end

    test "support `code` being used instead of `body`", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      conn =
        post(
          conn,
          Routes.api_device_path(conn, :code, org.name, product.name, device.identifier),
          %{code: "boop"}
        )

      assert response(conn, 204)
    end

    test "400 error returned when `code` or `body` are not present", %{
      conn: conn,
      user: user,
      org: org,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      response =
        assert_error_sent(400, fn ->
          post(
            conn,
            Routes.api_device_path(conn, :code, org.name, product.name, device.identifier),
            %{snoot: "boop"}
          )
        end)

      assert {400, [_h | _t], message} = response
      assert message =~ "code or body parameter required"
    end

    test "auth failure, with nested url", %{conn2: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      assert_error_sent(404, fn ->
        post(
          conn,
          Routes.api_device_path(conn, :code, org.name, product.name, device.identifier),
          %{body: "boop"}
        )
      end)
      |> assert_authorization_error(404)
    end

    test "success, with short url", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      conn = post(conn, Routes.api_device_path(conn, :code, device.identifier), %{body: "boop"})

      assert response(conn, 204)
    end

    test "auth failure, with short url", %{conn2: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      assert_error_sent(404, fn ->
        post(
          conn,
          Routes.api_device_path(conn, :code, device.identifier),
          %{body: "boop"}
        )
      end)
      |> assert_authorization_error(404)
    end
  end

  describe "upgrade" do
    test "success, with nested url", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      conn =
        post(
          conn,
          Routes.api_device_path(conn, :upgrade, org.name, product.name, device.identifier),
          %{uuid: firmware.uuid}
        )

      assert response(conn, 204)
    end

    test "auth failure, with nested url", %{conn2: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      assert_error_sent(404, fn ->
        post(
          conn,
          Routes.api_device_path(conn, :upgrade, org.name, product.name, device.identifier),
          %{uuid: firmware.uuid}
        )
      end)
      |> assert_authorization_error(404)
    end

    test "success, with short url", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      conn =
        post(conn, Routes.api_device_path(conn, :upgrade, device.identifier), %{
          uuid: firmware.uuid
        })

      assert response(conn, 204)
    end

    test "conflict, when the device is already updating", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      path = Routes.api_device_path(conn, :upgrade, device.identifier)

      assert response(post(conn, path, %{uuid: firmware.uuid}), 204)

      assert json_response(post(conn, path, %{uuid: firmware.uuid}), 409) == %{
               "errors" => %{
                 "detail" => "The device is already updating. Wait for that update to finish before sending another."
               }
             }
    end

    test "auth failure, with short url", %{conn2: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      assert_error_sent(404, fn ->
        post(
          conn,
          Routes.api_device_path(conn, :upgrade, device.identifier),
          %{uuid: firmware.uuid}
        )
      end)
      |> assert_authorization_error(404)
    end
  end

  describe "send a component version" do
    setup %{user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      Fixtures.device_components_fixture(device, [
        %{"namespace" => "zwave", "vendor" => "0129", "model" => "lock", "serial" => "a", "versions" => %{}}
      ])

      model = %{namespace: "zwave", vendor: "0129", model: "lock"}
      artifact = Fixtures.component_artifact_fixture(product, user, model, %{"version" => "2.3.0-rc.1"})

      %{product: product, device: device, artifact: artifact}
    end

    test "sends it and turns the device's updates off", %{conn: conn, org: org, product: product} = context do
      path = ~p"/api/orgs/#{org.name}/products/#{product.name}/devices/#{context.device.identifier}/component_version"

      assert response(post(conn, path, %{uuid: context.artifact.uuid}), 204)
      assert Repo.reload!(context.device).update_mode == :off

      assert {:ok, [%{"version" => "2.3.0-rc.1"}]} = NervesHub.ComponentUpdates.target_versions(context.device.id)
    end

    test "another product's artifact isn't found", %{conn: conn, user: user, org: org, device: device} = context do
      other = Fixtures.product_fixture(user, org, %{name: "other"})
      context.artifact |> Ecto.Changeset.change(product_id: other.id) |> Repo.update!()
      path = ~p"/api/devices/#{device.identifier}/component_version"

      assert json_response(post(conn, path, %{uuid: context.artifact.uuid}), 404)
      assert Repo.reload!(device).update_mode == :automatic
    end

    test "needs the permission to send firmware", %{conn2: conn, device: device, artifact: artifact} do
      assert_error_sent(404, fn ->
        post(conn, ~p"/api/devices/#{device.identifier}/component_version", %{uuid: artifact.uuid})
      end)
      |> assert_authorization_error(404)
    end
  end

  describe "move device to a new product" do
    test "success, with nested url", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      org2 = Fixtures.org_fixture(user, %{name: "org2"})
      product2 = Fixtures.product_fixture(user, org2, %{name: "product2"})

      {:ok, device} = Devices.update_device(device, %{updates_blocked_until: DateTime.utc_now()})

      conn =
        post(
          conn,
          Routes.api_device_path(conn, :move, org.name, product.name, device.identifier),
          %{
            "new_org_name" => org2.name,
            "new_product_name" => product2.name
          }
        )

      assert response(conn, 200)

      device = Repo.reload(device)
      assert device.org_id == org2.id
      assert device.product_id == product2.id
    end

    test "auth failure, with nested url", %{conn2: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      org2 = Fixtures.org_fixture(user, %{name: "org2"})
      product2 = Fixtures.product_fixture(user, org2, %{name: "product2"})

      {:ok, device} = Devices.update_device(device, %{updates_blocked_until: DateTime.utc_now()})

      assert_error_sent(404, fn ->
        post(
          conn,
          Routes.api_device_path(conn, :move, org.name, product.name, device.identifier),
          %{
            "new_org_name" => org2.name,
            "new_product_name" => product2.name
          }
        )
      end)
      |> assert_authorization_error(404)

      device = Repo.reload(device)
      assert device.org_id == org.id
      assert device.product_id == product.id
    end

    test "failure: missing permissions in new product, with nested url",
         %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      user2 = Fixtures.user_fixture()
      org2 = Fixtures.org_fixture(user2, %{name: "org2"})
      product2 = Fixtures.product_fixture(user2, org2, %{name: "product2"})

      {:ok, device} = Devices.update_device(device, %{updates_blocked_until: DateTime.utc_now()})

      assert_error_sent(401, fn ->
        post(
          conn,
          Routes.api_device_path(conn, :move, org.name, product.name, device.identifier),
          %{
            "new_org_name" => org2.name,
            "new_product_name" => product2.name
          }
        )
      end)
      |> assert_authorization_error()
    end

    test "failure: an org that doesn't exist answers the same as one the user can't manage",
         %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      assert_error_sent(401, fn ->
        post(
          conn,
          Routes.api_device_path(conn, :move, org.name, product.name, device.identifier),
          %{
            "new_org_name" => "no-such-org",
            "new_product_name" => "product2"
          }
        )
      end)
      |> assert_authorization_error()

      device = Repo.reload(device)
      assert device.org_id == org.id
      assert device.product_id == product.id
    end

    test "a custom role in the new org has to be able to add devices",
         %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      owner = Fixtures.user_fixture()
      org2 = Fixtures.org_fixture(owner, %{name: "org2"})
      product2 = Fixtures.product_fixture(owner, org2, %{name: "product2"})
      role = Fixtures.org_role_fixture(org2, %{permissions: ["device:update"]})
      {:ok, _} = Accounts.add_org_user(org2, user, %{org_role_id: role.id})

      move = fn ->
        post(conn, Routes.api_device_path(conn, :move, org.name, product.name, device.identifier), %{
          "new_org_name" => org2.name,
          "new_product_name" => product2.name
        })
      end

      assert_error_sent(401, move)

      {:ok, _} = Accounts.OrgRoles.update_org_role(role, %{"permissions" => ["device:create"]})

      assert json_response(move.(), 200)["data"]["product_name"] == product2.name
    end

    test "success, with short url", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      org2 = Fixtures.org_fixture(user, %{name: "org2"})
      product2 = Fixtures.product_fixture(user, org2, %{name: "product2"})

      {:ok, device} = Devices.update_device(device, %{updates_blocked_until: DateTime.utc_now()})

      conn =
        post(
          conn,
          Routes.api_device_path(conn, :move, device.identifier),
          %{
            "new_org_name" => org2.name,
            "new_product_name" => product2.name
          }
        )

      assert response(conn, 200)

      device = Repo.reload(device)
      assert device.org_id == org2.id
      assert device.product_id == product2.id
    end

    test "auth failure, with short url", %{conn2: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      org2 = Fixtures.org_fixture(user, %{name: "org2"})
      product2 = Fixtures.product_fixture(user, org2, %{name: "product2"})

      {:ok, device} = Devices.update_device(device, %{updates_blocked_until: DateTime.utc_now()})

      assert_error_sent(404, fn ->
        post(
          conn,
          Routes.api_device_path(conn, :move, device.identifier),
          %{
            "new_org_name" => org2.name,
            "new_product_name" => product2.name
          }
        )
      end)
      |> assert_authorization_error(404)

      device = Repo.reload(device)
      assert device.org_id == org.id
      assert device.product_id == product.id
    end

    test "failure: missing permissions in new product, with short url",
         %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      user2 = Fixtures.user_fixture()
      org2 = Fixtures.org_fixture(user2, %{name: "org2"})
      product2 = Fixtures.product_fixture(user2, org2, %{name: "product2"})

      {:ok, device} = Devices.update_device(device, %{updates_blocked_until: DateTime.utc_now()})

      assert_error_sent(401, fn ->
        post(
          conn,
          Routes.api_device_path(conn, :move, device.identifier),
          %{
            "new_org_name" => org2.name,
            "new_product_name" => product2.name
          }
        )
      end)
      |> assert_authorization_error()
    end

    test "failure: a soft-deleted device is refused with the changeset error", %{
      conn: conn,
      user: user,
      org: org,
      tmp_dir: tmp_dir
    } do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      {:ok, device} = org |> Fixtures.device_fixture(product, firmware) |> Devices.delete_device()

      org2 = Fixtures.org_fixture(user, %{name: "org2"})
      product2 = Fixtures.product_fixture(user, org2, %{name: "product2"})

      conn =
        post(conn, Routes.api_device_path(conn, :move, device.identifier), %{
          "new_org_name" => org2.name,
          "new_product_name" => product2.name
        })

      assert json_response(conn, 422) == %{
               "errors" => %{"deleted_at" => ["cannot update while marked as deleted"]}
             }

      assert Repo.reload(device).org_id == org.id
    end
  end

  describe "scripts: send" do
    test "success, with nested url", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)
      script = Fixtures.support_script_fixture(product, user)

      path =
        Routes.api_device_script_path(
          conn,
          :send,
          org.name,
          product.name,
          device.identifier,
          script.id
        )

      Runner
      |> expect(:send, fn _, _, _ -> {:ok, "hello"} end)

      conn
      |> post(path)
      |> response(200)
      |> assert()
    end

    test "handles timeout param as a string or integer", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)
      script = Fixtures.support_script_fixture(product, user)

      path =
        Routes.api_device_script_path(
          conn,
          :send,
          org.name,
          product.name,
          device.identifier,
          script.id,
          %{"timeout" => "1000"}
        )

      Runner
      |> expect(:send, fn _, _, 1000 -> {:ok, "hello"} end)

      conn
      |> post(path)
      |> response(200)
      |> assert()

      path =
        Routes.api_device_script_path(
          conn,
          :send,
          org.name,
          product.name,
          device.identifier,
          script.id,
          %{"timeout" => 1000}
        )

      Runner
      |> expect(:send, fn _, _, 1000 -> {:ok, "hello"} end)

      conn
      |> post(path)
      |> response(200)
      |> assert()
    end

    test "returns 403 for timeouts", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)
      script = Fixtures.support_script_fixture(product, user)

      path =
        Routes.api_device_script_path(
          conn,
          :send,
          org.name,
          product.name,
          device.identifier,
          script.id
        )

      message = "device not available or responding"

      Runner
      |> expect(:send, fn _, _, _ -> {:error, message} end)

      resp =
        conn
        |> post(path)
        |> json_response(403)

      assert resp == %{"errors" => %{"detail" => message}}
    end

    test "auth failure, with nested url", %{conn2: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)
      script = Fixtures.support_script_fixture(product, user)

      assert_error_sent(404, fn ->
        post(
          conn,
          Routes.api_device_script_path(
            conn,
            :send,
            org.name,
            product.name,
            device.identifier,
            script.id
          )
        )
      end)
      |> assert_authorization_error(404)
    end

    test "success, with short url", %{conn: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)
      script = Fixtures.support_script_fixture(product, user)

      path =
        Routes.api_script_path(
          conn,
          :send,
          device.identifier,
          script.id
        )

      Runner
      |> expect(:send, fn _, _, _ -> {:ok, "hello"} end)

      conn
      |> post(path)
      |> response(200)
      |> assert()
    end

    test "auth failure, with short url", %{conn2: conn, user: user, org: org, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)
      script = Fixtures.support_script_fixture(product, user)

      assert_error_sent(404, fn ->
        post(
          conn,
          Routes.api_script_path(
            conn,
            :send,
            device.identifier,
            script.id
          )
        )
      end)
      |> assert_authorization_error(404)
    end
  end

  describe "devices in a deleted org" do
    setup %{user: user, org: org, product: product, tmp_dir: tmp_dir} do
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)
      script = Fixtures.support_script_fixture(product, user)

      # Deleting the org leaves the user's admin membership in place.
      {:ok, _org} = Accounts.soft_delete_org(org)

      %{device: device, firmware: firmware, script: script}
    end

    test "can't be reached by a former member through the short url", %{
      conn: conn,
      user: user,
      org: org,
      device: device,
      firmware: firmware,
      script: script
    } do
      new_org = Fixtures.org_fixture(user, %{name: "new-org"})
      new_product = Fixtures.product_fixture(user, new_org, %{name: "new-product"})

      requests = [
        {:get, ~p"/api/devices/#{device.identifier}", %{}},
        {:post, ~p"/api/devices/#{device.identifier}/code", %{body: "boop"}},
        {:post, ~p"/api/devices/#{device.identifier}/move",
         %{new_org_name: new_org.name, new_product_name: new_product.name}},
        {:post, ~p"/api/devices/#{device.identifier}/reboot", %{}},
        {:post, ~p"/api/devices/#{device.identifier}/reconnect", %{}},
        {:post, ~p"/api/devices/#{device.identifier}/upgrade", %{uuid: firmware.uuid}},
        {:get, ~p"/api/devices/#{device.identifier}/components", %{}},
        {:post, ~p"/api/devices/#{device.identifier}/component_version", %{uuid: Ecto.UUID.generate()}},
        {:delete, ~p"/api/devices/#{device.identifier}/penalty", %{}},
        {:get, ~p"/api/devices/#{device.identifier}/scripts", %{}},
        {:post, ~p"/api/devices/#{device.identifier}/scripts/#{script.id}", %{}},
        {:get, ~p"/api/devices/#{device.identifier}/logs", %{}}
      ]

      for {method, path, params} <- requests do
        assert_error_sent(404, fn -> dispatch(conn, @endpoint, method, path, params) end)
        |> assert_authorization_error(404)
      end

      assert Repo.reload(device).org_id == org.id
    end

    test "can't be reached by a former member through the nested url", %{
      conn: conn,
      org: org,
      product: product,
      device: device
    } do
      assert_error_sent(404, fn ->
        get(conn, ~p"/api/orgs/#{org.name}/products/#{product.name}/devices/#{device.identifier}")
      end)
    end
  end

  describe "soft-deleted devices" do
    setup %{user: user, org: org, product: product, tmp_dir: tmp_dir} do
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      script = Fixtures.support_script_fixture(product, user)

      {:ok, device} =
        org
        |> Fixtures.device_fixture(product, firmware)
        |> Devices.delete_device()

      %{device: device, firmware: firmware, script: script}
    end

    test "refuse anything that would reach the device, on both urls", %{
      conn: conn,
      org: org,
      product: product,
      device: device,
      firmware: firmware,
      script: script
    } do
      Phoenix.PubSub.subscribe(NervesHub.PubSub, "device:#{device.id}")
      Phoenix.PubSub.subscribe(NervesHub.PubSub, "device_socket:#{device.id}")
      reject(Runner, :send, 3)

      prefixes = [
        ~p"/api/devices/#{device.identifier}",
        ~p"/api/orgs/#{org.name}/products/#{product.name}/devices/#{device.identifier}"
      ]

      actions = [
        {:post, "/reboot", %{}},
        {:post, "/reconnect", %{}},
        {:post, "/code", %{body: "boop"}},
        {:post, "/upgrade", %{uuid: firmware.uuid}},
        {:post, "/component_version", %{uuid: Ecto.UUID.generate()}},
        {:delete, "/penalty", %{}},
        {:post, "/scripts/#{script.id}", %{}}
      ]

      for prefix <- prefixes, {method, action, params} <- actions do
        response =
          conn
          |> dispatch(@endpoint, method, prefix <> action, params)
          |> json_response(422)

        assert response == %{"errors" => %{"detail" => "Device is deleted and must be restored to use."}}
      end

      refute_receive %Broadcast{}
    end

    test "can still be shown, and restored", %{conn: conn, device: device} do
      conn = get(conn, ~p"/api/devices/#{device.identifier}")
      assert json_response(conn, 200)["data"]["deleted"] == true

      {:ok, device} = Devices.restore_device(device)

      conn = post(conn, ~p"/api/devices/#{device.identifier}/reboot")
      assert response(conn, 204)
    end
  end

  # A create or update body carries the device's fields in a "device" object,
  # or at the top level when it has none.
  defp body_shapes(), do: [top_level: & &1, device_object: &%{device: &1}]

  defp firmware_device_fixture(user, org, product, tmp_dir) do
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    Fixtures.device_fixture(org, product, firmware)
  end

  # A device in a deployment group, which is what the orchestrator is told about.
  defp deployed_device_fixture(user, org, product, tmp_dir, attrs) do
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user})
    device = Fixtures.device_fixture(org, product, firmware)

    {:ok, device} = Devices.update_device(device, Map.put(attrs, :deployment_id, deployment_group.id))
    device
  end
end
