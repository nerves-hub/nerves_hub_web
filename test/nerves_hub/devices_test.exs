defmodule NervesHub.DevicesTest do
  use NervesHub.DataCase, async: true
  use Mimic

  alias Ecto.Changeset
  alias NervesHub.Accounts
  alias NervesHub.Accounts.Org
  alias NervesHub.Accounts.Scope
  alias NervesHub.Accounts.User
  alias NervesHub.Anomalies
  alias NervesHub.AuditLogs
  alias NervesHub.DeploymentOrchestratorEvents
  alias NervesHub.DeviceEvents
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices
  alias NervesHub.Devices.BulkActions
  alias NervesHub.Devices.CACertificate
  alias NervesHub.Devices.CACertificates
  alias NervesHub.Devices.Certificates
  alias NervesHub.Devices.Components
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.Deployments
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceCertificate
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Devices.DeviceFiltering
  alias NervesHub.Devices.DeviceFirmware
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.Health
  alias NervesHub.Devices.NetworkIdentities
  alias NervesHub.Devices.Pinning
  alias NervesHub.Devices.PubSub
  alias NervesHub.Devices.SharedSecretAuth
  alias NervesHub.Devices.UpdatePayload
  alias NervesHub.Devices.Updates
  alias NervesHub.Firmwares
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.Firmwares.FirmwareDelta
  alias NervesHub.FirmwareUpdates
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.ManagedDeployments.InflightDeploymentCheck
  alias NervesHub.Products
  alias NervesHub.Products.Notification
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.Support.EspIdf
  alias NervesHub.Support.Fwup
  alias NervesHub.Support.Queries
  alias NervesHub.Workers.FirmwareDeltaBuilder
  alias Phoenix.Socket.Broadcast

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    deployment_group = Fixtures.deployment_group_fixture(firmware, %{is_active: true, user: user})
    device = Fixtures.device_fixture(org, product, firmware, %{status: :provisioned})
    device2 = Fixtures.device_fixture(org, product, firmware)
    device3 = Fixtures.device_fixture(org, product, firmware)
    ca_fix = Fixtures.ca_certificate_fixture(org)
    %{db_cert: db_cert} = Fixtures.device_certificate_fixture(device)

    cert =
      X509.PrivateKey.new_ec(:secp256r1)
      |> X509.PublicKey.derive()
      |> X509.Certificate.new("/CN=#{device.identifier}", ca_fix.cert, ca_fix.key)

    {:ok,
     %{
       cert: cert,
       db_cert: db_cert,
       user: user,
       org: org,
       org_key: org_key,
       firmware: firmware,
       device: device,
       device2: device2,
       device3: device3,
       deployment_group: deployment_group,
       product: product,
       tmp_dir: tmp_dir
     }}
  end

  test "create_device with valid parameters", %{org: org, product: product} do
    params = %{identifier: "valid identifier", description: "a device", tags: "a, b"}

    {:ok, %Devices.Device{} = device} = Devices.create_device(product, params)

    assert device.identifier == "valid identifier"
    assert device.description == "a device"
    assert device.tags == ["a", "b"]
    assert device.org_id == org.id
    assert device.product_id == product.id
  end

  describe "create_device/2 and the product's default managed updates grant" do
    test "a new device starts without the grant by default", %{product: product} do
      {:ok, device} = Devices.create_device(product, %{identifier: "no-grant"})

      refute device.managed_updates_allowed
    end

    test "a new device takes the grant from its product", %{product: product} do
      {:ok, product} = Products.update_product(product, %{default_managed_updates_allowed: true})

      {:ok, device} = Devices.create_device(product, %{identifier: "granted"})

      assert device.managed_updates_allowed
    end

    test "a grant sent in the params is ignored", %{product: product} do
      {:ok, device} = Devices.create_device(product, %{identifier: "asks", managed_updates_allowed: true})

      refute device.managed_updates_allowed
    end

    test "changing the product's default moves no existing device", %{device: device, product: product} do
      {:ok, _product} = Products.update_product(product, %{default_managed_updates_allowed: true})

      refute Repo.reload(device).managed_updates_allowed
    end
  end

  describe "create_device/4 and the managed updates grant" do
    test "the :managed_updates_allowed option sets it, in its own audit entry", %{product: product, user: user} do
      {:ok, device} = Devices.create_device(product, %{identifier: "granted"}, user, managed_updates_allowed: true)

      assert device.managed_updates_allowed
      assert Repo.reload(device).managed_updates_allowed

      assert [%{description: description}] = AuditLogs.logs_for(device)
      assert description == "User #{user.name} allowed device-managed updates for device granted"
    end

    test "a grant equal to the product's default writes no audit entry", %{product: product, user: user} do
      {:ok, device} = Devices.create_device(product, %{identifier: "default"}, user, managed_updates_allowed: false)

      refute device.managed_updates_allowed
      assert AuditLogs.logs_for(device) == []
    end

    test "a grant sent in the params is ignored", %{product: product, user: user} do
      {:ok, device} = Devices.create_device(product, %{identifier: "asks", managed_updates_allowed: true}, user, [])

      refute device.managed_updates_allowed
    end
  end

  describe "update_device_settings/4 and the update mode" do
    test "a mode sent in the params is ignored", %{device: device, user: user} do
      {:ok, device} = Devices.update_device_settings(device, %{update_mode: :off}, user)

      assert device.update_mode == :automatic
      assert Repo.reload(device).update_mode == :automatic
    end

    test "the :update_mode option sets it, in its own audit entry", %{device: device, user: user} do
      {:ok, device} = Devices.update_device_settings(device, %{description: "frozen"}, user, update_mode: :off)

      assert device.description == "frozen"
      assert device.update_mode == :off

      descriptions = device |> AuditLogs.logs_for() |> Enum.map(& &1.description)
      assert "User #{user.name} updated device #{device.identifier}" in descriptions
      assert "User #{user.name} set the update mode for device #{device.identifier} to off" in descriptions
    end
  end

  describe "update_device_settings/4 and the managed updates grant" do
    test "a grant sent in the params is ignored", %{device: device, user: user} do
      {:ok, device} = Devices.update_device_settings(device, %{managed_updates_allowed: true}, user)

      refute device.managed_updates_allowed
      refute Repo.reload(device).managed_updates_allowed
    end

    test "the :managed_updates_allowed option sets it, in its own audit entry", %{device: device, user: user} do
      {:ok, device} =
        Devices.update_device_settings(device, %{description: "granted"}, user, managed_updates_allowed: true)

      assert device.description == "granted"
      assert device.managed_updates_allowed

      descriptions = device |> AuditLogs.logs_for() |> Enum.map(& &1.description)
      assert "User #{user.name} updated device #{device.identifier}" in descriptions
      assert "User #{user.name} allowed device-managed updates for device #{device.identifier}" in descriptions
    end
  end

  describe "async_bulk_create/5" do
    test "all valid entries, with format :microchip_trust_and_go", %{org: org, product: product} do
      Repo.delete_all(Device)

      assert Repo.aggregate(Device, :count) == 0

      json_import_data = File.read!("test/fixtures/devices_bulk_create/microchip_trust_and_go_manifest.json")

      assert {:ok, task_pid} =
               BulkActions.async_bulk_create(org.id, product.id, json_import_data, "microchip_trust_and_go")

      ref = Process.monitor(task_pid)
      assert_receive {:DOWN, ^ref, _, _, :normal}

      assert Repo.aggregate(Device, :count) == 5
      assert Repo.aggregate(Notification, :count) == 1
    end

    test "all valid entries, with format :microchip_trust_and_go, with tags", %{org: org, product: product} do
      Repo.delete_all(Device)

      assert Repo.aggregate(Device, :count) == 0

      json_import_data = File.read!("test/fixtures/devices_bulk_create/microchip_trust_and_go_manifest.json")

      assert {:ok, task_pid} =
               BulkActions.async_bulk_create(
                 org.id,
                 product.id,
                 json_import_data,
                 "microchip_trust_and_go",
                 "snoot-boop"
               )

      ref = Process.monitor(task_pid)
      assert_receive {:DOWN, ^ref, _, _, :normal}

      assert Repo.aggregate(Device, :count) == 5
      assert Repo.aggregate(Notification, :count) == 1

      assert Repo.all(Device) |> Enum.all?(fn d -> d.tags == ["snoot-boop"] end)
    end

    test "two invalid entries, with format :microchip_trust_and_go", %{org: org, product: product} do
      Repo.delete_all(Device)

      assert Repo.aggregate(Device, :count) == 0

      json_import_data =
        File.read!("test/fixtures/devices_bulk_create/microchip_trust_and_go_manifest_two_failures.json")

      assert {:ok, task_pid} =
               BulkActions.async_bulk_create(org.id, product.id, json_import_data, "microchip_trust_and_go")

      ref = Process.monitor(task_pid)
      assert_receive {:DOWN, ^ref, _, _, :normal}

      assert Repo.aggregate(Device, :count) == 5
      assert Repo.aggregate(Notification, :count) == 1
      assert %{"created" => 5, "failed" => 2} = Repo.one!(Notification).metadata
    end

    test "imported devices take the product's default grant", %{org: org, product: product} do
      Repo.delete_all(Device)

      {:ok, product} = Products.update_product(product, %{default_managed_updates_allowed: true})

      json_import_data = File.read!("test/fixtures/devices_bulk_create/microchip_trust_and_go_manifest.json")

      assert {:ok, task_pid} =
               BulkActions.async_bulk_create(org.id, product.id, json_import_data, "microchip_trust_and_go")

      ref = Process.monitor(task_pid)
      assert_receive {:DOWN, ^ref, _, _, :normal}

      assert Repo.aggregate(Device, :count) == 5
      assert Repo.all(Device) |> Enum.all?(& &1.managed_updates_allowed)
    end
  end

  describe "async_bulk_create/5 with a manifest it can't read" do
    test "refuses it before starting, naming each problem", %{org: org, product: product} do
      Repo.delete_all(Device)

      json_import_data =
        "test/fixtures/devices_bulk_create/microchip_trust_and_go_manifest.json"
        |> File.read!()
        |> JSON.decode!()
        |> List.update_at(1, &Map.put(&1, "payload", "not base64!"))
        |> List.update_at(3, &Map.delete(&1, "header"))

      assert {:error, {:invalid_manifest, problems}} =
               BulkActions.async_bulk_create(org.id, product.id, json_import_data, "microchip_trust_and_go")

      assert problems == [
               {"entries[1].payload", "is not valid base64"},
               {"entries[3].header", "is required"}
             ]

      assert {:error, {:invalid_manifest, [{"format", _}]}} =
               BulkActions.async_bulk_create(org.id, product.id, json_import_data, "csv")

      assert {:error, {:invalid_manifest, [{"entries", _}]}} =
               BulkActions.async_bulk_create(org.id, product.id, nil, "microchip_trust_and_go")

      assert Repo.aggregate(Device, :count) == 0
      assert Repo.aggregate(Notification, :count) == 0
    end
  end

  describe "updated_device_info/4" do
    test "creates a DeviceFirmware history item", %{device: device} do
      metadata = Map.from_struct(device.firmware_metadata)

      {:ok, device} =
        Devices.update_firmware_metadata(
          device,
          %{metadata | uuid: Ecto.UUID.generate(version: 7)},
          :unknown,
          false
        )

      [df] = Repo.all(DeviceFirmware)

      refute is_nil(device.current_device_firmware_id)

      assert df.id == device.current_device_firmware_id
      assert df.firmware_validation_status == :unknown
      refute df.firmware_auto_revert_detected
    end

    test "updates the validation and revert detection information if the metadata is passed in as `nil`", %{
      device: device
    } do
      metadata = Map.from_struct(device.firmware_metadata)

      {:ok, device} =
        Devices.update_firmware_metadata(
          device,
          %{metadata | uuid: Ecto.UUID.generate(version: 7)},
          :unknown,
          false
        )

      [df] = Repo.all(DeviceFirmware)

      refute is_nil(device.current_device_firmware_id)

      assert df.id == device.current_device_firmware_id
      assert df.firmware_validation_status == :unknown
      refute df.firmware_auto_revert_detected

      {:ok, device} =
        Devices.update_firmware_metadata(
          device,
          nil,
          :validated,
          true
        )

      [df] = Repo.all(DeviceFirmware)

      refute is_nil(device.current_device_firmware_id)

      assert df.id == device.current_device_firmware_id
      assert df.firmware_validation_status == :validated
      assert df.firmware_auto_revert_detected
    end

    # Regression for #2430: a device whose uboot env never wrote a
    # `nerves_fw_uuid` ends up with `firmware_metadata == nil`. When it
    # joined the device channel, `update_firmware_metadata/4` was called
    # with `nil` for `updated_metadata`, which then crashed inside
    # `Map.from_struct(nil)` and took the channel join down with it.
    test "tolerates a nil updated_metadata on a device with no firmware_metadata", %{
      product: product
    } do
      {:ok, device} =
        Devices.create_device(product, %{
          identifier: "device-without-firmware-metadata-#{System.unique_integer([:positive])}"
        })

      assert is_nil(device.firmware_metadata)

      assert {:ok, device} =
               Devices.update_firmware_metadata(
                 device,
                 nil,
                 :validated,
                 true
               )

      assert is_nil(device.firmware_metadata)
      assert is_nil(device.current_device_firmware_id)
      assert device.firmware_validation_status == :validated
      assert device.firmware_auto_revert_detected
      assert Repo.all(DeviceFirmware) == []
    end

    test "raises a product notification when a device connects with no firmware_metadata", %{
      product: product
    } do
      {:ok, device} =
        Devices.create_device(product, %{
          identifier: "device-without-firmware-metadata-#{System.unique_integer([:positive])}"
        })

      assert is_nil(device.firmware_metadata)
      assert Repo.aggregate(Notification, :count) == 0

      assert {:ok, _device} =
               Devices.update_firmware_metadata(device, nil, :validated, true)

      assert [notification] = Repo.all(Notification)
      assert notification.product_id == product.id
      assert notification.level == :warning
      assert notification.kind == :missing_firmware_metadata
      assert notification.title == "A device connected without firmware metadata."
      assert notification.message =~ "'#{device.identifier}'"
      assert notification.metadata == %{"identifier" => device.identifier}
      assert notification.event_key == "missing_firmware_metadata-#{device.identifier}"
      assert notification.occurrence_count == 1
    end

    test "de-duplicates the missing firmware_metadata notification across repeated connections", %{
      product: product
    } do
      {:ok, device} =
        Devices.create_device(product, %{
          identifier: "device-without-firmware-metadata-#{System.unique_integer([:positive])}"
        })

      assert {:ok, device} =
               Devices.update_firmware_metadata(device, nil, :validated, true)

      assert {:ok, _device} =
               Devices.update_firmware_metadata(device, nil, :validated, true)

      assert [notification] = Repo.all(Notification)
      assert notification.occurrence_count == 2
    end
  end

  describe "firmware_update_successful/2" do
    # Regression for #2430: when the join flow reached this function
    # with a device that still had `firmware_metadata == nil`, the
    # telemetry payload dereferenced `device.firmware_metadata.uuid`
    # and crashed.
    test "tolerates a device with no firmware_metadata", %{
      product: product
    } do
      {:ok, device} =
        Devices.create_device(product, %{
          identifier: "device-without-firmware-metadata-#{System.unique_integer([:positive])}"
        })

      assert is_nil(device.firmware_metadata)
      assert {:ok, ^device} = FirmwareUpdates.firmware_update_successful(device, nil)
    end
  end

  test "delete_device", %{org: org, device: device} do
    {:ok, _device} = Devices.delete_device(device)

    assert {:error, _} = Devices.get_device_by_org(org, device.id)
  end

  test "delete_device takes a connected device out of its deployment group and disconnects it", %{
    device: device,
    deployment_group: deployment_group
  } do
    Fixtures.device_connection_fixture(device)

    # On other firmware than the deployment group's release, so it has an update to take
    {:ok, device} =
      Devices.update_firmware_metadata(device, %{"uuid" => Ecto.UUID.generate()}, :validated, false)

    {:ok, device} = Devices.update_device(device, %{deployment_id: deployment_group.id})

    device_id = device.id
    assert [%Device{id: ^device_id}] = Updates.available_for_update(deployment_group, 10)

    Phoenix.PubSub.subscribe(NervesHub.PubSub, "device_socket:#{device.id}")

    assert {:ok, deleted} = Devices.delete_device(device)

    assert deleted.deleted_at
    refute deleted.deployment_id
    refute Repo.reload(deleted).deployment_id
    assert_receive %Broadcast{event: "disconnect"}
    assert Updates.available_for_update(deployment_group, 10) == []
  end

  test "destroy_device", %{device: device} do
    {:ok, _} =
      Health.save_device_health(%{
        "device_id" => device.id,
        "data" => %{},
        "status" => :healthy,
        "status_reasons" => %{}
      })

    {:ok, _device} = Devices.destroy_device(device)

    assert is_nil(Repo.get(Device, device.id))
    refute Repo.exists?(where(DeviceHealth, device_id: ^device.id))
  end

  test "destroy_device takes rows that are not associations with it", %{
    device: device,
    deployment_group: deployment_group
  } do
    {:ok, _auth} = Devices.create_shared_secret_auth(device)

    Repo.insert!(%InflightDeploymentCheck{
      device_id: device.id,
      deployment_id: deployment_group.id,
      inserted_at: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
    })

    # Neither is an association of `Device`, and both reference `devices` with
    # no action of their own.
    assert {:ok, _device} = Devices.destroy_device(device)

    assert is_nil(Repo.get(Device, device.id))
    refute Repo.exists?(where(SharedSecretAuth, device_id: ^device.id))
    refute Repo.exists?(where(InflightDeploymentCheck, device_id: ^device.id))
  end

  describe "tag_devices/3" do
    test "can tag multiple devices", %{
      user: user,
      device: device,
      device2: device2,
      device3: device3
    } do
      devices = [device, device2, device3]
      tags = "New,Tags"

      %{ok: devices} = BulkActions.tag_devices(devices, user, tags)

      assert Enum.all?(devices, fn device -> device.tags == ["New", "Tags"] end)
    end

    test "supports an Ecto.Query for the first argument", %{
      user: user,
      device: device,
      device2: device2,
      device3: device3
    } do
      devices = [device, device2, device3]
      device_ids = Enum.map(devices, & &1.id)

      tags = "New,Tags"

      %{ok: count} =
        Device
        |> where([d], d.id in ^device_ids)
        |> BulkActions.tag_devices(user, tags)

      assert count == 3

      assert Enum.all?(devices, fn device ->
               Repo.reload(device).tags == ["New", "Tags"]
             end)
    end
  end

  describe "add_tags/3" do
    test "keeps the tags the device already has", %{user: user, device: device} do
      assert device.tags == ["beta", "beta-edge"]

      assert {:ok, device} = Devices.add_tags(device, user, ["moussaka"])

      assert device.tags == ["beta", "beta-edge", "moussaka"]
    end

    test "accepts a comma separated string", %{user: user, device: device} do
      assert {:ok, device} = Devices.add_tags(device, user, "moussaka, dolmades")

      assert device.tags == ["beta", "beta-edge", "moussaka", "dolmades"]
    end

    test "skips tags the device already has", %{user: user, device: device} do
      assert {:ok, device} = Devices.add_tags(device, user, ["beta", "moussaka"])

      assert device.tags == ["beta", "beta-edge", "moussaka"]
    end

    test "adds a repeated tag once", %{user: user, device: device} do
      assert {:ok, device} = Devices.add_tags(device, user, "moussaka,moussaka")

      assert device.tags == ["beta", "beta-edge", "moussaka"]
    end

    test "leaves a device that gains nothing untouched", %{user: user, device: device} do
      assert {:ok, unchanged} = Devices.add_tags(device, user, ["beta", "beta-edge"])

      assert unchanged.tags == device.tags
      assert AuditLogs.logs_for(device) == []
    end

    test "records who added which tags", %{user: user, device: device} do
      {:ok, _device} = Devices.add_tags(device, user, ["moussaka"])

      assert [audit_log] = AuditLogs.logs_for(device)
      assert audit_log.description == "User #{user.name} added the tags moussaka to device #{device.identifier}"
    end

    test "rejects tags containing spaces", %{user: user, device: device} do
      assert {:error, :update_with_audit, changeset, _} = Devices.add_tags(device, user, ["not a tag"])

      assert "tags cannot contain spaces" in errors_on(changeset).tags
      assert Repo.reload(device).tags == ["beta", "beta-edge"]
    end

    # `Ecto.Changeset.cast/4` resolves a nil before the Tag type sees it, so
    # without the guard this would empty the device's tags instead of failing.
    # Called through `apply/3` to keep it away from the type checker, which
    # rejects the direct call outright. That rejection is the other half of what
    # the guard buys us, and it is why the test cannot be written the plain way.
    test "refuses tags that are neither a list nor a string", %{user: user, device: device} do
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      assert_raise FunctionClauseError, fn -> apply(Devices, :add_tags, [device, user, nil]) end

      assert Repo.reload(device).tags == ["beta", "beta-edge"]
    end
  end

  describe "remove_tags/3" do
    test "leaves the device's other tags alone", %{user: user, device: device} do
      assert {:ok, device} = Devices.remove_tags(device, user, ["beta"])

      assert device.tags == ["beta-edge"]
    end

    test "accepts a comma separated string", %{user: user, device: device} do
      assert {:ok, device} = Devices.remove_tags(device, user, "beta, beta-edge")

      assert device.tags == []
    end

    test "leaves a device without any of the tags untouched", %{user: user, device: device} do
      assert {:ok, unchanged} = Devices.remove_tags(device, user, ["moussaka"])

      assert unchanged.tags == device.tags
      assert AuditLogs.logs_for(device) == []
    end

    test "records who removed which tags", %{user: user, device: device} do
      {:ok, _device} = Devices.remove_tags(device, user, ["beta", "moussaka"])

      assert [audit_log] = AuditLogs.logs_for(device)
      assert audit_log.description == "User #{user.name} removed the tags beta from device #{device.identifier}"
    end

    # See `add_tags/3` for why a nil would otherwise strip every tag off the device.
    test "refuses tags that are neither a list nor a string", %{user: user, device: device} do
      # credo:disable-for-lines:2 Credo.Check.Refactor.Apply
      assert_raise FunctionClauseError, fn -> apply(Devices, :remove_tags, [device, user, nil]) end
      assert_raise FunctionClauseError, fn -> apply(Devices, :tag_device, [device, user, nil]) end

      assert Repo.reload(device).tags == ["beta", "beta-edge"]
    end
  end

  describe "add_tags_to_devices/3" do
    test "adds the tags to every device", %{user: user, device: device, device2: device2, device3: device3} do
      {:ok, device} = Devices.tag_device(device, user, ["unique-to-me"])

      %{ok: devices, error: []} = BulkActions.add_tags_to_devices([device, device2, device3], user, "moussaka")

      assert Enum.sort_by(devices, & &1.id) |> Enum.map(& &1.tags) == [
               ["unique-to-me", "moussaka"],
               ["beta", "beta-edge", "moussaka"],
               ["beta", "beta-edge", "moussaka"]
             ]
    end

    test "supports an Ecto.Query for the first argument", %{
      user: user,
      device: device,
      device2: device2,
      device3: device3
    } do
      devices = [device, device2, device3]
      device_ids = Enum.map(devices, & &1.id)

      %{ok: count, error: 0} =
        Device
        |> where([d], d.id in ^device_ids)
        |> BulkActions.add_tags_to_devices(user, "moussaka")

      assert count == 3

      assert Enum.all?(devices, fn device ->
               Repo.reload(device).tags == ["beta", "beta-edge", "moussaka"]
             end)
    end
  end

  describe "remove_tags_from_devices/3" do
    test "removes the tags from every device", %{user: user, device: device, device2: device2, device3: device3} do
      {:ok, device} = Devices.tag_device(device, user, ["unique-to-me"])

      %{ok: devices, error: []} = BulkActions.remove_tags_from_devices([device, device2, device3], user, "beta")

      assert Enum.sort_by(devices, & &1.id) |> Enum.map(& &1.tags) == [
               ["unique-to-me"],
               ["beta-edge"],
               ["beta-edge"]
             ]
    end

    test "supports an Ecto.Query for the first argument", %{
      user: user,
      device: device,
      device2: device2,
      device3: device3
    } do
      devices = [device, device2, device3]
      device_ids = Enum.map(devices, & &1.id)

      %{ok: count, error: 0} =
        Device
        |> where([d], d.id in ^device_ids)
        |> BulkActions.remove_tags_from_devices(user, "beta,beta-edge")

      assert count == 3

      assert Enum.all?(devices, fn device -> Repo.reload(device).tags == [] end)
    end
  end

  describe "get_devices_by_org_id_and_product_id_with_pager/3" do
    test "pages in identifier order, with each page's associations loaded", %{
      org: org,
      user: user,
      firmware: firmware,
      deployment_group: deployment_group
    } do
      product = Fixtures.product_fixture(user, org, %{name: "Paged Product"})

      [first, second, third] =
        for identifier <- ["paged-c", "paged-a", "paged-b"] do
          Fixtures.device_fixture(org, product, firmware, %{identifier: identifier})
        end

      {:ok, _first} = Devices.update_device(first, %{deployment_id: deployment_group.id})
      {:ok, connection} = Connections.device_connecting(org.id, product.id, first.id)

      page = fn number ->
        Devices.get_devices_by_org_id_and_product_id_with_pager(org.id, product.id, %{
          pagination: %{page: number, page_size: 2}
        })
      end

      {page_one, meta} = page.(1)
      {[last], _meta} = page.(2)

      assert Enum.map(page_one ++ [last], & &1.id) == [second.id, third.id, first.id]
      assert meta.total_count == 3

      assert last.org.id == org.id
      assert last.product.id == product.id
      assert last.deployment_group.id == deployment_group.id
      assert last.deployment_group.current_release.firmware.id == firmware.id
      assert last.latest_connection.id == connection.id

      for device <- page_one do
        assert device.deployment_group == nil
        assert device.latest_connection == nil
      end
    end
  end

  # The web UI's `filter/3` and the API's
  # `get_devices_by_org_id_and_product_id_with_pager/3` start from one query,
  # so the same filters, sorts and pages should list the same devices.
  describe "the web UI and API devices lists" do
    # The devices differ in everything the lists filter and sort on, and no two
    # share a connection time or tags, so every sort has one right order.
    setup context do
      %{org: org, product: product, firmware: firmware, deployment_group: deployment_group} = context
      %{device: online, device2: updating, device3: never_connected} = context

      long_gone = Fixtures.device_fixture(org, product, firmware)
      failing = Fixtures.device_fixture(org, product, firmware)
      deleted = Fixtures.device_fixture(org, product, firmware)

      hours_ago = &DateTime.add(DateTime.utc_now(), -&1, :hour)

      for {device, status, established, last_seen, interface} <- [
            {online, :connected, 2, 1, :wifi},
            {updating, :connected, 5, 3, :ethernet},
            {long_gone, :disconnected, 21 * 24, 20 * 24, :cellular},
            {failing, :disconnected, 30, 26, :wifi},
            {deleted, :connected, 8, 7, :wifi}
          ] do
        Fixtures.device_connection_fixture(device, %{
          status: status,
          established_at: hours_ago.(established),
          last_seen_at: hours_ago.(last_seen),
          network_interface: interface
        })
      end

      for {device, status} <- [{online, "healthy"}, {updating, "unhealthy"}, {failing, "warning"}] do
        {:ok, _} = Health.save_device_health(%{"device_id" => device.id, "status" => status})
      end

      {:ok, _} = Fixtures.inflight_update(updating, firmware)

      for {device, set} <- [
            {online, [tags: ["a-prod"], deployment_id: deployment_group.id]},
            {updating, [tags: ["b-lab"]]},
            {never_connected, [tags: nil, updates_enabled: false]},
            {long_gone, [tags: ["d-field"]]},
            {failing,
             [
               tags: ["e-prod"],
               updates_blocked_until: DateTime.add(DateTime.utc_now(), 1, :hour),
               consecutive_failed_updates: 3
             ]},
            {deleted, [tags: ["f-prod"], deleted_at: DateTime.utc_now()]}
          ] do
        {1, _} = Repo.update_all(where(Device, id: ^device.id), set: set)
      end

      %{online: online, updating: updating, deleted: deleted}
    end

    test "filter alike", %{product: product, user: user, firmware: firmware} = context do
      filters = [
        %{},
        %{connection: "connected"},
        %{connection: "disconnected,not_seen"},
        %{connection: "not_seen_in_fourteen_days"},
        %{connection_type: "wifi"},
        %{health_status: "unhealthy,warning"},
        %{health_status: "unknown"},
        %{updates: "updating"},
        %{updates: "failed-updates"},
        %{updates: "disabled"},
        %{only_updating: true},
        %{deployment_id: context.deployment_group.id},
        %{deployment_id: nil},
        %{tags: "prod"},
        %{has_no_tags: true},
        %{identifier: context.online.identifier},
        %{firmware_version: firmware.version},
        %{state: "attention"},
        %{state: "offline"},
        %{state: "attention", reason: "failing"},
        %{advanced_query: ~s|connection = "connected" or health_status = "unhealthy"|},
        %{advanced_query: ~s|update_status is "updating"|},
        %{advanced_query: ~s|deleted = "true"|},
        %{advanced_query: "prod"}
      ]

      listed =
        for filter <- filters do
          opts = %{filters: Map.put(filter, :display_deleted, "exclude")}
          web_ui = list(:web_ui, product, user, opts)

          assert list(:api, product, user, opts) == web_ui, "the lists differ on #{inspect(filter)}"

          web_ui
        end

      # The filters picked out different devices, so agreeing meant something.
      assert listed |> Enum.uniq() |> length() > 10
    end

    test "sort alike", %{product: product, user: user} do
      for field <- [:identifier, :connection_established_at, :connection_last_seen_at, :tags],
          direction <- [:asc, :desc] do
        opts = %{sort: {direction, field}, filters: %{display_deleted: "exclude"}}
        web_ui = list(:web_ui, product, user, opts)

        assert list(:api, product, user, opts) == web_ui, "the lists differ sorted by #{direction} #{field}"
        assert length(web_ui) == 5
      end
    end

    test "page alike", %{product: product, user: user} do
      pages =
        for page <- 1..4 do
          opts = %{
            sort: {:asc, :connection_last_seen_at},
            filters: %{display_deleted: "exclude"},
            pagination: %{page: page, page_size: 2}
          }

          {web_ui, web_ui_meta} = list_with_meta(:web_ui, product, user, opts)
          {api, api_meta} = list_with_meta(:api, product, user, opts)

          assert api == web_ui
          assert {api_meta.total_count, api_meta.total_pages} == {5, 3}
          assert {web_ui_meta.total_count, web_ui_meta.total_pages} == {5, 3}

          web_ui
        end

      assert pages |> Enum.map(&length/1) == [2, 2, 1, 0]
      assert pages |> List.flatten() |> Enum.uniq() |> length() == 5
    end

    test "page a query that selects devices only", %{product: product, user: user} do
      opts = %{sort: {:asc, :connection_last_seen_at}, filters: %{display_deleted: "exclude", health_status: "healthy"}}

      for kind <- [:web_ui, :api] do
        sql = paged_query(fn -> list(kind, product, user, opts) end)
        [selected, _rest] = String.split(sql, " FROM ", parts: 2)

        # Only the devices' own columns, `d0`: anything joined is loaded after
        # paging, or Postgres would build it for every device before the page.
        assert Regex.scan(~r/(\w+)\."/, selected, capture: :all_but_first) |> Enum.uniq() == [["d0"]],
               "the #{kind} list's paged query selects #{selected}"
      end
    end

    test "load what each list shows", context do
      %{product: product, user: user, org: org, firmware: firmware, deployment_group: group} = context
      opts = %{sort: {:asc, :connection_last_seen_at}, filters: %{display_deleted: "exclude"}}

      {[online, updating | _], _meta} = Devices.filter(product, user, opts)

      assert online.id == context.online.id
      assert online.latest_connection.status == :connected
      assert online.latest_health.status == :healthy
      assert online.deployment_group.id == group.id
      assert online.deployment_group.current_release.firmware.id == firmware.id
      assert online.inflight_update == nil

      assert updating.id == context.updating.id
      assert updating.latest_health.status == :unhealthy
      assert updating.deployment_group == nil
      assert updating.inflight_update.firmware.id == firmware.id

      {[online, updating | _], _meta} =
        Devices.get_devices_by_org_id_and_product_id_with_pager(org.id, product.id, Map.put(opts, :visible_to, user))

      assert online.id == context.online.id
      assert online.org.id == org.id
      assert online.product.id == product.id
      assert online.latest_connection.status == :connected
      assert online.deployment_group.current_release.firmware.id == firmware.id

      assert updating.id == context.updating.id
      assert updating.deployment_group == nil
    end

    # Both lists leave soft-deleted devices to `display_deleted`, unless an
    # advanced query names `deleted`.
    test "list soft-deleted devices alike", context do
      %{product: product, user: user, deleted: deleted} = context

      include = %{filters: %{display_deleted: "include"}}
      assert deleted.id in list(:web_ui, product, user, include)
      assert list(:api, product, user, include) == list(:web_ui, product, user, include)

      only = %{filters: %{display_deleted: "only"}}
      assert list(:web_ui, product, user, only) == [deleted.id]
      assert list(:api, product, user, only) == [deleted.id]

      named = %{filters: %{display_deleted: "exclude", advanced_query: ~s|deleted = "true"|}}
      assert list(:web_ui, product, user, named) == [deleted.id]
      assert list(:api, product, user, named) == [deleted.id]

      # The web UI always sends "exclude" or another choice; an API request
      # that sends nothing, or something else, gets the same as "exclude".
      exclude = list(:web_ui, product, user, %{filters: %{display_deleted: "exclude"}})
      refute deleted.id in exclude
      assert list(:api, product, user, %{}) == exclude
      assert list(:api, product, user, %{filters: %{display_deleted: "everything"}}) == exclude
    end

    # Rewriting the first rows moves them after the rest of the table, so
    # Postgres finds the devices in an order that isn't their ids'.
    # `list_summaries/3` pages the same query, so it is held to this too.
    test "page through devices tied on the sort key once each", %{org: org, user: user, firmware: firmware} do
      product = Fixtures.product_fixture(user, org, %{name: "Tied Product"})
      ids = for _ <- 1..6, do: Fixtures.device_fixture(org, product, firmware, %{tags: ["tied"]}).id
      {3, _} = Repo.update_all(where(Device, [d], d.id in ^Enum.take(ids, 3)), set: [description: "moved"])

      for kind <- [:web_ui, :api, :summaries],
          field <- [:connection_last_seen_at, :connection_established_at, :tags],
          {direction, expected} <- [asc: ids, desc: Enum.reverse(ids)] do
        listed =
          Enum.flat_map(1..3, fn page ->
            list(kind, product, user, %{sort: {direction, field}, pagination: %{page: page, page_size: 2}})
          end)

        assert listed == expected, "#{kind} sorted #{direction} by #{field}"
      end
    end
  end

  defp list(kind, product, user, opts) do
    {ids, _meta} = list_with_meta(kind, product, user, opts)
    ids
  end

  defp list_with_meta(:web_ui, product, user, opts) do
    opts = Map.put_new(opts, :pagination, %{page: 1, page_size: 100})
    {devices, meta} = Devices.filter(product, user, opts)
    {Enum.map(devices, & &1.id), meta}
  end

  defp list_with_meta(:api, product, user, opts) do
    opts = opts |> Map.put_new(:pagination, %{page: 1, page_size: 100}) |> Map.put(:visible_to, user)
    {devices, meta} = Devices.get_devices_by_org_id_and_product_id_with_pager(product.org_id, product.id, opts)
    {Enum.map(devices, & &1.id), meta}
  end

  # A summary has no id, so each is looked up by its identifier, which is
  # unique within an org.
  defp list_with_meta(:summaries, product, user, opts) do
    opts = Map.put_new(opts, :pagination, %{page: 1, page_size: 100})
    {:ok, %{devices: devices, pagination: meta}} = Devices.list_summaries(product, user, opts)
    identifiers = Enum.map(devices, & &1.identifier)

    ids =
      Device
      |> where([d], d.org_id == ^product.org_id and d.identifier in ^identifiers)
      |> select([d], {d.identifier, d.id})
      |> Repo.all()
      |> Map.new()

    {Enum.map(identifiers, &Map.fetch!(ids, &1)), meta}
  end

  # The SQL of the one query `fun` sends with a LIMIT: the page.
  defp paged_query(fun) do
    [query] = fun |> Queries.sent() |> Enum.filter(&(&1 =~ "LIMIT"))
    query
  end

  describe "list_summaries/3" do
    # No two devices share a connection time, so every sort has one right
    # order, and each tab and reason lists a different set.
    setup context do
      %{org: org, product: product, firmware: firmware, deployment_group: group} = context
      %{device: online, device2: unhealthy, device3: never_connected} = context

      gone = Fixtures.device_fixture(org, product, firmware)
      deleted = Fixtures.device_fixture(org, product, firmware)
      hours_ago = &DateTime.add(DateTime.utc_now(), -&1, :hour)

      for {device, status, last_seen} <- [
            {online, :connected, 1},
            {unhealthy, :connected, 3},
            {gone, :disconnected, 20 * 24},
            {deleted, :connected, 7}
          ] do
        Fixtures.device_connection_fixture(device, %{
          status: status,
          established_at: hours_ago.(last_seen + 1),
          last_seen_at: hours_ago.(last_seen)
        })
      end

      for {device, status} <- [{online, "healthy"}, {unhealthy, "unhealthy"}] do
        {:ok, _} = Health.save_device_health(%{"device_id" => device.id, "status" => status})
      end

      for {device, set} <- [
            {online, [tags: ["prod"], deployment_id: group.id]},
            {unhealthy, [tags: ["lab"]]},
            {never_connected, [tags: nil]},
            {gone,
             [
               tags: ["prod"],
               updates_blocked_until: DateTime.add(DateTime.utc_now(), 1, :hour),
               consecutive_failed_updates: 3
             ]},
            {deleted, [tags: ["prod"], deleted_at: DateTime.utc_now()]}
          ] do
        {1, _} = Repo.update_all(where(Device, id: ^device.id), set: set)
      end

      %{online: online, unhealthy: unhealthy, never_connected: never_connected, gone: gone, deleted: deleted}
    end

    test "lists what the web UI lists, totalled from its tab counts", %{product: product, user: user} do
      filters = [
        %{},
        %{state: "online"},
        %{state: "offline"},
        %{state: "attention"},
        %{state: "attention", reason: "failing"},
        %{reason: "unhealthy"},
        %{tags: "prod"},
        %{connection: "connected"},
        %{advanced_query: ~s|connection = "connected" or tags contains "lab"|},
        %{advanced_query: ~s|deleted = "true"|},
        %{display_deleted: "include"},
        %{display_deleted: "only", state: "online"}
      ]

      listed =
        for filter <- filters, sort <- [{:asc, :identifier}, {:asc, :connection_last_seen_at}] do
          {:ok, page} =
            Devices.list_summaries(product, user, %{filters: filter, sort: sort, pagination: %{page_size: 100}})

          web_ui_opts = %{filters: Map.put_new(filter, :display_deleted, "exclude"), sort: sort}
          web_ui = list(:web_ui, product, user, web_ui_opts)

          assert Enum.map(page.devices, & &1.identifier) == identifiers_of(web_ui),
                 "the lists differ on #{inspect(filter)} sorted by #{inspect(sort)}"

          assert page.pagination.total_count == length(web_ui)
          assert page.state_counts == Devices.state_counts(product, user, web_ui_opts)

          web_ui
        end

      assert listed |> Enum.uniq() |> length() > 10
    end

    test "narrows only the Needs attention tab by reason", %{product: product, user: user} do
      {:ok, online} = Devices.list_summaries(product, user, %{filters: %{state: "online"}})
      {:ok, unhealthy} = Devices.list_summaries(product, user, %{filters: %{state: "online", reason: "unhealthy"}})

      assert unhealthy == online
      assert online.pagination.total_count == online.state_counts["online"]
    end

    test "pages through the tab it lists", %{product: product, user: user, gone: gone, never_connected: never_connected} do
      pages =
        for page <- 1..3 do
          opts = %{
            filters: %{state: "offline"},
            sort: {:asc, :connection_last_seen_at},
            pagination: %{page: page, page_size: 1}
          }

          {:ok, %{devices: devices, pagination: pagination}} = Devices.list_summaries(product, user, opts)
          assert pagination == %{current_page: page, page_size: 1, total_count: 2, total_pages: 2}

          Enum.map(devices, & &1.identifier)
        end

      assert pages == [[gone.identifier], [never_connected.identifier], []]
    end

    test "has at most 100 devices to a page, and 10 by default", %{product: product, user: user} do
      {:ok, page} = Devices.list_summaries(product, user, %{pagination: %{page: 1, page_size: 500}})
      assert page.pagination.page_size == 100

      {:ok, page} = Devices.list_summaries(product, user, %{})
      assert page.pagination == %{current_page: 1, page_size: 10, total_count: 4, total_pages: 1}
    end

    test "refuses an advanced query that doesn't parse", %{product: product, user: user} do
      assert {:error, %{reason: :invalid_query, message: message, position: position}} =
               Devices.list_summaries(product, user, %{filters: %{advanced_query: ~s|connection = |}})

      assert is_binary(message)
      assert is_integer(position)
    end

    test "says what free text ran as", %{product: product, user: user, unhealthy: unhealthy} do
      {:ok, page} = Devices.list_summaries(product, user, %{filters: %{advanced_query: " lab "}})
      assert page.query == ~s|search like "%lab%"|
      assert Enum.map(page.devices, & &1.identifier) == [unhealthy.identifier]

      {:ok, page} = Devices.list_summaries(product, user, %{filters: %{advanced_query: "   "}})
      assert page.query == nil
      assert page.pagination.total_count == 4
    end

    test "lists only the devices the user's role sees", %{org: org, product: product, online: online, gone: gone} do
      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["prod"], device_tag_operator: :and})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})

      {:ok, page} = Devices.list_summaries(product, member, %{})
      assert page.devices |> Enum.map(& &1.identifier) |> Enum.sort() == Enum.sort([online.identifier, gone.identifier])
      assert page.state_counts["all"] == 2

      {:ok, page} = Devices.list_summaries(product, Fixtures.user_fixture(), %{})
      assert page.devices == []
      assert page.state_counts["all"] == 0
    end

    test "answers in three queries", %{product: product, user: user} do
      assert [_counts, _page, _summaries] = Queries.sent(fn -> Devices.list_summaries(product, user, %{}) end)

      assert [_counts, _page] =
               Queries.sent(fn -> Devices.list_summaries(product, user, %{pagination: %{page: 9}}) end)
    end

    # Another application in the cluster calls this over `:erpc` (see its
    # `@doc`), so the keys it reads, and that it reads plain maps, are pinned
    # here.
    test "keeps the shape other applications in the cluster read", context do
      %{product: product, user: user, online: online, firmware: firmware, deployment_group: group} = context

      {:ok, page} =
        Devices.list_summaries(product, user, %{
          filters: %{advanced_query: "prod", state: "online"},
          sort: {:asc, :connection_last_seen_at},
          pagination: %{page: 1, page_size: 100}
        })

      assert page |> Map.keys() |> Enum.sort() == [:devices, :pagination, :query, :state_counts]
      assert page.query == ~s|search like "%prod%"|
      assert page.pagination == %{current_page: 1, page_size: 100, total_count: 1, total_pages: 1}

      assert page.state_counts |> Map.keys() |> Enum.sort() ==
               ~w(all anomaly attention failing held offline online peers pending problems unhealthy updating)

      assert [summary] = page.devices
      device = Repo.reload!(online)

      assert summary |> Map.keys() |> Enum.sort() == [
               :consecutive_failed_updates,
               :deleted_at,
               :deployment_group,
               :description,
               :firmware_auto_revert_detected,
               :firmware_metadata,
               :firmware_validation_status,
               :first_update_failure_at,
               :identifier,
               :last_update_failure_at,
               :latest_connection,
               :latest_health,
               :tags,
               :update_mode,
               :updates_blocked_until
             ]

      assert summary.identifier == device.identifier
      assert summary.tags == ["prod"]
      assert summary.update_mode == device.update_mode
      assert summary.firmware_metadata == Map.from_struct(device.firmware_metadata)
      assert summary.firmware_metadata.version == firmware.version
      assert summary.latest_connection |> Map.keys() |> Enum.sort() == [:last_seen_at, :status]
      assert summary.latest_connection.status == :connected
      assert summary.latest_health |> Map.keys() |> Enum.sort() == [:status, :status_reasons, :updated_at]
      assert summary.latest_health.status == :healthy

      assert summary.deployment_group == %{
               name: group.name,
               is_active: true,
               current_release: %{firmware: %{uuid: firmware.uuid, version: firmware.version}}
             }

      # A struct arriving on a node that doesn't define its module is a map
      # pointing at nothing. Times are the exception: every node has them.
      assert Enum.uniq(structs_in(page)) -- [DateTime, NaiveDateTime] == []
    end

    test "leaves out what a device doesn't have", %{product: product, user: user, never_connected: never_connected} do
      {:ok, %{devices: [summary]}} =
        Devices.list_summaries(product, user, %{filters: %{identifier: never_connected.identifier}})

      assert summary.latest_connection == nil
      assert summary.latest_health == nil
      assert summary.deployment_group == nil
      assert summary.tags == nil
    end
  end

  defp identifiers_of(ids) do
    by_id = Device |> where([d], d.id in ^ids) |> select([d], {d.id, d.identifier}) |> Repo.all() |> Map.new()
    Enum.map(ids, &Map.fetch!(by_id, &1))
  end

  # Every struct's module in `term`, however deeply it's nested.
  defp structs_in(%module{} = struct), do: [module | structs_in(Map.from_struct(struct))]
  defp structs_in(map) when is_map(map), do: map |> Map.values() |> Enum.flat_map(&structs_in/1)
  defp structs_in(list) when is_list(list), do: Enum.flat_map(list, &structs_in/1)
  defp structs_in(_term), do: []

  describe "distinct_tags_for_product/1" do
    test "returns the sorted, distinct union of device tags for the product", %{
      org: org,
      product: product,
      firmware: firmware
    } do
      # setup already created three devices tagged ["beta", "beta-edge"]
      _ = Fixtures.device_fixture(org, product, firmware, %{tags: ["prod", "beta"]})

      assert Devices.distinct_tags_for_product(product) == ["beta", "beta-edge", "prod"]
    end

    test "is scoped to the given product", %{org: org, user: user, firmware: firmware} do
      other_product = Fixtures.product_fixture(user, org, %{name: "Other Product"})

      _ = Fixtures.device_fixture(org, other_product, firmware, %{tags: ["alpha"]})

      assert Devices.distinct_tags_for_product(other_product) == ["alpha"]
    end

    test "ignores devices without tags", %{org: org, user: user, firmware: firmware} do
      product = Fixtures.product_fixture(user, org, %{name: "Tagless Product"})

      _ = Fixtures.device_fixture(org, product, firmware, %{tags: []})

      assert Devices.distinct_tags_for_product(product) == []
    end
  end

  describe "search_tags_for_product/3" do
    setup %{org: org, user: user, firmware: firmware} do
      product = Fixtures.product_fixture(user, org, %{name: "Tag Search Product"})

      for tag <- ~w(sensor site-1-sensor site-2-sensor site-3-sensor site-4-sensor site-5-sensor cellular production) do
        Fixtures.device_fixture(org, product, firmware, %{tags: [tag]})
      end

      %{search_product: product}
    end

    test "ranks the closest tag first", %{search_product: product} do
      [closest | rest] = Devices.search_tags_for_product(product, "sensor")

      assert closest == "sensor"
      assert Enum.all?(rest, &String.contains?(&1, "sensor"))
    end

    test "caps the number of matches", %{search_product: product} do
      # Six tags contain "sensor"; the default cap is five.
      assert length(Devices.search_tags_for_product(product, "sensor")) == 5
      assert length(Devices.search_tags_for_product(product, "sensor", 2)) == 2
    end

    test "matches regardless of case", %{search_product: product} do
      assert "cellular" in Devices.search_tags_for_product(product, "CELL")
    end

    test "matches on part of a tag", %{search_product: product} do
      assert Devices.search_tags_for_product(product, "duct") == ["production"]
    end

    # A list of arbitrary tags is no help before the person has said anything.
    test "returns nothing for a blank query", %{search_product: product} do
      assert Devices.search_tags_for_product(product, "") == []
      assert Devices.search_tags_for_product(product, "   ") == []
    end

    test "returns nothing for a query that matches no tag", %{search_product: product} do
      assert Devices.search_tags_for_product(product, "no-such-tag") == []
    end

    test "is scoped to the given product", %{search_product: product, org: org, user: user, firmware: firmware} do
      other = Fixtures.product_fixture(user, org, %{name: "Another Tag Product"})
      Fixtures.device_fixture(org, other, firmware, %{tags: ["sensor-elsewhere"]})

      refute "sensor-elsewhere" in Devices.search_tags_for_product(product, "sensor")
      assert Devices.search_tags_for_product(other, "sensor") == ["sensor-elsewhere"]
    end

    # The query reaches this straight from a JS hook's payload.
    test "tolerates a query that is not a string", %{search_product: product} do
      assert Devices.search_tags_for_product(product, nil) == []
    end

    # Devices are narrowed by an indexed predicate over the whole tag array joined
    # into one string, which admits a device because *some* tag matched. The tag
    # actually returned still has to be one that matches, or a device carrying
    # both "cellular" and "production" would offer "production" for a search of
    # "cell".
    test "returns only the tags that match, not every tag on a matching device", %{
      org: org,
      user: user,
      firmware: firmware
    } do
      product = Fixtures.product_fixture(user, org, %{name: "Multi Tag Product"})
      Fixtures.device_fixture(org, product, firmware, %{tags: ["cellular", "production"]})

      assert Devices.search_tags_for_product(product, "cell") == ["cellular"]
    end

    # The indexed predicate joins tags with a space, so a query spanning that
    # separator would match the joined string while matching no single tag.
    test "does not match across the boundary between two tags", %{org: org, user: user, firmware: firmware} do
      product = Fixtures.product_fixture(user, org, %{name: "Boundary Tag Product"})
      Fixtures.device_fixture(org, product, firmware, %{tags: ["alpha", "beta"]})

      assert Devices.search_tags_for_product(product, "alpha beta") == []
    end
  end

  describe "firmware_versions/1" do
    setup %{org: org, user: user, firmware: firmware} do
      product = Fixtures.product_fixture(user, org, %{name: "Firmware Versions Product"})

      running = fn version ->
        {:ok, metadata} = Firmwares.metadata_from_firmware(firmware)

        Fixtures.device_fixture(org, product, firmware, %{
          firmware_metadata: Map.put(metadata, :version, version)
        })
      end

      %{product: product, running: running}
    end

    test "returns the distinct versions devices are running, newest first", %{
      product: product,
      running: running
    } do
      for version <- ["1.9.0", "1.10.0", "1.10.0-rc1", "1.9.0"], do: running.(version)

      assert Devices.firmware_versions(product.id) == ["1.10.0", "1.10.0-rc1", "1.9.0"]
    end

    test "is scoped to the given product", %{product: product, running: running} do
      # setup already created three devices in the other product
      running.("1.9.0")

      assert Devices.firmware_versions(product.id) == ["1.9.0"]
    end

    test "ignores devices which haven't reported firmware", %{
      org: org,
      product: product,
      firmware: firmware,
      running: running
    } do
      running.("1.9.0")
      _ = Fixtures.device_fixture(org, product, firmware, %{firmware_metadata: nil})

      assert Devices.firmware_versions(product.id) == ["1.9.0"]
    end
  end

  describe "disable_updates_for_devices/2" do
    test "can disable updates for multiple devices", %{
      user: user,
      device: device,
      device2: device2,
      device3: device3
    } do
      devices = [device, device2, device3]

      %{ok: devices} = BulkActions.disable_updates_for_devices(devices, user)

      assert Enum.all?(devices, fn device -> device.update_mode == :off end)
    end

    test "accepts an Ecto.Query for the first argument", %{tmp_dir: tmp_dir} do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user, %{name: "Test-Org-2"})
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware, %{update_mode: :off})
      device2 = Fixtures.device_fixture(org, product, firmware, %{update_mode: :off})
      device3 = Fixtures.device_fixture(org, product, firmware, %{update_mode: :off})

      devices = [device, device2, device3]

      %{ok: count} =
        Device
        |> where([d], d.id in ^Enum.map(devices, & &1.id))
        |> BulkActions.disable_updates_for_devices(user)

      assert count == 3

      assert Enum.all?(devices, fn device ->
               Repo.reload(device).update_mode == :off
             end)
    end
  end

  test "can enable updates for a devices", %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user, %{name: "Test-Org-2"})
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware, %{update_mode: :off})

    failure = Fixtures.ended_update_attempt(device, :failed, DateTime.add(DateTime.utc_now(), -60, :second))
    {:ok, device} = Updates.enable_updates(device, user)

    assert device.update_mode == :automatic
    assert DateTime.after?(device.update_attempts_reset_at, failure.ended_at)
  end

  describe "enable_updates_for_devices/2" do
    test "can enable updates for multiple devices", %{tmp_dir: tmp_dir} do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user, %{name: "Test-Org-2"})
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware, %{update_mode: :off})
      device2 = Fixtures.device_fixture(org, product, firmware, %{update_mode: :off})
      device3 = Fixtures.device_fixture(org, product, firmware, %{update_mode: :off})

      devices = [device, device2, device3]

      %{ok: devices} = BulkActions.enable_updates_for_devices(devices, user)

      assert Enum.all?(devices, fn device -> device.update_mode == :automatic end)
    end

    test "accepts an Ecto.Query for the first argument", %{tmp_dir: tmp_dir} do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user, %{name: "Test-Org-2"})
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware, %{update_mode: :off})
      device2 = Fixtures.device_fixture(org, product, firmware, %{update_mode: :off})
      device3 = Fixtures.device_fixture(org, product, firmware, %{update_mode: :off})

      devices = [device, device2, device3]

      %{ok: count} =
        Device
        |> where([d], d.id in ^Enum.map(devices, & &1.id))
        |> BulkActions.enable_updates_for_devices(user)

      assert count == 3

      assert Enum.all?(devices, fn device ->
               Repo.reload(device).update_mode == :automatic
             end)
    end
  end

  describe "set_update_mode/3" do
    test "moves a device to device-managed updates", %{device: device, user: user} do
      assert device.update_mode == :automatic

      {:ok, device} = Updates.set_update_mode(device, :device_managed, user)

      assert device.update_mode == :device_managed
      assert Repo.reload(device).update_mode == :device_managed
    end

    test "moving back to automatic resets the device's update attempts", %{
      device: device,
      deployment_group: deployment_group,
      user: user
    } do
      Fixtures.failed_update_attempts(device, 1, DateTime.add(DateTime.utc_now(), -60, :second))
      {:ok, device} = Updates.set_update_mode(device, :device_managed, user)

      assert %{total: 1} = Updates.failure_counts([device], deployment_group)[device.id]

      {:ok, device} = Updates.set_update_mode(device, :automatic, user)

      assert Updates.failure_counts([device], deployment_group) == %{}
    end

    test "attributes the change to the user who made it", %{device: device, user: user} do
      {:ok, device} = Updates.set_update_mode(device, :device_managed, user)

      [audit_log] = AuditLogs.logs_for(device)

      assert audit_log.actor_type == User
      assert audit_log.description =~ "User #{user.name} set the update mode"
      assert audit_log.description =~ "device_managed"
    end

    test "attributes the change to the device when the device asks", %{device: device, user: user} do
      {:ok, device} = Updates.set_managed_updates_allowed(device, true, user)
      {:ok, device} = Updates.set_update_mode(device, :device_managed, :device)

      assert [audit_log, _grant_log] = AuditLogs.logs_for(device)

      assert audit_log.actor_type == Device
      assert audit_log.description =~ "Device #{device.identifier} set its update mode"
    end

    test "refuses a device that has not been allowed to manage its own updates", %{device: device} do
      refute device.managed_updates_allowed

      assert {:error, :not_permitted} = Updates.set_update_mode(device, :device_managed, :device)
      assert Repo.reload(device).update_mode == :automatic
    end

    test "a device can never freeze itself", %{device: device, user: user} do
      {:ok, device} = Updates.set_managed_updates_allowed(device, true, user)

      # Even with the grant. Off is the operator's alone, so a device can neither
      # freeze itself out of reach nor unfreeze itself.
      assert {:error, :not_permitted} = Updates.set_update_mode(device, :off, :device)
      assert Repo.reload(device).update_mode == :automatic
    end

    test "a device that was allowed and then forbidden keeps the mode it already has", %{
      device: device,
      user: user
    } do
      {:ok, device} = Updates.set_managed_updates_allowed(device, true, user)
      {:ok, device} = Updates.set_update_mode(device, :device_managed, :device)
      {:ok, device} = Updates.set_managed_updates_allowed(device, false, user)

      # Revoking the grant must not drag a fleet back into rollout behind an
      # operator's back; moving it is a separate, explicit call.
      assert device.update_mode == :device_managed
      assert {:error, :not_permitted} = Updates.set_update_mode(device, :device_managed, :device)
    end

    test "an operator can set device managed without the grant", %{device: device, user: user} do
      refute device.managed_updates_allowed

      # The grant governs what a device may do to itself, not what an operator may do.
      {:ok, device} = Updates.set_update_mode(device, :device_managed, user)

      assert device.update_mode == :device_managed
    end
  end

  describe "check_update/1 and device_requested_update/1" do
    setup %{
      user: user,
      org: org,
      org_key: org_key,
      product: product,
      device: device,
      deployment_group: deployment_group,
      tmp_dir: tmp_dir
    } do
      # Newer firmware on the deployment group than the device is running, so
      # there is genuinely something waiting for it.
      next = Fixtures.firmware_fixture(org_key, product, %{version: "9.9.9", dir: tmp_dir})

      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(deployment_group, next, nil, user, %{})

      device = Deployments.update_deployment_group(device, deployment_group)

      %{device: Repo.reload(device) |> Repo.preload(:deployment_group), deployment_group: deployment_group, org: org}
    end

    test "check_update reports firmware waiting without minting a url", %{device: device} do
      result = Updates.check_update(device)

      assert result.available?
      assert result.firmware_meta.version == "9.9.9"
      # A signed url would expire between checking and asking, so there is none here.
      refute Map.has_key?(result, :firmware_url)
    end

    test "check_update reports nothing for a frozen device", %{device: device, user: user} do
      {:ok, device} = Updates.set_update_mode(device, :off, user)

      refute Updates.check_update(device).available?
    end

    test "check_update still reports for a device managing its own updates", %{
      device: device,
      user: user
    } do
      {:ok, device} = Updates.set_update_mode(device, :device_managed, user)

      assert Updates.check_update(device).available?
    end

    test "check_update does not put a device in the penalty box", %{
      device: device,
      deployment_group: deployment_group
    } do
      # Asking a question must never be a way for a device to punish itself.
      Fixtures.failed_update_attempts(device, deployment_group.device_failure_threshold + 1)

      _ = Updates.check_update(device)

      assert is_nil(Repo.reload(device).updates_blocked_until)
    end

    test "device_requested_update schedules an update", %{device: device} do
      assert :ok = DeviceEvents.device_requested_update(device)

      assert [audit_log | _] = AuditLogs.logs_for(device)
      assert audit_log.description =~ "requested firmware"
    end

    # A device asking for an update is treated like a person pushing one to it.
    # The deployment group's pacing governs what the orchestrator sends out, not
    # what a device asks for on its own account.
    test "device_requested_update is not held back by the deployment's slots", %{
      device: device,
      deployment_group: deployment_group,
      user: user
    } do
      {:ok, _deployment_group} =
        ManagedDeployments.update_deployment_group(deployment_group, %{concurrent_updates: 1}, user)

      assert :ok = DeviceEvents.device_requested_update(device)
    end

    # There is one inflight row per device, so a device that missed the push and
    # asks again has to refresh the one it has rather than fail on the index.
    # The device would reject the second update and carry on with the one it has,
    # and there is a single inflight row per device, so the progress it reports
    # for the running update would be recorded against whatever replaced it.
    test "device_requested_update is refused while the device is already updating", %{device: device} do
      topic = "device:#{device.id}"
      Phoenix.PubSub.subscribe(NervesHub.PubSub, topic)

      assert :ok = DeviceEvents.device_requested_update(device)
      assert_receive %Broadcast{topic: ^topic, event: "update"}, 1_000

      assert {:error, :already_updating} = DeviceEvents.device_requested_update(device)
      refute_receive %Broadcast{topic: ^topic, event: "update"}, 200
    end

    # Skipping the queue, or the orchestrator scheduling a device that got an
    # update some other way in the meantime, used to crash on the inflight row's
    # unique index.
    test "schedule_update is refused while the device is already updating", %{
      device: device,
      deployment_group: deployment_group,
      user: user
    } do
      topic = "device:#{device.id}"

      assert :ok = DeviceEvents.device_requested_update(device)
      Phoenix.PubSub.subscribe(NervesHub.PubSub, topic)

      assert {:error, :already_updating} = DeviceEvents.schedule_update(device.id, deployment_group, user: user)
      assert {:error, :already_updating} = DeviceEvents.schedule_update(device.id, deployment_group)
      refute_receive %Broadcast{topic: ^topic, event: "update"}, 200
    end

    # The row survives the reboot, so the device is not given a second update
    # while it is on its way back up.
    test "device_requested_update is refused while the device is rebooting", %{device: device} do
      assert :ok = DeviceEvents.device_requested_update(device)
      :ok = FirmwareUpdates.update_inflight_update(device.id, "completed", nil, true)

      assert {:error, :already_updating} = DeviceEvents.device_requested_update(device)
    end

    test "device_requested_update is refused when there is nothing to send", %{
      device: device,
      user: user
    } do
      {:ok, device} = Updates.set_update_mode(device, :off, user)

      assert {:error, :no_update} = DeviceEvents.device_requested_update(device)
    end
  end

  describe "pause_automatic_updates/2" do
    test "moves an automatic device out of rollout", %{device: device, user: user} do
      assert device.update_mode == :automatic

      {:ok, device} = Updates.pause_automatic_updates(device, user)

      assert device.update_mode == :off
      assert [audit_log] = AuditLogs.logs_for(device)
      assert audit_log.description =~ "paused automatic updates"
    end

    test "leaves a device that manages its own updates alone", %{device: device, user: user} do
      {:ok, device} = Updates.set_update_mode(device, :device_managed, user)

      # It is already not pushed to, so pinning it would only cost it the mode.
      {:ok, device} = Updates.pause_automatic_updates(device, user)

      assert device.update_mode == :device_managed
    end

    test "leaves an already frozen device alone", %{device: device, user: user} do
      {:ok, device} = Updates.set_update_mode(device, :off, user)

      {:ok, device} = Updates.pause_automatic_updates(device, user)

      assert device.update_mode == :off
    end
  end

  describe "bulk update mode changes" do
    setup %{tmp_dir: tmp_dir} do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user, %{name: "Test-Org-Bulk-Modes"})
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      devices = for _ <- 1..3, do: Fixtures.device_fixture(org, product, firmware)

      %{devices: devices, bulk_user: user, bulk_product: product}
    end

    test "set_update_mode_for_devices/3 accepts a list", %{devices: devices, bulk_user: user} do
      %{ok: updated} = BulkActions.set_update_mode_for_devices(devices, :device_managed, user)

      assert Enum.count(updated) == 3
      assert Enum.all?(devices, fn d -> Repo.reload(d).update_mode == :device_managed end)
    end

    test "set_update_mode_for_devices/3 accepts an Ecto.Query", %{devices: devices, bulk_user: user} do
      %{ok: count} =
        Device
        |> where([d], d.id in ^Enum.map(devices, & &1.id))
        |> BulkActions.set_update_mode_for_devices(:off, user)

      assert count == 3
      assert Enum.all?(devices, fn d -> Repo.reload(d).update_mode == :off end)
    end

    test "set_managed_updates_allowed_for_devices/3 opts a fleet in and back out", %{
      devices: devices,
      bulk_user: user
    } do
      %{ok: _} = BulkActions.set_managed_updates_allowed_for_devices(devices, true, user)

      assert Enum.all?(devices, fn d -> Repo.reload(d).managed_updates_allowed end)

      devices = Enum.map(devices, &Repo.reload/1)
      %{ok: _} = BulkActions.set_managed_updates_allowed_for_devices(devices, false, user)

      refute Enum.any?(devices, fn d -> Repo.reload(d).managed_updates_allowed end)
    end

    test "granting in bulk is audited per device", %{devices: devices, bulk_user: user} do
      %{ok: _} = BulkActions.set_managed_updates_allowed_for_devices(devices, true, user)

      for device <- devices do
        assert [audit_log] = AuditLogs.logs_for(device)
        assert audit_log.description =~ "allowed device-managed updates"
      end
    end

    test "set_managed_updates_allowed_for_product/3 changes every device in the product, audited per device", %{
      devices: devices,
      bulk_product: product,
      bulk_user: user,
      device: other_products_device
    } do
      assert %{ok: 3, error: 0} = BulkActions.set_managed_updates_allowed_for_product(product, true, user)

      for device <- devices do
        assert Repo.reload(device).managed_updates_allowed
        assert [audit_log] = AuditLogs.logs_for(device)
        assert audit_log.description =~ "allowed device-managed updates"
      end

      refute Repo.reload(other_products_device).managed_updates_allowed

      assert %{ok: 3, error: 0} = BulkActions.set_managed_updates_allowed_for_product(product, false, user)

      refute Enum.any?(devices, &Repo.reload(&1).managed_updates_allowed)
    end

    test "set_managed_updates_allowed_for_product/3 counts only devices that change, and skips deleted ones", %{
      devices: [already_granted, ungranted, deleted],
      bulk_product: product,
      bulk_user: user
    } do
      {:ok, _} = Updates.set_managed_updates_allowed(already_granted, true, user)
      {:ok, _} = Devices.delete_device(deleted)

      assert %{ok: 1, error: 0} = BulkActions.set_managed_updates_allowed_for_product(product, true, user)

      assert Repo.reload(ungranted).managed_updates_allowed
      refute Repo.reload(deleted).managed_updates_allowed
    end

    test "set_managed_updates_allowed_for_product/3 tells each device's connection", %{
      devices: devices,
      bulk_product: product,
      bulk_user: user
    } do
      for device <- devices, do: Phoenix.PubSub.subscribe(NervesHub.PubSub, "device:#{device.id}")

      %{ok: 3} = BulkActions.set_managed_updates_allowed_for_product(product, true, user)

      for device <- devices do
        topic = "device:#{device.id}"
        assert_receive %Broadcast{topic: ^topic, event: "updated"}
      end
    end

    test "set_extension_for_product/4 changes one extension on every device in the product", %{
      devices: devices,
      bulk_product: product,
      bulk_user: user,
      device: other_products_device
    } do
      assert {:ok, 3} = BulkActions.set_extension_for_product(product, "geo", false, user)

      for device <- devices do
        extensions = Repo.reload(device).extensions
        refute extensions.geo
        assert extensions.health
        assert extensions.logging
      end

      assert Repo.reload(other_products_device).extensions.geo

      assert {:ok, 3} = BulkActions.set_extension_for_product(product, :geo, true, user)

      assert Enum.all?(devices, &Repo.reload(&1).extensions.geo)
    end

    test "set_extension_for_product/4 counts only devices that change, and skips deleted ones", %{
      devices: [already_off, on, deleted],
      bulk_product: product,
      bulk_user: user
    } do
      {:ok, _} = Devices.disable_extension_setting(already_off, "geo")
      {:ok, _} = Devices.delete_device(deleted)

      assert {:ok, 1} = BulkActions.set_extension_for_product(product, "geo", false, user)

      refute Repo.reload(on).extensions.geo
      assert Repo.reload(deleted).extensions.geo
    end

    test "set_extension_for_product/4 is audited once, against the product", %{
      devices: devices,
      bulk_product: product,
      bulk_user: user
    } do
      {:ok, 3} = BulkActions.set_extension_for_product(product, "geo", false, user)
      # Nothing left to change, so nothing to audit.
      {:ok, 0} = BulkActions.set_extension_for_product(product, "geo", false, user)

      assert [audit_log] = Enum.filter(AuditLogs.logs_for(product), &(&1.description =~ "extension"))
      assert audit_log.description =~ "disabled the geo extension on 3 device(s)"

      for device <- devices, do: assert(AuditLogs.logs_for(device) == [])
    end

    test "set_extension_for_product/4 is announced only while the product allows the extension", %{
      bulk_product: product,
      bulk_user: user
    } do
      {:ok, _} = Products.disable_extension_setting(product, "geo")
      :ok = NervesHub.Extensions.PubSub.subscribe_product(product.id)

      # The product-wide fan-out skips the process that sends it, as a device's
      # own change does, so the change is made from another one.
      set_extension = fn enabled ->
        Task.await(Task.async(fn -> BulkActions.set_extension_for_product(product, "geo", enabled, user) end))
      end

      {:ok, 3} = set_extension.(false)
      refute_receive %Broadcast{event: "detach"}

      {:ok, _} = Products.enable_extension_setting(product, "geo")

      {:ok, 3} = set_extension.(true)
      assert_receive %Broadcast{event: "attach", payload: %{"extensions" => ["geo"]}}

      {:ok, 0} = set_extension.(true)
      refute_receive %Broadcast{event: "attach"}
    end

    test "set_extension_for_product/4 refuses an extension the platform doesn't have", %{
      bulk_product: product,
      bulk_user: user
    } do
      assert {:error, :unknown_extension} = BulkActions.set_extension_for_product(product, "teleport", true, user)
    end

    test "set_managed_updates_allowed_for_product/4 reports its progress", %{
      devices: [already_granted | _],
      bulk_product: product,
      bulk_user: user
    } do
      {:ok, _} = Updates.set_managed_updates_allowed(already_granted, true, user)
      test_pid = self()

      %{ok: 2} =
        BulkActions.set_managed_updates_allowed_for_product(product, true, user,
          on_progress: fn done, total -> send(test_pid, {:progress, done, total}) end
        )

      # Counted out of the devices that differ, before the first and after the last.
      assert_received {:progress, 0, 2}
      assert_received {:progress, 2, 2}
    end

    test "extension_counts/1 counts the devices each extension is on for", %{
      devices: [off, _on, deleted],
      bulk_product: product,
      device: other_products_device
    } do
      {:ok, _} = Devices.disable_extension_setting(off, "geo")
      {:ok, _} = Devices.delete_device(deleted)
      {:ok, _} = Devices.disable_extension_setting(other_products_device, "health")

      %{total: total, on: on} = Devices.extension_counts(product)

      assert total == 2
      assert on["geo"] == 1
      assert on["health"] == 2
      # Every extension the platform has is counted, on or not.
      assert Map.keys(on) == Enum.map(NervesHub.Extensions.list(), &to_string/1) |> Enum.sort()
    end

    test "managed_updates_allowed_count/1 counts the devices that may choose, leaving out deleted ones", %{
      devices: [granted, _ungranted, deleted],
      bulk_product: product,
      bulk_user: user
    } do
      {:ok, _} = Updates.set_managed_updates_allowed(granted, true, user)
      {:ok, deleted} = Updates.set_managed_updates_allowed(deleted, true, user)
      {:ok, _} = Devices.delete_device(deleted)

      assert Devices.managed_updates_allowed_count(product) == 1
    end
  end

  describe "clear_penalty_box_for_devices/2" do
    test "can clear penalty box for multiple devices", %{tmp_dir: tmp_dir} do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user, %{name: "Test-Org-2"})
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      device =
        Fixtures.device_fixture(org, product, firmware, %{updates_blocked_until: DateTime.utc_now()})

      device2 =
        Fixtures.device_fixture(org, product, firmware, %{updates_blocked_until: DateTime.utc_now()})

      device3 =
        Fixtures.device_fixture(org, product, firmware, %{updates_blocked_until: DateTime.utc_now()})

      devices = [device, device2, device3]

      %{ok: devices} = BulkActions.clear_penalty_box_for_devices(devices, user)

      assert Enum.all?(devices, fn device -> is_nil(device.updates_blocked_until) end)
    end

    test "leaves the update mode alone", %{tmp_dir: tmp_dir} do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user, %{name: "Test-Org-2"})
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      # The penalty box is a separate mechanism, so releasing a device from it
      # must not hand back updates the device or an operator had turned off.
      frozen =
        Fixtures.device_fixture(org, product, firmware, %{
          update_mode: :off,
          updates_blocked_until: DateTime.utc_now()
        })

      self_managed =
        Fixtures.device_fixture(org, product, firmware, %{
          update_mode: :device_managed,
          updates_blocked_until: DateTime.utc_now()
        })

      %{ok: _} = BulkActions.clear_penalty_box_for_devices([frozen, self_managed], user)

      assert Repo.reload(frozen).update_mode == :off
      assert Repo.reload(self_managed).update_mode == :device_managed
      assert is_nil(Repo.reload(frozen).updates_blocked_until)
      assert is_nil(Repo.reload(self_managed).updates_blocked_until)
    end

    test "accepts an Ecto.Query for the first argument", %{tmp_dir: tmp_dir} do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user, %{name: "Test-Org-2"})
      product = Fixtures.product_fixture(user, org)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      device =
        Fixtures.device_fixture(org, product, firmware, %{updates_blocked_until: DateTime.utc_now()})

      device2 =
        Fixtures.device_fixture(org, product, firmware, %{updates_blocked_until: DateTime.utc_now()})

      device3 =
        Fixtures.device_fixture(org, product, firmware, %{updates_blocked_until: DateTime.utc_now()})

      devices = [device, device2, device3]

      %{ok: count} =
        Device
        |> where([d], d.id in ^Enum.map(devices, & &1.id))
        |> BulkActions.clear_penalty_box_for_devices(user)

      assert count == 3

      assert Enum.all?(devices, fn device ->
               Repo.reload(device).updates_blocked_until |> is_nil()
             end)
    end
  end

  describe "deployment progress counts" do
    setup %{product: product, org_key: org_key, deployment_group: deployment_group, tmp_dir: tmp_dir} do
      deployment_group = ManagedDeployments.load_current_release(deployment_group)
      current_firmware = deployment_group.current_release.firmware
      other_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      %{
        deployment_group: deployment_group,
        current_firmware: current_firmware,
        other_firmware: other_firmware
      }
    end

    test "up_to_date_count/1 only counts eligible devices on the current firmware",
         %{
           org: org,
           product: product,
           deployment_group: dg,
           current_firmware: current,
           other_firmware: other
         } do
      _on_current = Fixtures.device_fixture(org, product, current, %{deployment_id: dg.id})
      _on_other = Fixtures.device_fixture(org, product, other, %{deployment_id: dg.id})

      _disabled_on_current =
        Fixtures.device_fixture(org, product, current, %{deployment_id: dg.id, update_mode: :off})

      _no_deployment = Fixtures.device_fixture(org, product, current, %{})

      assert Deployments.up_to_date_count(dg) == 1
    end

    test "waiting_for_update_count/1 only counts eligible devices not on the current firmware",
         %{
           org: org,
           product: product,
           deployment_group: dg,
           current_firmware: current,
           other_firmware: other
         } do
      _on_current = Fixtures.device_fixture(org, product, current, %{deployment_id: dg.id})
      _on_other = Fixtures.device_fixture(org, product, other, %{deployment_id: dg.id})

      _disabled_on_other =
        Fixtures.device_fixture(org, product, other, %{deployment_id: dg.id, update_mode: :off})

      _no_deployment = Fixtures.device_fixture(org, product, other, %{})

      assert Deployments.waiting_for_update_count(dg) == 1
    end

    test "updates_disabled_count/1 counts deployment devices with updates_enabled = false",
         %{org: org, product: product, deployment_group: dg, current_firmware: current} do
      _enabled = Fixtures.device_fixture(org, product, current, %{deployment_id: dg.id})

      _disabled_a =
        Fixtures.device_fixture(org, product, current, %{deployment_id: dg.id, update_mode: :off})

      _disabled_b =
        Fixtures.device_fixture(org, product, current, %{deployment_id: dg.id, update_mode: :off})

      _disabled_no_deployment =
        Fixtures.device_fixture(org, product, current, %{update_mode: :off})

      assert Deployments.updates_disabled_count(dg) == 2
    end

    test "in_penalty_box_count/2 only counts deployment devices with a future block timestamp",
         %{org: org, product: product, deployment_group: dg, current_firmware: current} do
      now = DateTime.utc_now()
      future = DateTime.add(now, 60, :second)
      past = DateTime.add(now, -60, :second)

      _blocked_future =
        Fixtures.device_fixture(org, product, current, %{deployment_id: dg.id, updates_blocked_until: future})

      _blocked_past =
        Fixtures.device_fixture(org, product, current, %{deployment_id: dg.id, updates_blocked_until: past})

      _not_blocked = Fixtures.device_fixture(org, product, current, %{deployment_id: dg.id})

      _blocked_no_deployment =
        Fixtures.device_fixture(org, product, current, %{updates_blocked_until: future})

      assert Deployments.in_penalty_box_count(dg, now) == 1
    end
  end

  test "delete_device deletes its certificates", %{device: device} do
    [_cert] = Certificates.get_device_certificates(device)

    {:ok, _device} = Devices.delete_device(device)
    assert [] = Certificates.get_device_certificates(device)
  end

  test "create_device with invalid parameters", %{product: product} do
    assert {:error, %Changeset{}} = Devices.create_device(product, %{description: "no identifier"})
  end

  test "cannot create two devices with the same identifier", %{product: product} do
    params = %{identifier: "valid identifier"}

    assert {:ok, %Devices.Device{}} = Devices.create_device(product, params)
    assert {:error, %Ecto.Changeset{}} = Devices.create_device(product, params)
  end

  test "create device certificate", %{device: device, cert: cert} do
    now = DateTime.utc_now()
    device_id = device.id

    params = %{
      serial: "12345",
      not_before: now,
      not_after: now,
      device_id: device_id,
      aki: "1234",
      ski: "5678",
      der: X509.Certificate.to_der(cert)
    }

    assert {:ok, %DeviceCertificate{device_id: ^device_id}} =
             Certificates.create_device_certificate(device, params)
  end

  test "create device certificate without subject key id", %{device: device, cert: cert} do
    now = DateTime.utc_now()
    device_id = device.id

    params = %{
      serial: "12345",
      not_before: now,
      not_after: now,
      device_id: device_id,
      aki: "1234",
      der: X509.Certificate.to_der(cert)
    }

    assert {:ok, %DeviceCertificate{device_id: ^device_id}} =
             Certificates.create_device_certificate(device, params)
  end

  test "select one device when it has two certificates", %{
    device: device,
    db_cert: db_cert,
    cert: cert
  } do
    now = DateTime.utc_now()

    params = %{
      serial: "67890",
      not_before: now,
      not_after: now,
      aki: "1234",
      ski: "5678",
      der: X509.Certificate.to_der(cert)
    }

    expected_id = device.id

    assert {:ok, %DeviceCertificate{} = db_cert2} =
             Certificates.create_device_certificate(device, params)

    assert {:ok, %{id: ^expected_id}} = Certificates.get_device_by_certificate(db_cert2)
    assert {:ok, %{id: ^expected_id}} = Certificates.get_device_by_certificate(db_cert)
  end

  test "cannot create device certificates with duplicate serial numbers", %{
    device: device,
    cert: cert
  } do
    now = DateTime.utc_now()

    params = %{
      serial: "12345",
      not_before: now,
      not_after: now,
      device_id: device.id,
      aki: "1234",
      ski: "5678",
      der: X509.Certificate.to_der(cert)
    }

    assert {:ok, %DeviceCertificate{}} = Certificates.create_device_certificate(device, params)
    assert {:error, %Changeset{}} = Certificates.create_device_certificate(device, params)
  end

  test "cannot create device certificates with invalid parameters", %{device: device} do
    params = %{
      serial: "12345",
      device_id: device.id
    }

    assert {:error, %Changeset{}} = Certificates.create_device_certificate(device, params)
  end

  test "create ca certificate with valid params", %{org: org} do
    org_id = org.id

    ca_key = X509.PrivateKey.new_ec(:secp256r1)
    ca = X509.Certificate.self_signed(ca_key, "CN=#{org.name}", template: :root_ca)

    {not_before, not_after} = NervesHub.Certificate.get_validity(ca)

    params = %{
      serial: NervesHub.Certificate.get_serial_number(ca),
      aki: NervesHub.Certificate.get_aki(ca),
      ski: NervesHub.Certificate.get_ski(ca),
      not_before: not_before,
      not_after: not_after,
      der: X509.Certificate.to_der(ca)
    }

    assert {:ok, %CACertificate{org_id: ^org_id}} = CACertificates.create_ca_certificate(org, params)
  end

  test "cannot create ca certificates with duplicate serial numbers", %{org: org} do
    org_id = org.id

    ca_key = X509.PrivateKey.new_ec(:secp256r1)
    ca = X509.Certificate.self_signed(ca_key, "CN=#{org.name}", template: :root_ca)

    {not_before, not_after} = NervesHub.Certificate.get_validity(ca)

    params = %{
      serial: NervesHub.Certificate.get_serial_number(ca),
      aki: NervesHub.Certificate.get_aki(ca),
      ski: NervesHub.Certificate.get_ski(ca),
      not_before: not_before,
      not_after: not_after,
      der: X509.Certificate.to_der(ca)
    }

    assert {:ok, %CACertificate{org_id: ^org_id}} = CACertificates.create_ca_certificate(org, params)
    assert {:error, %Changeset{}} = CACertificates.create_ca_certificate(org, params)
  end

  test "can get certificate by aki", %{org: org} do
    org_id = org.id

    ca_key = X509.PrivateKey.new_ec(:secp256r1)
    ca = X509.Certificate.self_signed(ca_key, "CN=#{org.name}", template: :root_ca)

    {not_before, not_after} = NervesHub.Certificate.get_validity(ca)

    serial = NervesHub.Certificate.get_serial_number(ca)
    aki = NervesHub.Certificate.get_aki(ca)

    params = %{
      serial: serial,
      aki: aki,
      ski: NervesHub.Certificate.get_ski(ca),
      not_before: not_before,
      not_after: not_after,
      der: X509.Certificate.to_der(ca)
    }

    assert {:ok, %CACertificate{org_id: ^org_id}} = CACertificates.create_ca_certificate(org, params)
    assert {:ok, %CACertificate{serial: ^serial}} = CACertificates.get_ca_certificate_by_aki(aki)
  end

  test "get_device_by_identifier with existing device", %{user: user, org: org, device: target_device} do
    scope = Scope.for_user(user) |> Scope.put_org(org)

    assert {:ok, result} = Devices.get_by_identifier(scope, target_device.identifier)

    for key <- [:org_id, :deployment_id, :device_identifier] do
      assert Map.get(target_device, key) == Map.get(result, key)
    end
  end

  test "get_device_by_identifier without existing device", %{user: user, org: org} do
    scope = Scope.for_user(user) |> Scope.put_org(org)
    assert {:error, :not_found} = Devices.get_by_identifier(scope, "non existing identifier")
  end

  test "get_device_by_identifier by membership alone leaves out a deleted org's devices", %{
    user: user,
    org: org,
    device: device
  } do
    scope = Scope.for_user(user)
    assert {:ok, _device} = Devices.get_by_identifier(scope, device.identifier)

    {:ok, _org} = Accounts.soft_delete_org(org)

    assert {:error, :not_found} = Devices.get_by_identifier(scope, device.identifier)
  end

  test "get_devices_by_id leaves out a deleted org's devices", %{user: user, org: org, device: device} do
    scope = Scope.for_user(user)
    assert [%Device{}] = Devices.get_devices_by_id(scope, [device.id])

    {:ok, _org} = Accounts.soft_delete_org(org)

    assert [] = Devices.get_devices_by_id(scope, [device.id])
  end

  test "matches_deployment_group? works when device and/or deployment tags are nil", %{
    deployment_group: deployment_group,
    device: device
  } do
    # There is a version check before the tags, so load both versions
    # here to ensure they match and we get to the tag check
    device = put_in(device.firmware_metadata.version, "1.0.0")
    deployment_group = put_in(deployment_group.conditions.version, "1.0.0")

    nil_tags_deployment_group = put_in(deployment_group.conditions.tags, nil)

    refute Deployments.matches_deployment_group?(%{device | tags: nil}, deployment_group)
    assert Deployments.matches_deployment_group?(%{device | tags: nil}, nil_tags_deployment_group)
    assert Deployments.matches_deployment_group?(device, nil_tags_deployment_group)
  end

  test "create shared secret auth with associated product shared secret auth", context do
    {:ok, %{id: product_ssa_id}} = Products.create_shared_secret_auth(context.product)

    assert {:ok, auth} =
             Devices.create_shared_secret_auth(context.device, %{
               product_shared_secret_auth_id: product_ssa_id
             })

    assert auth.product_shared_secret_auth_id == product_ssa_id
  end

  describe "issue_shared_secret_auth/2" do
    test "creates a key, records who created it, and audits it", %{device: device, user: user} do
      assert {:ok, auth} = Devices.issue_shared_secret_auth(device, user)

      assert auth.created_by_id == user.id
      assert [%{id: id, created_by: %{id: created_by_id}}] = Devices.list_shared_secret_auths(device)
      assert {id, created_by_id} == {auth.id, user.id}
      assert [audit_log] = AuditLogs.logs_for(device)
      assert audit_log.actor_id == user.id

      assert audit_log.description ==
               "User #{user.name} created shared secret #{auth.key} for device #{device.identifier}"
    end

    test "lists the device's keys without their secrets", %{device: device, user: user} do
      {:ok, auth} = Devices.issue_shared_secret_auth(device, user)

      assert [%{key: key, secret: nil, created_by: %{id: created_by_id}}] = Devices.list_shared_secret_auths(device)
      assert {key, created_by_id} == {auth.key, user.id}
    end

    test "never shows a secret when inspected", %{device: device, user: user} do
      {:ok, auth} = Devices.issue_shared_secret_auth(device, user)

      refute inspect(auth) =~ auth.secret
    end

    test "refuses when shared secrets aren't enabled, and creates nothing", %{device: device, user: user} do
      stub(NervesHub.DeviceLink, :shared_secrets_enabled?, fn -> false end)

      assert {:error, :shared_secrets_not_enabled} = Devices.issue_shared_secret_auth(device, user)
      assert Devices.list_shared_secret_auths(device) == []
      assert AuditLogs.logs_for(device) == []
    end
  end

  test "a user who issued a key keeps it attributed to them, so they cannot be hard deleted", %{device: device} do
    user = Fixtures.user_fixture()
    {:ok, _auth} = Devices.issue_shared_secret_auth(device, user)

    assert_raise Postgrex.Error, ~r/device_shared_secret_auths_created_by_id_fkey/, fn ->
      Repo.delete_all(from(u in User, where: u.id == ^user.id))
    end
  end

  describe "create_device_with_shared_secret_auth/3" do
    test "creates the device and its shared secret together, and audits it", %{product: product, user: user} do
      assert {:ok, {device, auth}} =
               Devices.create_device_with_shared_secret_auth(product, %{identifier: "provisioned-device"}, user)

      assert auth.device_id == device.id
      assert auth.created_by_id == user.id
      assert [%{id: id}] = Devices.list_shared_secret_auths(device)
      assert id == auth.id
      assert [%{actor_id: actor_id}] = AuditLogs.logs_for(device)
      assert actor_id == user.id
    end

    test "creates no secret when the device cannot be created", %{product: product, user: user} do
      params = %{identifier: "provisioned-device"}

      assert {:ok, _} = Devices.create_device_with_shared_secret_auth(product, params, user)
      assert {:error, %Changeset{}} = Devices.create_device_with_shared_secret_auth(product, params, user)

      assert Repo.aggregate(SharedSecretAuth, :count) == 1
    end

    test "creates no device when its secret can't be created", %{product: product} do
      params = %{identifier: "provisioned-device"}
      # No such user, so the secret's created_by foreign key fails after the
      # device has been inserted.
      missing_user = %User{id: -1, name: "Missing"}

      assert {:error, %Changeset{errors: [created_by_id: _]}} =
               Devices.create_device_with_shared_secret_auth(product, params, missing_user)

      assert {:error, :not_found} = Devices.get_device_by(identifier: "provisioned-device")
    end

    test "creates no device when shared secrets aren't enabled", %{product: product, user: user} do
      stub(NervesHub.DeviceLink, :shared_secrets_enabled?, fn -> false end)
      params = %{identifier: "provisioned-device"}

      assert {:error, :shared_secrets_not_enabled} =
               Devices.create_device_with_shared_secret_auth(product, params, user)

      assert {:error, :not_found} = Devices.get_device_by(identifier: "provisioned-device")
    end
  end

  describe "create_device_with_certificate/4" do
    setup do
      key = X509.PrivateKey.new_ec(:secp256r1)
      %{otp_cert: X509.Certificate.self_signed(key, "/CN=provisioned-device")}
    end

    test "creates the device with its certificate, which then identifies it", %{
      product: product,
      user: user,
      otp_cert: otp_cert
    } do
      assert {:ok, device} =
               Devices.create_device_with_certificate(product, %{identifier: "provisioned-device"}, user, otp_cert)

      assert {:ok, %Device{id: id}} = Certificates.get_device_by_x509(otp_cert)
      assert id == device.id
    end

    test "creates no device when its certificate belongs to another", %{
      product: product,
      user: user,
      otp_cert: otp_cert
    } do
      assert {:ok, _} = Devices.create_device_with_certificate(product, %{identifier: "first-device"}, user, otp_cert)

      assert {:error, %Changeset{data: %DeviceCertificate{}}} =
               Devices.create_device_with_certificate(product, %{identifier: "second-device"}, user, otp_cert)

      assert {:error, :not_found} = Devices.get_device_by(identifier: "second-device")
    end

    test "saves no certificate when the device can't be created", %{product: product, user: user, otp_cert: otp_cert} do
      assert {:error, %Changeset{data: %Device{}}} =
               Devices.create_device_with_certificate(product, %{identifier: ""}, user, otp_cert)

      assert {:error, _} = Certificates.get_device_by_x509(otp_cert)
    end
  end

  describe "mark_last_used/1" do
    test "records when a key was last used, without touching updated_at", %{device: device} do
      {:ok, auth} = Devices.create_shared_secret_auth(device)

      assert :ok = Devices.mark_last_used(auth)

      reloaded = Repo.reload(auth)
      assert %DateTime{} = reloaded.last_used
      assert reloaded.updated_at == auth.updated_at
    end

    test "leaves a recent mark alone", %{device: device} do
      {:ok, auth} = Devices.create_shared_secret_auth(device)
      recent = DateTime.add(DateTime.utc_now(:second), -60, :second)
      {:ok, auth} = auth |> Changeset.change(last_used: recent) |> Repo.update()

      assert :ok = Devices.mark_last_used(auth)

      assert Repo.reload(auth).last_used == recent
    end

    test "replaces a mark older than 15 minutes", %{device: device} do
      {:ok, auth} = Devices.create_shared_secret_auth(device)
      stale = DateTime.add(DateTime.utc_now(:second), -16 * 60, :second)
      {:ok, auth} = auth |> Changeset.change(last_used: stale) |> Repo.update()

      assert :ok = Devices.mark_last_used(auth)

      assert DateTime.after?(Repo.reload(auth).last_used, stale)
    end
  end

  describe "deactivate_shared_secret_auth/3" do
    test "stops the key from authenticating, keeps it on the device, and audits it", %{
      device: device,
      user: user
    } do
      {:ok, auth} = Devices.create_shared_secret_auth(device)

      assert {:ok, %{deactivated_at: %DateTime{}}} = Devices.deactivate_shared_secret_auth(device, auth.key, user)
      assert {:error, :not_found} = Devices.get_shared_secret_auth(auth.key)
      assert [%{deactivated_at: %DateTime{}, deactivated_by: deactivated_by}] = Devices.list_shared_secret_auths(device)
      assert deactivated_by.id == user.id

      assert [audit_log] = AuditLogs.logs_for(device)
      assert audit_log.actor_id == user.id

      assert audit_log.description ==
               "User #{user.name} deactivated shared secret #{auth.key} for device #{device.identifier}"
    end

    test "closes the connections made with the key, and no others", %{device: device, user: user} do
      {:ok, auth} = Devices.create_shared_secret_auth(device)
      Phoenix.PubSub.subscribe(NervesHub.PubSub, DeviceEvents.shared_secret_topic(auth.key))
      Phoenix.PubSub.subscribe(NervesHub.PubSub, "device_socket:#{device.id}")

      assert {:ok, _} = Devices.deactivate_shared_secret_auth(device, auth.key, user)

      shared_secret_topic = DeviceEvents.shared_secret_topic(auth.key)
      assert_receive %Broadcast{event: "disconnect", topic: ^shared_secret_topic}
      refute_receive %Broadcast{event: "disconnect"}
    end

    test "returns not found for an already deactivated key, and leaves it as it was", %{
      device: device,
      user: user
    } do
      {:ok, auth} = Devices.create_shared_secret_auth(device)
      {:ok, deactivated} = Devices.deactivate_shared_secret_auth(device, auth.key, user)
      Phoenix.PubSub.subscribe(NervesHub.PubSub, DeviceEvents.shared_secret_topic(auth.key))

      assert {:error, :not_found} = Devices.deactivate_shared_secret_auth(device, auth.key, user)
      assert Repo.get!(SharedSecretAuth, auth.id).deactivated_at == deactivated.deactivated_at
      assert [_] = AuditLogs.logs_for(device)
      refute_receive %Broadcast{event: "disconnect"}
    end

    test "returns not found for another device's key, and leaves it active", %{
      device: device,
      product: product,
      user: user
    } do
      {:ok, other_device} =
        Devices.create_device(product, %{identifier: "other-device"})

      {:ok, other_auth} = Devices.create_shared_secret_auth(other_device)

      assert {:error, :not_found} = Devices.deactivate_shared_secret_auth(device, other_auth.key, user)
      assert {:ok, _} = Devices.get_shared_secret_auth(other_auth.key)
      assert AuditLogs.logs_for(other_device) == []
    end
  end

  describe "tracking update attempts and verifying eligibility" do
    test "resets update attempts on successful update", %{device: device, deployment_group: deployment_group} do
      Fixtures.failed_update_attempts(device, 1, DateTime.add(DateTime.utc_now(), -60, :second))
      assert %{total: 1} = Updates.failure_counts([device], deployment_group)[device.id]

      # As a node on the previous release counts them
      {1, _} = Device |> where(id: ^device.id) |> Repo.update_all(set: [update_attempts: [DateTime.utc_now(:second)]])

      {:ok, device} = FirmwareUpdates.firmware_update_successful(device, device.firmware_metadata)
      assert Updates.failure_counts([device], deployment_group) == %{}
      assert Repo.reload(device).update_attempts == []
    end

    test "ends an inflight update as succeeded, and keeps it", %{
      device: device,
      deployment_group: deployment_group
    } do
      deployment_group = Repo.preload(deployment_group, :org)

      {:ok, inflight_update} = DeviceEvents.schedule_update(device.id, deployment_group)

      {:ok, _device} = FirmwareUpdates.firmware_update_successful(device, device.firmware_metadata)

      assert %DeviceUpdateAttempt{status: :succeeded, ended_at: %DateTime{}} = Repo.reload(inflight_update)
      assert is_nil(FirmwareUpdates.inflight_update_for(device))
    end

    test "increments the deployment's updated count", %{
      device: device,
      deployment_group: deployment_group
    } do
      deployment_group = Repo.preload(deployment_group, :org)

      assert deployment_group.current_updated_devices == 0

      {:ok, _inflight_update} = DeviceEvents.schedule_update(device.id, deployment_group)

      {:ok, _device} = FirmwareUpdates.firmware_update_successful(device, device.firmware_metadata)

      deployment_group = Repo.reload(deployment_group)
      assert deployment_group.current_updated_devices == 1
    end

    test "device updates successfully", %{device: device, deployment_group: deployment_group} do
      {:ok, device} = update_firmware_uuid(device, Ecto.UUID.generate())

      Fixtures.failed_update_attempts(device, 1)

      {:ok, device} = Updates.verify_update_eligibility(device, deployment_group)

      assert device.update_mode == :automatic
      refute device.updates_blocked_until
    end

    test "device updates successfully after a few attempts", %{
      device: device,
      deployment_group: deployment_group
    } do
      {:ok, device} = update_firmware_uuid(device, Ecto.UUID.generate())

      Fixtures.failed_update_attempts(device, 2)

      {:ok, device} = Updates.verify_update_eligibility(device, deployment_group)

      assert device.update_mode == :automatic
      refute device.updates_blocked_until
    end

    test "device updates successfully after a few attempts over a long period of time", state do
      %{device: device, deployment_group: deployment_group} = state

      deployment_group = %{
        deployment_group
        | device_failure_threshold: 6,
          device_failure_rate_amount: 3
      }

      {:ok, device} = update_firmware_uuid(device, Ecto.UUID.generate())

      now = DateTime.utc_now()

      Fixtures.failed_update_attempts(device, 1, DateTime.add(now, -3600, :second))
      Fixtures.failed_update_attempts(device, 1, DateTime.add(now, -1200, :second))
      Fixtures.failed_update_attempts(device, 1, now)

      {:ok, device} = Updates.verify_update_eligibility(device, deployment_group)

      assert device.update_mode == :automatic
      refute device.updates_blocked_until
    end

    test "device already matches the firmware of the deployment", state do
      %{device: device, deployment_group: deployment_group} = state

      {:error, :up_to_date, _device} = Updates.verify_update_eligibility(device, deployment_group)
    end

    test "device should be rejected for updates based on threshold rate and have it's inflight updates cleared",
         state do
      %{device: device, deployment_group: deployment_group} = state
      deployment_group = %{deployment_group | device_failure_threshold: 6}
      deployment_group = Repo.preload(deployment_group, :org)

      {:ok, device} = update_firmware_uuid(device, Ecto.UUID.generate())
      {:ok, _inflight_update} = DeviceEvents.schedule_update(device.id, deployment_group)

      now = DateTime.utc_now()

      Fixtures.failed_update_attempts(device, 1, DateTime.add(now, -3600, :second))
      Fixtures.failed_update_attempts(device, 1, DateTime.add(now, -1200, :second))
      Fixtures.failed_update_attempts(device, 3, DateTime.add(now, -500, :second))
      Fixtures.failed_update_attempts(device, 1, now)

      {:error, :updates_blocked, device} =
        Updates.verify_update_eligibility(device, deployment_group)

      assert device.updates_blocked_until
      assert Updates.failure_counts([device], deployment_group) == %{}
      assert FirmwareUpdates.count_inflight_updates_for(deployment_group) == 0
    end

    test "device should be rejected for updates based on attempt rate and have it's inflight updates cleared",
         state do
      %{device: device, deployment_group: deployment_group} = state
      deployment_group = Repo.preload(deployment_group, :org)

      {:ok, device} = update_firmware_uuid(device, Ecto.UUID.generate())
      {:ok, _inflight_update} = DeviceEvents.schedule_update(device.id, deployment_group)

      now = DateTime.utc_now()

      for seconds_ago <- [13, 10, 5, 2, 0] do
        Fixtures.failed_update_attempts(device, 1, DateTime.add(now, -seconds_ago, :second))
      end

      {:error, :updates_blocked, device} =
        Updates.verify_update_eligibility(device, deployment_group)

      assert device.updates_blocked_until
      assert Updates.failure_counts([device], deployment_group) == %{}
      assert FirmwareUpdates.count_inflight_updates_for(deployment_group) == 0
    end

    test "device in penalty box should be rejected for updates and have it's inflight updates cleared",
         state do
      %{device: device, deployment_group: deployment_group} = state
      deployment_group = Repo.preload(deployment_group, :org)

      {:ok, device} = update_firmware_uuid(device, Ecto.UUID.generate())

      now = DateTime.utc_now()

      # future time
      device = %{device | updates_blocked_until: DateTime.add(now, 1, :second)}
      {:ok, _inflight_update} = DeviceEvents.schedule_update(device.id, deployment_group)

      {:error, :updates_blocked, _device} =
        Updates.verify_update_eligibility(device, deployment_group, now)

      assert FirmwareUpdates.count_inflight_updates_for(deployment_group) == 0

      # now
      device = %{device | updates_blocked_until: now}
      {:ok, _device} = Updates.verify_update_eligibility(device, deployment_group, now)

      # past time
      device = %{device | updates_blocked_until: DateTime.add(now, -1, :second)}
      {:ok, _device} = Updates.verify_update_eligibility(device, deployment_group, now)
    end
  end

  describe "DeviceEvents.schedule_update/3" do
    test "update payload uses the default firmware url", %{device: device, deployment_group: deployment_group} do
      {:ok, device} = update_firmware_uuid(device, Ecto.UUID.generate())

      deployment_group = Repo.preload(deployment_group, :org)

      topic = "device:#{device.id}"
      Phoenix.PubSub.subscribe(NervesHub.PubSub, topic)

      {:ok, _inflight_update} = DeviceEvents.schedule_update(device.id, deployment_group)

      # check that the first device was told to update
      assert_receive %Broadcast{
                       topic: ^topic,
                       event: "update",
                       payload: %{
                         firmware_url: firmware_url
                       }
                     },
                     500

      assert String.starts_with?(firmware_url, "http://localhost:1234")
    end

    test "update payload uses the Orgs `firmware_proxy_url` setting", %{
      device: device,
      deployment_group: deployment_group
    } do
      Org
      |> where(id: ^deployment_group.org_id)
      |> Repo.update_all(set: [settings: %Org.Settings{firmware_proxy_url: "https://files.customer.com/download"}])

      {:ok, device} = update_firmware_uuid(device, Ecto.UUID.generate())

      deployment_group = Repo.preload(deployment_group, :org)

      topic = "device:#{device.id}"
      Phoenix.PubSub.subscribe(NervesHub.PubSub, topic)

      {:ok, _inflight_update} = DeviceEvents.schedule_update(device.id, deployment_group)

      # check that the first device was told to update
      assert_receive %Broadcast{
                       topic: ^topic,
                       event: "update",
                       payload: %{
                         firmware_url: firmware_url
                       }
                     },
                     500

      assert String.starts_with?(firmware_url, "https://files.customer.com/download?firmware=")
    end
  end

  describe "inflight updates" do
    test "clears expired inflight updates", %{device: device, deployment_group: deployment_group} do
      Fixtures.inflight_update(device, deployment_group)

      topic = "internal:device:#{device.id}"

      PubSub.subscribe(device.id)

      refute_receive %Broadcast{topic: ^topic, event: "firmware_update_progress", payload: %{"stage" => "expired"}},
                     1_000

      assert 0 = FirmwareUpdates.expire_inflight_updates()

      FirmwareUpdates.clear_inflight_update(device)

      Fixtures.inflight_update(device, deployment_group)

      updated_at =
        DateTime.utc_now()
        |> DateTime.shift(hour: -1)
        |> DateTime.truncate(:second)

      assert {1, _} =
               DeviceUpdateAttempt
               |> where([i], i.device_id == ^device.id)
               |> Repo.update_all(set: [updated_at: updated_at])

      task = Task.async(fn -> FirmwareUpdates.expire_inflight_updates() end)

      assert 1 = Task.await(task)

      assert_receive %Broadcast{topic: ^topic, event: "firmware_update_progress", payload: %{"stage" => "expired"}},
                     1_000
    end
  end

  defp update_firmware_uuid(device, uuid) do
    firmware_metadata = %{
      architecture: "x86_64",
      platform: "platform",
      product: "valid product",
      version: "1.0.0",
      uuid: uuid
    }

    Devices.update_firmware_metadata(device, firmware_metadata, :unknown, false)
  end

  describe "device health reports" do
    test "create new device health", %{device: device} do
      assert {:ok, %Devices.DeviceHealth{id: health_id}} =
               Health.save_device_health(%{"device_id" => device.id, "status" => :healthy})

      assert %{latest_health: %{id: ^health_id, status: :healthy}} =
               Devices.get_device(device.id, [:latest_health])
    end

    test "a second report replaces the row rather than appending", %{device: device} do
      {:ok, %{id: health_id}} =
        Health.save_device_health(%{"device_id" => device.id, "status" => :healthy})

      {:ok, %{id: ^health_id}} =
        Health.save_device_health(%{"device_id" => device.id, "status" => :unhealthy})

      assert %{latest_health: %{status: :unhealthy}} = Devices.get_device(device.id, [:latest_health])
      assert Repo.aggregate(where(Devices.DeviceHealth, device_id: ^device.id), :count) == 1
    end

    test "a report that agrees with the stored verdict writes nothing", %{device: device} do
      verdict = %{
        "device_id" => device.id,
        "status" => :warning,
        "status_reasons" => %{"warning" => %{"cpu_usage_percent" => %{"value" => 60}}}
      }

      {:ok, %{updated_at: written_at}} = Health.save_device_health(verdict)

      assert {:ok, :unchanged} = Health.save_device_health(verdict)

      # Untouched, not rewritten with the same values.
      assert %{latest_health: %{updated_at: ^written_at, status: :warning}} =
               Devices.get_device(device.id, [:latest_health])
    end

    test "a changed reason writes even when the status is the same", %{device: device} do
      base = %{"device_id" => device.id, "status" => :warning}

      {:ok, _} = Health.save_device_health(Map.put(base, "status_reasons", %{"warning" => %{"cpu" => 1}}))

      assert {:ok, %Devices.DeviceHealth{}} =
               Health.save_device_health(Map.put(base, "status_reasons", %{"warning" => %{"cpu" => 2}}))
    end

    test "moving to and from a nil reason is a change", %{device: device} do
      {:ok, _} = Health.save_device_health(%{"device_id" => device.id, "status" => :healthy})

      assert {:ok, %Devices.DeviceHealth{}} =
               Health.save_device_health(%{
                 "device_id" => device.id,
                 "status" => :healthy,
                 "status_reasons" => %{"warning" => %{"cpu" => 1}}
               })

      assert {:ok, %Devices.DeviceHealth{}} =
               Health.save_device_health(%{"device_id" => device.id, "status" => :healthy, "status_reasons" => nil})
    end
  end

  describe "update_deployment_group/2" do
    test "updates deployment and broadcasts 'devices/deployment-updated'", %{
      device: device,
      deployment_group: deployment_group
    } do
      refute device.deployment_id

      NervesHubWeb.Endpoint.subscribe("device:#{device.id}")
      device = Deployments.update_deployment_group(device, deployment_group)

      assert device.deployment_id == deployment_group.id
      assert_receive %{event: "deployment_updated"}
    end

    test "broadcasts device-added when device is added to a deployment group", %{
      user: user,
      deployment_group: deployment_group,
      org_key: org_key,
      product: product,
      device: device,
      tmp_dir: tmp_dir
    } do
      # Create new device firmware and target firmware to ensure delta doesn't already exist
      device_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      target_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      # Update device to use the new device firmware
      {:ok, device} = Devices.update_firmware_metadata(device, %{"uuid" => device_firmware.uuid}, :unknown, false)

      {:ok, deployment_group} =
        ManagedDeployments.update_deployment_group(
          deployment_group,
          %{
            concurrent_updates: 2,
            delta_updatable: true
          },
          user
        )

      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(deployment_group, target_firmware, nil, user, %{})

      deployment_topic = DeploymentOrchestratorEvents.topic(deployment_group)
      :ok = DeploymentOrchestratorEvents.subscribe(deployment_group)

      _device = Deployments.update_deployment_group(device, deployment_group)

      # Assert that the device-added event was broadcast
      assert_receive %Broadcast{topic: ^deployment_topic, event: "device-added"}, 500
    end

    test "triggers delta generation when device is added to a delta-updatable deployment group", %{
      user: user,
      deployment_group: deployment_group,
      org_key: org_key,
      product: product,
      device: device,
      tmp_dir: tmp_dir
    } do
      # Create new device firmware and target firmware to ensure delta doesn't already exist
      device_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      target_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      # Update device to use the new device firmware
      {:ok, device} = Devices.update_firmware_metadata(device, %{"uuid" => device_firmware.uuid}, :unknown, false)

      {:ok, deployment_group} =
        ManagedDeployments.update_deployment_group(
          deployment_group,
          %{
            concurrent_updates: 2,
            delta_updatable: true
          },
          user
        )

      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(deployment_group, target_firmware, nil, user, %{})

      _device = Deployments.update_deployment_group(device, deployment_group)

      # Delta generation happens inline in the transaction
      # Assert that delta generation job was enqueued for the new firmware pair
      assert_enqueued(
        worker: FirmwareDeltaBuilder,
        args: %{"source_id" => device_firmware.id, "target_id" => target_firmware.id}
      )
    end

    # Devices joining together each start the group's missing deltas in their
    # own transaction. Each insert locks its row until commit, so two joins
    # taking the same rows in different orders deadlock. Starting them in one
    # order, whatever order the devices are found in, is what prevents it.
    test "starts the group's deltas in one order", %{
      org: org,
      org_key: org_key,
      product: product,
      user: user,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      deployment_group =
        Fixtures.deployment_group_fixture(target, %{is_active: true, delta_updatable: true, user: user})

      # Already in the group, on firmware with no delta started yet
      sources =
        for _ <- 1..6 do
          source = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
          _ = Fixtures.device_fixture(org, product, source, %{deployment_id: deployment_group.id})
          source
        end

      # A handful of rows gets a sorting plan, which returns them in order by
      # chance. A larger group gets a hashing one, which does not; force that.
      _ = Repo.query!("SET LOCAL enable_sort = off")

      _ =
        Fixtures.device_fixture(org, product, List.first(sources))
        |> Deployments.update_deployment_group(deployment_group)

      started =
        FirmwareDelta
        |> order_by(:id)
        |> select([fd], {fd.source_id, fd.target_id})
        |> Repo.all()

      assert started == Enum.sort(for source <- sources, do: {source.id, target.id})
    end
  end

  describe "move_many_to_deployment_group/3" do
    test "many devices can be moved to a deployment group", %{
      deployment_group: deployment_group,
      device: device1,
      device2: device2,
      user: user
    } do
      refute Repo.exists?(where(Device, [d], d.deployment_id == ^deployment_group.id))

      %{updated: count} = BulkActions.move_many_to_deployment_group([device1.id, device2.id], deployment_group, user)

      assert count == 2

      assert Repo.aggregate(where(Device, [d], d.deployment_id == ^deployment_group.id), :count) == 2
    end

    test "accepts an Ecto.Query for the first argument", %{
      deployment_group: deployment_group,
      device: device1,
      device2: device2,
      user: user
    } do
      refute Repo.exists?(where(Device, [d], d.deployment_id == ^deployment_group.id))

      device_ids = [device1.id, device2.id]

      %{ok: count} =
        Device
        |> where([d], d.id in ^device_ids)
        |> BulkActions.move_many_to_deployment_group(deployment_group, user)

      assert count == 2

      assert Repo.aggregate(where(Device, [d], d.deployment_id == ^deployment_group.id), :count) == 2
    end

    test "broadcasts bulk-devices-added when a group (bulk) of devices are added to a deployment group", %{
      deployment_group: deployment_group,
      org_key: org_key,
      product: product,
      device: device1,
      device2: device2,
      user: user,
      tmp_dir: tmp_dir
    } do
      # Create new device firmware and target firmware to ensure delta doesn't already exist
      device_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      target_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      # Update devices to use the new device firmware
      {:ok, device1} = Devices.update_firmware_metadata(device1, %{"uuid" => device_firmware.uuid}, :unknown, false)
      {:ok, device2} = Devices.update_firmware_metadata(device2, %{"uuid" => device_firmware.uuid}, :unknown, false)

      {:ok, deployment_group} =
        ManagedDeployments.update_deployment_group(
          deployment_group,
          %{
            concurrent_updates: 2,
            delta_updatable: true
          },
          user
        )

      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(deployment_group, target_firmware, nil, user, %{})

      deployment_topic = DeploymentOrchestratorEvents.topic(deployment_group)
      :ok = DeploymentOrchestratorEvents.subscribe(deployment_group)

      BulkActions.move_many_to_deployment_group([device1.id, device2.id], deployment_group, user)

      # Assert that the bulk-devices-added event was broadcast
      assert_receive %Broadcast{topic: ^deployment_topic, event: "bulk-devices-added"}, 500
    end

    test "triggers delta generation when a group (bulk) of devices are added to a delta-updatable deployment group", %{
      deployment_group: deployment_group,
      org_key: org_key,
      product: product,
      device: device1,
      device2: device2,
      user: user,
      tmp_dir: tmp_dir
    } do
      # Create new device firmware and target firmware to ensure delta doesn't already exist
      device_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      target_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      # Update devices to use the new device firmware
      {:ok, device1} = Devices.update_firmware_metadata(device1, %{"uuid" => device_firmware.uuid}, :unknown, false)
      {:ok, device2} = Devices.update_firmware_metadata(device2, %{"uuid" => device_firmware.uuid}, :unknown, false)

      {:ok, deployment_group} =
        ManagedDeployments.update_deployment_group(
          deployment_group,
          %{
            concurrent_updates: 2,
            delta_updatable: true
          },
          user
        )

      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(deployment_group, target_firmware, nil, user, %{})

      BulkActions.move_many_to_deployment_group([device1.id, device2.id], deployment_group, user)

      # Delta generation happens inline in the transaction
      # Assert that delta generation job was enqueued for the new firmware pair
      assert_enqueued(
        worker: FirmwareDeltaBuilder,
        args: %{"source_id" => device_firmware.id, "target_id" => target_firmware.id}
      )
    end
  end

  describe "move/3 and network identities" do
    test "an identity moves organisation with its device", %{device: device, user: user, tmp_dir: tmp_dir} do
      # The identity names an organisation of its own, and that is what other
      # networks resolve its key to. Left behind, this device would keep
      # answering for the organisation it just left, and be placed on that
      # organisation's network by anything using it.
      other_org = Fixtures.org_fixture(user, %{name: "receiving-org"})
      target_product = Fixtures.product_fixture(user, other_org)

      identity = Fixtures.network_identity_fixture(device, %{identifier: "moves-with-me"})
      assert identity.org_id == device.org_id

      {:ok, moved} = Devices.move(device, target_product, user)

      assert moved.org_id == other_org.id
      assert Repo.reload!(identity).org_id == other_org.id

      assert {:ok, %{org_id: resolved}} =
               NetworkIdentities.get_owner_by_identifier(:iroh, "moves-with-me")

      assert resolved == other_org.id
      _ = tmp_dir
    end

    test "identities for other devices are left alone", %{
      device: device,
      user: user,
      org: org,
      product: product,
      firmware: firmware
    } do
      untouched_device = Fixtures.device_fixture(org, product, firmware, %{identifier: "stays-put"})
      untouched = Fixtures.network_identity_fixture(untouched_device, %{identifier: "not-moving"})

      other_org = Fixtures.org_fixture(user, %{name: "receiving-org-2"})
      target_product = Fixtures.product_fixture(user, other_org)
      _ = Fixtures.network_identity_fixture(device, %{identifier: "moving"})

      {:ok, _} = Devices.move(device, target_product, user)

      assert Repo.reload!(untouched).org_id == org.id
    end
  end

  describe "move/3 and components" do
    test "a device's components move product with it", %{device: device, user: user} do
      info = %DeviceInfo{device_id: device.id, org_id: device.org_id, product_id: device.product_id}

      component = %{
        "namespace" => "mcu",
        "vendor" => "raspberrypi",
        "model" => "rp2350",
        "serial" => "e6614c311b4a2c2f"
      }

      {:ok, entries} = Components.parse([component], DateTime.utc_now())
      :ok = Components.sync_snapshot(info, entries)

      other_org = Fixtures.org_fixture(user, %{name: "component-org"})
      target_product = Fixtures.product_fixture(user, other_org)
      {:ok, _} = Devices.move(device, target_product, user)

      assert [%{product_id: product_id}] = Components.list_for_device(device)
      assert product_id == target_product.id
    end
  end

  describe "delete_device/1 and components" do
    test "a deleted device's components leave the product's counts", %{device: device, product: product} do
      info = %DeviceInfo{device_id: device.id, org_id: device.org_id, product_id: device.product_id}

      component = %{
        "namespace" => "zigbee",
        "vendor" => "1286",
        "model" => "SNZB-04P",
        "serial" => "00:12:4b:00:2a:3f:91:c7",
        "reachable" => false
      }

      {:ok, entries} = Components.parse([component], DateTime.utc_now())
      :ok = Components.sync_snapshot(info, entries)
      assert Components.product_missing_count(product) == 1

      {:ok, _} = Devices.delete_device(device)

      assert Components.list_for_device(device) == []
      assert Components.product_missing_count(product) == 0
    end
  end

  describe "move/3 and signing keys" do
    setup %{user: user} do
      target_org = Fixtures.org_fixture(user, %{name: "key-receiving-org"})
      target_product = Fixtures.product_fixture(user, target_org)

      # Not the user who registered the key, so the copy can be seen to record
      # who moved the device rather than carry the original creator over.
      mover = Fixtures.user_fixture()

      %{target_org: target_org, target_product: target_product, mover: mover}
    end

    test "a move to another org copies the key the device's firmware is signed with", %{
      device: device,
      org_key: org_key,
      target_org: target_org,
      target_product: target_product,
      mover: mover
    } do
      {:ok, _} = Devices.move(device, target_product, mover)

      assert [copied] = Accounts.list_org_keys(target_org.id, false)
      assert copied.name == org_key.name
      assert copied.key == org_key.key
      assert copied.scheme == :ed25519
      assert copied.created_by_id == mover.id
    end

    test "the copied key keeps its scheme", %{
      org: org,
      user: user,
      target_org: target_org,
      mover: mover,
      tmp_dir: tmp_dir
    } do
      esp_product = Fixtures.esp_idf_product_fixture(user, org)
      esp_key = Fixtures.esp_idf_key_fixture(org, user)
      {:ok, path} = EspIdf.create_firmware(esp_product.name, dir: tmp_dir)
      {:ok, esp_firmware} = Firmwares.create_firmware(org, path)
      esp_device = Fixtures.device_fixture(org, esp_product, esp_firmware)

      target_product = Fixtures.esp_idf_product_fixture(user, target_org)

      {:ok, _} = Devices.move(esp_device, target_product, mover)

      assert [copied] = Accounts.list_org_keys(target_org.id, false)
      assert copied.key == esp_key.key
      assert copied.scheme == :secure_boot_v2_rsa
    end

    # A firmware's uuid is only unique within a product, so the lookup can find
    # the device's firmware more than once in the org it is leaving.
    test "firmware held by more than one product is copied once", %{
      device: device,
      firmware: firmware,
      org: org,
      org_key: org_key,
      user: user,
      target_org: target_org,
      target_product: target_product,
      mover: mover,
      tmp_dir: tmp_dir
    } do
      other_product = Fixtures.product_fixture(user, org)
      other_firmware = Fixtures.firmware_fixture(org_key, other_product, %{dir: tmp_dir})

      {1, _} =
        Firmware
        |> where(id: ^other_firmware.id)
        |> Repo.update_all(set: [uuid: firmware.uuid])

      {:ok, _} = Devices.move(device, target_product, mover)

      assert [copied] = Accounts.list_org_keys(target_org.id, false)
      assert copied.key == org_key.key
    end

    test "a move that fails copies nothing", %{
      device: device,
      target_org: target_org,
      target_product: target_product,
      mover: mover
    } do
      # A soft deleted device refuses the update the move is made of.
      {:ok, deleted} = Devices.delete_device(device)

      assert {:error, :move, _changeset, _} = Devices.move(deleted, target_product, mover)

      assert Accounts.list_org_keys(target_org.id, false) == []
    end

    test "a target org that already has the key gets no second copy", %{
      device: device,
      org_key: org_key,
      user: user,
      target_org: target_org,
      target_product: target_product,
      mover: mover
    } do
      {:ok, existing} =
        Accounts.create_org_key(target_org, user, %{
          name: "same-key-other-name",
          key: org_key.key
        })

      {:ok, _} = Devices.move(device, target_product, mover)

      assert [kept] = Accounts.list_org_keys(target_org.id, false)
      assert kept.id == existing.id
    end

    test "a key whose name the target org already uses is skipped, and the move goes ahead", %{
      device: device,
      org_key: org_key,
      user: user,
      target_org: target_org,
      target_product: target_product,
      mover: mover
    } do
      {other_public_key, _private_key} = :crypto.generate_key(:eddsa, :ed25519)

      {:ok, existing} =
        Accounts.create_org_key(target_org, user, %{
          name: org_key.name,
          key: Base.encode64(other_public_key)
        })

      # The copy runs in the move's transaction, so a unique violation raised
      # here would abort the move rather than skip the key.
      assert {:ok, moved} = Devices.move(device, target_product, mover)
      assert moved.org_id == target_org.id

      assert [kept] = Accounts.list_org_keys(target_org.id, false)
      assert kept.id == existing.id
      assert kept.key == existing.key
    end
  end

  describe "move_many/3" do
    test "many devices can be moved to a product", %{
      org: org,
      device: device1,
      device2: device2,
      user: user
    } do
      target_product = Fixtures.product_fixture(user, org)

      refute Repo.exists?(where(Device, [d], d.product_id == ^target_product.id))

      %{ok: moved_list} = BulkActions.move_many([device1, device2], target_product, user)

      assert length(moved_list) == 2

      assert Repo.aggregate(where(Device, [d], d.product_id == ^target_product.id), :count) == 2
    end

    test "accepts an Ecto.Query for the first argument", %{
      org: org,
      device: device1,
      device2: device2,
      user: user
    } do
      target_product = Fixtures.product_fixture(user, org)

      refute Repo.exists?(where(Device, [d], d.product_id == ^target_product.id))

      %{ok: count} =
        Device
        |> where([d], d.id in [^device1.id, ^device2.id])
        |> BulkActions.move_many(target_product, user)

      assert count == 2

      assert Repo.aggregate(where(Device, [d], d.product_id == ^target_product.id), :count) == 2
    end
  end

  describe "clear_deployment_group/2" do
    test "clears deployment and broadcasts 'devices/deployment-cleared'", %{
      device: device,
      deployment_group: deployment_group
    } do
      device = Deployments.update_deployment_group(device, deployment_group)

      NervesHubWeb.Endpoint.subscribe("device:#{device.id}")
      device = Deployments.clear_deployment_group(device)

      refute device.deployment_id
      assert_receive %{event: "deployment_updated"}
    end
  end

  describe "available_for_update/2" do
    test "when deployment_group.queue_management is set to FIFO", %{
      deployment_group: deployment_group,
      device: device1 = %{id: device1_id},
      org: org,
      product: product
    } do
      assert deployment_group.queue_management == :FIFO

      device2 =
        %{id: device2_id} =
        Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)

      device3 =
        %{id: device3_id} =
        Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)

      device4 =
        %{id: device4_id} =
        Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)

      Enum.with_index([device1, device2, device3, device4], fn device, index ->
        Ecto.Changeset.change(%DeviceConnection{}, %{
          device_id: device.id,
          established_at: DateTime.utc_now() |> DateTime.add(index + 1, :minute),
          last_seen_at: DateTime.utc_now(),
          status: :connected
        })
        |> Repo.insert!()

        {:ok, device} =
          Devices.update_firmware_metadata(
            device,
            Map.from_struct(%{
              device.firmware_metadata
              | uuid: Ecto.UUID.generate(version: 7)
            }),
            :unknown,
            false
          )

        {:ok, _} = Devices.update_device(device, %{deployment_id: deployment_group.id})
      end)

      assert [%{id: ^device1_id}, %{id: ^device2_id}, %{id: ^device3_id}, %{id: ^device4_id}] =
               Updates.available_for_update(deployment_group, 10)
    end

    test "when deployment_group.queue_management is set to LIFO",
         %{
           deployment_group: deployment_group,
           device: device1 = %{id: device1_id},
           org: org,
           product: product,
           user: user
         } do
      {:ok, deployment_group} =
        ManagedDeployments.update_deployment_group(
          deployment_group,
          %{
            enable_priority_updates: true
          },
          user
        )

      {:ok, device1} = Devices.update_device(device1, %{first_seen_at: DateTime.utc_now()})

      device2 =
        %{id: device2_id} =
        Fixtures.device_fixture(org, product, deployment_group.current_release.firmware, %{
          first_seen_at: DateTime.utc_now() |> DateTime.add(-1, :day)
        })

      device3 =
        %{id: device3_id} =
        Fixtures.device_fixture(org, product, deployment_group.current_release.firmware, %{
          first_seen_at: DateTime.utc_now() |> DateTime.add(-7, :day)
        })

      device4 =
        %{id: device4_id} =
        Fixtures.device_fixture(org, product, deployment_group.current_release.firmware, %{
          first_seen_at: DateTime.utc_now() |> DateTime.add(-3, :day)
        })

      Enum.each([device1, device2, device3, device4], fn device ->
        Ecto.Changeset.change(%DeviceConnection{}, %{
          device_id: device.id,
          established_at: DateTime.utc_now(),
          last_seen_at: DateTime.utc_now(),
          status: :connected
        })
        |> Repo.insert!()

        {:ok, device} =
          Devices.update_firmware_metadata(
            device,
            Map.from_struct(%{
              device.firmware_metadata
              | uuid: Ecto.UUID.generate(version: 7)
            }),
            :unknown,
            false
          )

        {:ok, _} = Devices.update_device(device, %{deployment_id: deployment_group.id})
      end)

      assert [%{id: ^device1_id}, %{id: ^device2_id}, %{id: ^device4_id}, %{id: ^device3_id}] =
               Updates.available_for_update(%{deployment_group | queue_management: :LIFO}, 10)
    end

    test "filters devices by release_network_interfaces when specified", %{
      deployment_group: deployment_group,
      org: org,
      product: product,
      user: user
    } do
      # Update deployment group to only allow wifi and ethernet
      {:ok, deployment_group} =
        ManagedDeployments.update_deployment_group(
          deployment_group,
          %{release_network_interfaces: [:wifi, :ethernet]},
          user
        )

      # Create devices with different network interfaces
      device_wifi = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)
      device_ethernet = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)
      device_cellular = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)
      device_unknown = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)

      # Set up connections, interfaces, and different firmware versions for all devices
      for {device, interface} <- [
            {device_wifi, "wlan0"},
            {device_ethernet, "eth0"},
            {device_cellular, "wwan0"},
            {device_unknown, "hmmmmmmm"}
          ] do
        humanized = DeviceConnection.humanized_network_interface_name(interface)

        Ecto.Changeset.change(%DeviceConnection{}, %{
          device_id: device.id,
          established_at: DateTime.utc_now(),
          last_seen_at: DateTime.utc_now(),
          status: :connected,
          network_interface: humanized
        })
        |> Repo.insert!()

        {:ok, device} =
          Devices.update_firmware_metadata(
            device,
            Map.from_struct(%{
              device.firmware_metadata
              | uuid: Ecto.UUID.generate(version: 7)
            }),
            :unknown,
            false
          )

        {:ok, _} = Devices.update_device(device, %{deployment_id: deployment_group.id})
      end

      # Only wifi and ethernet devices should be available for update
      available = Updates.available_for_update(deployment_group, 10)
      device_ids = Enum.map(available, & &1.id) |> Enum.sort()

      expected_ids = [device_wifi.id, device_ethernet.id] |> Enum.sort()

      assert device_ids == expected_ids
      refute device_cellular.id in device_ids
      refute device_unknown.id in device_ids
    end

    test "allows all network interfaces when release_network_interfaces is empty", %{
      deployment_group: deployment_group,
      org: org,
      product: product
    } do
      # Default is empty array - should allow all interfaces
      assert deployment_group.release_network_interfaces == []

      # Create devices with different network interfaces
      device_wifi = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)
      device_cellular = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)

      # Set up connections and different firmware versions
      for {device, interface} <- [{device_wifi, "wlan0"}, {device_cellular, "wwan0"}] do
        humanized = DeviceConnection.humanized_network_interface_name(interface)

        Ecto.Changeset.change(%DeviceConnection{}, %{
          device_id: device.id,
          established_at: DateTime.utc_now(),
          last_seen_at: DateTime.utc_now(),
          status: :connected,
          network_interface: humanized
        })
        |> Repo.insert!()

        {:ok, device} =
          Devices.update_firmware_metadata(
            device,
            Map.from_struct(%{
              device.firmware_metadata
              | uuid: Ecto.UUID.generate(version: 7)
            }),
            :unknown,
            false
          )

        {:ok, _} = Devices.update_device(device, %{deployment_id: deployment_group.id})
      end

      # All devices should be available when no filter is set
      available = Updates.available_for_update(deployment_group, 10)
      device_ids = Enum.map(available, & &1.id) |> Enum.sort()

      assert device_wifi.id in device_ids
      assert device_cellular.id in device_ids
    end

    test "filters devices by release_tags when specified", %{
      deployment_group: deployment_group,
      org: org,
      product: product,
      user: user
    } do
      # Update deployment group to only deploy to devices with both "production" AND "beta" tags
      {:ok, deployment_group} =
        ManagedDeployments.update_deployment_group(
          deployment_group,
          %{release_tags: ["production", "beta"]},
          user
        )

      # Create devices with different tags
      device_both = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)
      device_prod_only = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)
      device_beta_only = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)
      device_no_tags = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)

      # Set tags on devices
      {:ok, device_both} = Devices.update_device(device_both, %{tags: ["production", "beta", "critical"]})
      {:ok, device_prod_only} = Devices.update_device(device_prod_only, %{tags: ["production"]})
      {:ok, device_beta_only} = Devices.update_device(device_beta_only, %{tags: ["beta"]})
      {:ok, device_no_tags} = Devices.update_device(device_no_tags, %{tags: []})

      # Set up connections and different firmware versions for all devices
      for device <- [device_both, device_prod_only, device_beta_only, device_no_tags] do
        Ecto.Changeset.change(%DeviceConnection{}, %{
          device_id: device.id,
          established_at: DateTime.utc_now(),
          last_seen_at: DateTime.utc_now(),
          status: :connected
        })
        |> Repo.insert!()

        {:ok, device} =
          Devices.update_firmware_metadata(
            device,
            Map.from_struct(%{
              device.firmware_metadata
              | uuid: Ecto.UUID.generate(version: 7)
            }),
            :unknown,
            false
          )

        {:ok, _} = Devices.update_device(device, %{deployment_id: deployment_group.id})
      end

      # Only devices with BOTH production AND beta tags should be available
      available = Updates.available_for_update(deployment_group, 10)
      device_ids = Enum.map(available, & &1.id) |> Enum.sort()

      expected_ids = [device_both.id] |> Enum.sort()

      assert device_ids == expected_ids
      refute device_prod_only.id in device_ids
      refute device_beta_only.id in device_ids
      refute device_no_tags.id in device_ids
    end

    test "allows all tags when release_tags is empty", %{
      deployment_group: deployment_group,
      org: org,
      product: product
    } do
      # Default is empty array - should allow all tags
      assert deployment_group.release_tags == []

      # Create devices with different tags
      device_tagged = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)
      device_no_tags = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)

      {:ok, device_tagged} = Devices.update_device(device_tagged, %{tags: ["test"]})

      # Set up connections and different firmware versions
      for device <- [device_tagged, device_no_tags] do
        Ecto.Changeset.change(%DeviceConnection{}, %{
          device_id: device.id,
          established_at: DateTime.utc_now(),
          last_seen_at: DateTime.utc_now(),
          status: :connected
        })
        |> Repo.insert!()

        {:ok, device} =
          Devices.update_firmware_metadata(
            device,
            Map.from_struct(%{
              device.firmware_metadata
              | uuid: Ecto.UUID.generate(version: 7)
            }),
            :unknown,
            false
          )

        {:ok, _} = Devices.update_device(device, %{deployment_id: deployment_group.id})
      end

      # All devices should be available when no filter is set
      available = Updates.available_for_update(deployment_group, 10)
      device_ids = Enum.map(available, & &1.id) |> Enum.sort()

      assert device_tagged.id in device_ids
      assert device_no_tags.id in device_ids
    end

    test "combines release_network_interfaces and release_tags filters", %{
      deployment_group: deployment_group,
      org: org,
      product: product,
      user: user
    } do
      # Update deployment group with both filters
      {:ok, deployment_group} =
        ManagedDeployments.update_deployment_group(
          deployment_group,
          %{
            release_network_interfaces: [:wifi, :ethernet],
            release_tags: ["production"]
          },
          user
        )

      # Create devices with different combinations
      device_wifi_prod = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)
      device_wifi_dev = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)
      device_cellular_prod = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)
      device_ethernet_prod = Fixtures.device_fixture(org, product, deployment_group.current_release.firmware)

      {:ok, device_wifi_prod} = Devices.update_device(device_wifi_prod, %{tags: ["production"]})
      {:ok, device_wifi_dev} = Devices.update_device(device_wifi_dev, %{tags: ["development"]})
      {:ok, device_cellular_prod} = Devices.update_device(device_cellular_prod, %{tags: ["production"]})
      {:ok, device_ethernet_prod} = Devices.update_device(device_ethernet_prod, %{tags: ["production"]})

      # Set up connections and different firmware versions for all devices
      for {device, interface} <- [
            {device_wifi_prod, "wlan0"},
            {device_wifi_dev, "wlan0"},
            {device_cellular_prod, "wwan0"},
            {device_ethernet_prod, "eth0"}
          ] do
        humanized = DeviceConnection.humanized_network_interface_name(interface)

        Ecto.Changeset.change(%DeviceConnection{}, %{
          device_id: device.id,
          established_at: DateTime.utc_now(),
          last_seen_at: DateTime.utc_now(),
          status: :connected,
          network_interface: humanized
        })
        |> Repo.insert!()

        {:ok, device} =
          Devices.update_firmware_metadata(
            device,
            Map.from_struct(%{
              device.firmware_metadata
              | uuid: Ecto.UUID.generate(version: 7)
            }),
            :unknown,
            false
          )

        {:ok, _} = Devices.update_device(device, %{deployment_id: deployment_group.id})
      end

      # Only wifi/ethernet devices with production tag should be available
      available = Updates.available_for_update(deployment_group, 10)
      device_ids = Enum.map(available, & &1.id) |> Enum.sort()

      expected_ids = [device_wifi_prod.id, device_ethernet_prod.id] |> Enum.sort()

      assert device_ids == expected_ids
      refute device_wifi_dev.id in device_ids
      refute device_cellular_prod.id in device_ids
    end

    # a test for https://github.com/nerves-hub/nerves_hub_web/pull/2468
    test "matches the device firmware to the deployment firmware passed in, even if the is more up to date", %{
      deployment_group: deployment_group,
      org: org,
      product: product,
      user: user,
      tmp_dir: tmp_dir
    } do
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)

      # generate new firmware and update the deployment group in the DB
      new_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      {:ok, _} =
        NervesHub.ManagedDeployments.create_deployment_release(deployment_group, new_firmware, nil, user, %{})

      # create a device using the firmware of the deployment group cached in the test
      Fixtures.device_fixture(org, product, deployment_group.current_release.firmware, %{
        deployment_id: deployment_group.id
      })

      # no devices should be available for update, avoiding the race condition
      available = Updates.available_for_update(deployment_group, 10)

      assert Enum.empty?(available)
    end

    test "excludes devices when firmware_delta exists with status :processing", %{
      deployment_group: deployment_group,
      org: org,
      product: product,
      org_key: org_key,
      user: user,
      tmp_dir: tmp_dir
    } do
      # Create source and target firmwares
      source_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      target_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      # Create a new deployment release for the target firmware
      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(
          deployment_group,
          target_firmware,
          nil,
          user,
          %{},
          broadcast: false,
          audit: false
        )

      # Create device with source firmware
      device =
        Fixtures.device_fixture(org, product, source_firmware, %{
          deployment_id: deployment_group.id
        })

      # Explicitly set device firmware metadata to match source firmware UUID
      {:ok, device} =
        Devices.update_firmware_metadata(
          device,
          Map.from_struct(%{device.firmware_metadata | uuid: source_firmware.uuid}),
          :unknown,
          false
        )

      # Set up device connection
      %DeviceConnection{}
      |> Ecto.Changeset.change(%{
        device_id: device.id,
        established_at: DateTime.utc_now(),
        last_seen_at: DateTime.utc_now(),
        status: :connected
      })
      |> Repo.insert!()

      # Create firmware_delta with status :processing
      delta =
        Fixtures.firmware_delta_fixture(source_firmware, target_firmware, %{status: :processing})

      # Verify the delta was created correctly
      assert delta.source_id == source_firmware.id
      assert delta.target_id == target_firmware.id
      assert delta.status == :processing

      # Device should NOT be available because delta is still processing
      available = Updates.available_for_update(deployment_group, 10)
      assert Enum.empty?(available)
    end

    test "excludes devices when firmware_delta exists with status :failed", %{
      deployment_group: deployment_group,
      org: org,
      product: product,
      org_key: org_key,
      user: user,
      tmp_dir: tmp_dir
    } do
      # Create source and target firmwares
      source_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      target_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      # Create a new deployment release for the target firmware
      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(
          deployment_group,
          target_firmware,
          nil,
          user,
          %{},
          broadcast: false,
          audit: false
        )

      # Create device with source firmware
      device =
        Fixtures.device_fixture(org, product, source_firmware, %{
          deployment_id: deployment_group.id
        })

      # Explicitly set device firmware metadata to match source firmware UUID
      {:ok, device} =
        Devices.update_firmware_metadata(
          device,
          Map.from_struct(%{device.firmware_metadata | uuid: source_firmware.uuid}),
          :unknown,
          false
        )

      # Set up device connection
      %DeviceConnection{}
      |> Ecto.Changeset.change(%{
        device_id: device.id,
        established_at: DateTime.utc_now(),
        last_seen_at: DateTime.utc_now(),
        status: :connected
      })
      |> Repo.insert!()

      # Create firmware_delta with status :failed
      _delta =
        Fixtures.firmware_delta_fixture(source_firmware, target_firmware, %{status: :failed})

      # Device should NOT be available because delta failed
      available = Updates.available_for_update(deployment_group, 10)
      assert Enum.empty?(available)
    end

    test "includes devices when firmware_delta exists with status :completed", %{
      deployment_group: deployment_group,
      org: org,
      product: product,
      org_key: org_key,
      tmp_dir: tmp_dir,
      user: user
    } do
      # Create source and target firmwares
      source_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      target_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      # Create a new deployment release for the target firmware
      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(
          deployment_group,
          target_firmware,
          nil,
          user,
          %{},
          broadcast: false,
          audit: false
        )

      # Create device with source firmware
      device =
        Fixtures.device_fixture(org, product, source_firmware, %{
          deployment_id: deployment_group.id
        })

      # Explicitly set device firmware metadata to match source firmware UUID
      {:ok, device} =
        Devices.update_firmware_metadata(
          device,
          Map.from_struct(%{device.firmware_metadata | uuid: source_firmware.uuid}),
          :unknown,
          false
        )

      # Set up device connection
      %DeviceConnection{}
      |> Ecto.Changeset.change(%{
        device_id: device.id,
        established_at: DateTime.utc_now(),
        last_seen_at: DateTime.utc_now(),
        status: :connected
      })
      |> Repo.insert!()

      # Create firmware_delta with status :completed
      _delta =
        Fixtures.firmware_delta_fixture(source_firmware, target_firmware, %{status: :completed})

      # Device SHOULD be available because delta is completed
      available = Updates.available_for_update(deployment_group, 10)
      assert length(available) == 1
      assert hd(available).id == device.id
    end

    test "includes devices when no firmware_delta exists", %{
      deployment_group: deployment_group,
      org: org,
      product: product,
      org_key: org_key,
      tmp_dir: tmp_dir,
      user: user
    } do
      # Create source and target firmwares
      source_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      target_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      # Create a new deployment release for the target firmware
      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(
          deployment_group,
          target_firmware,
          nil,
          user,
          %{},
          broadcast: false,
          audit: false
        )

      # Create device with source firmware
      device =
        Fixtures.device_fixture(org, product, source_firmware, %{
          deployment_id: deployment_group.id
        })

      # Explicitly set device firmware metadata to match source firmware UUID
      {:ok, device} =
        Devices.update_firmware_metadata(
          device,
          Map.from_struct(%{device.firmware_metadata | uuid: source_firmware.uuid}),
          :unknown,
          false
        )

      # Set up device connection
      %DeviceConnection{}
      |> Ecto.Changeset.change(%{
        device_id: device.id,
        established_at: DateTime.utc_now(),
        last_seen_at: DateTime.utc_now(),
        status: :connected
      })
      |> Repo.insert!()

      # No firmware_delta created - device will use full firmware

      # Device SHOULD be available because no delta exists (will use full firmware)
      available = Updates.available_for_update(deployment_group, 10)
      assert length(available) == 1
      assert hd(available).id == device.id
    end

    test "includes devices when no matching firmware found for the device UUID", %{
      deployment_group: deployment_group,
      org: org,
      product: product,
      org_key: org_key,
      tmp_dir: tmp_dir,
      user: user
    } do
      # Create target firmware for deployment group
      target_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      # Create a new deployment release for the target firmware
      {:ok, {_release, deployment_group}} =
        ManagedDeployments.create_deployment_release(
          deployment_group,
          target_firmware,
          nil,
          user,
          %{},
          broadcast: false,
          audit: false
        )

      # Create device with deployment_id
      device =
        Fixtures.device_fixture(org, product, target_firmware, %{
          deployment_id: deployment_group.id
        })

      # Set up device connection
      %DeviceConnection{}
      |> Ecto.Changeset.change(%{
        device_id: device.id,
        established_at: DateTime.utc_now(),
        last_seen_at: DateTime.utc_now(),
        status: :connected
      })
      |> Repo.insert!()

      # Update device firmware_metadata to a UUID that doesn't exist in the firmwares table
      {:ok, device} =
        Devices.update_firmware_metadata(
          device,
          %{"uuid" => Ecto.UUID.generate(version: 7)},
          :unknown,
          false
        )

      # Device SHOULD be available even though source firmware UUID doesn't exist
      # (subquery will return nil, LEFT JOIN will have no firmware_delta match)
      available = Updates.available_for_update(deployment_group, 10)
      assert length(available) == 1
      assert hd(available).id == device.id
    end

    test "is not misled by deleted firmware sharing a uuid with what a device runs", %{
      deployment_group: deployment_group,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      current_firmware = deployment_group.current_release.firmware
      old_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      _ = Fixtures.deleted_firmware_twin_fixture(current_firmware)
      _ = Fixtures.deleted_firmware_twin_fixture(old_firmware)

      # Already on the current release, so there is nothing to offer it
      on_current = Fixtures.device_fixture(org, product, current_firmware, %{deployment_id: deployment_group.id})

      # Behind, and offered the update once
      %{id: behind_id} =
        behind = Fixtures.device_fixture(org, product, old_firmware, %{deployment_id: deployment_group.id})

      for device <- [on_current, behind] do
        %DeviceConnection{}
        |> Ecto.Changeset.change(%{
          device_id: device.id,
          established_at: DateTime.utc_now(),
          last_seen_at: DateTime.utc_now(),
          status: :connected
        })
        |> Repo.insert!()
      end

      assert [%{id: ^behind_id}] = Updates.available_for_update(deployment_group, 10)
    end
  end

  describe "resolve_update/1" do
    test "returns a delta firmware url if it exists", %{
      org: org,
      user: user,
      product: product,
      tmp_dir: tmp_dir
    } do
      new_org_key = Fixtures.org_key_fixture(org, user, tmp_dir)

      old_firmware =
        Fixtures.firmware_fixture(new_org_key, product, %{
          fwup_version: "1.13.0",
          dir: tmp_dir
        })
        |> Ecto.Changeset.change(delta_updatable: true)
        |> Repo.update!()

      new_firmware =
        Fixtures.firmware_fixture(new_org_key, product, %{
          fwup_version: "1.13.0",
          dir: tmp_dir
        })
        |> Ecto.Changeset.change(delta_updatable: true)
        |> Repo.update!()

      deployment_group =
        Fixtures.deployment_group_fixture(new_firmware, %{
          name: "Delta deployment updates",
          is_active: true,
          delta_updatable: true,
          user: user
        })

      device =
        Fixtures.device_fixture(org, product, old_firmware, %{
          status: :provisioned,
          deployment_id: deployment_group.id,
          fwup_version: "1.13.0"
        })
        |> Repo.preload(:deployment_group)

      delta = Fixtures.firmware_delta_fixture(old_firmware, new_firmware)

      {:ok, delta_url} = Firmwares.get_firmware_url(delta)

      update_payload = Updates.resolve_update(device)

      assert delta_url == update_payload.firmware_url
    end

    test "returns a delta firmware url if it exists for the product the device belongs to", %{
      user: user,
      tmp_dir: tmp_dir
    } do
      # two orgs which the same user belongs to
      {:ok, org_one} = Accounts.create_org(user, %{name: "One-Org"})
      {:ok, org_two} = Accounts.create_org(user, %{name: "Two-Org"})

      org_key_one = Fixtures.org_key_fixture(org_one, user, tmp_dir)
      org_key_two = Fixtures.org_key_fixture(org_two, user, tmp_dir)

      # two products with the same name (this test uploads two firmwares sharing
      # a version, so it opts out of the unique-firmware-version requirement)
      {:ok, product_one} =
        Products.create_product(org_one, %{
          name: "Same Product Name",
          require_unique_firmware_version: false
        })

      {:ok, _product_two} =
        Products.create_product(org_two, %{
          name: "Same Product Name",
          require_unique_firmware_version: false
        })

      # create some firmware which can be uploaded to each org
      {:ok, _} =
        Fwup.create_firmware(tmp_dir, "old-firmware", %{
          product: "Same Product Name",
          fwup_version: "1.13.0"
        })

      # sign and upload for org one
      {:ok, signed_firmware_one} =
        Fwup.sign_firmware(
          tmp_dir,
          org_key_one.name,
          "old-firmware",
          "old-firmware-signed-one"
        )

      {:ok, old_firmware_one} = Firmwares.create_firmware(org_one, signed_firmware_one)

      old_firmware_one
      |> Ecto.Changeset.change(delta_updatable: true)
      |> Repo.update!()

      # sign and upload for org two
      {:ok, old_signed_firmware_two} =
        Fwup.sign_firmware(
          tmp_dir,
          org_key_two.name,
          "old-firmware",
          "old-firmware-signed-two"
        )

      {:ok, old_firmware_two} = Firmwares.create_firmware(org_two, old_signed_firmware_two)

      old_firmware_two
      |> Ecto.Changeset.change(delta_updatable: true)
      |> Repo.update!()

      # and now create some new firmware which can be uploaded to each org
      {:ok, _} =
        Fwup.create_firmware(tmp_dir, "new-firmware", %{
          product: "Same Product Name",
          fwup_version: "1.13.0"
        })

      # sign and upload for org one
      {:ok, new_signed_firmware_one} =
        Fwup.sign_firmware(
          tmp_dir,
          org_key_one.name,
          "new-firmware",
          "new-firmware-signed-one"
        )

      {:ok, new_firmware_one} = Firmwares.create_firmware(org_one, new_signed_firmware_one)

      new_firmware_one
      |> Ecto.Changeset.change(delta_updatable: true)
      |> Repo.update!()

      # sign and upload for org two
      {:ok, new_signed_firmware_two} =
        Fwup.sign_firmware(
          tmp_dir,
          org_key_two.name,
          "new-firmware",
          "new-firmware-signed-two"
        )

      {:ok, new_firmware_two} = Firmwares.create_firmware(org_two, new_signed_firmware_two)

      new_firmware_two
      |> Ecto.Changeset.change(delta_updatable: true)
      |> Repo.update!()

      # create a deployment group for org one with the new firmware
      deployment_group =
        Fixtures.deployment_group_fixture(new_firmware_one, %{
          name: "Delta deployment updates",
          is_active: true,
          delta_updatable: true,
          user: user
        })

      # and a device using the old firmware, ready to receive an update
      device =
        Fixtures.device_fixture(org_one, product_one, old_firmware_one, %{
          status: :provisioned,
          deployment_id: deployment_group.id,
          fwup_version: "1.13.0"
        })
        |> Repo.preload(:deployment_group)

      # create a delta firmware for the device
      delta = Fixtures.firmware_delta_fixture(old_firmware_one, new_firmware_one)

      {:ok, delta_url} = Firmwares.get_firmware_url(delta)

      update_payload = Updates.resolve_update(device)

      # confirm that the firmware url is the delta firmware url
      assert delta_url == update_payload.firmware_url
    end

    test "returns no update for a device that has not reported its firmware yet", %{
      org: org,
      product: product,
      firmware: firmware,
      deployment_group: deployment_group
    } do
      # a device given a deployment group before it ever connected is like this
      # between its socket connecting and its channel join recording its firmware
      device =
        Fixtures.device_fixture(org, product, firmware, %{
          status: :provisioned,
          deployment_id: deployment_group.id,
          firmware_metadata: nil
        })

      assert %UpdatePayload{update_available: false} = Updates.resolve_update(device)
    end
  end

  describe "get_device_firmware_for_delta_generation_by_deployment_group/1" do
    test "returns distinct firmware source and target ids", %{
      org_key: org_key,
      product: product,
      org: org,
      deployment_group: deployment_group,
      firmware: firmware,
      tmp_dir: tmp_dir
    } do
      firmware2 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      firmware3 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      firmware4 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      _ =
        Fixtures.device_fixture(org, product, firmware2)
        |> Deployments.update_deployment_group(deployment_group)

      _ =
        Fixtures.device_fixture(org, product, firmware2)
        |> Deployments.update_deployment_group(deployment_group)

      _ =
        Fixtures.device_fixture(org, product, firmware3)
        |> Deployments.update_deployment_group(deployment_group)

      _ =
        Fixtures.device_fixture(org, product, firmware3)
        |> Deployments.update_deployment_group(deployment_group)

      _ =
        Fixtures.device_fixture(org, product, firmware4)
        |> Deployments.update_deployment_group(deployment_group)

      pairs =
        Deployments.get_device_firmware_for_delta_generation_by_deployment_group(deployment_group.id)

      assert length(pairs) == 3
      assert Enum.member?(pairs, {firmware2.id, firmware.id})
      assert Enum.member?(pairs, {firmware3.id, firmware.id})
      assert Enum.member?(pairs, {firmware4.id, firmware.id})
    end

    test "leaves out deleted firmware", %{
      org_key: org_key,
      product: product,
      org: org,
      user: user,
      deployment_group: deployment_group,
      firmware: firmware,
      tmp_dir: tmp_dir
    } do
      # Already on the release's firmware, whose uuid a deleted row also carries
      _ = Fixtures.deleted_firmware_twin_fixture(firmware)

      _ =
        Fixtures.device_fixture(org, product, firmware)
        |> Deployments.update_deployment_group(deployment_group)

      # On firmware that has since been deleted, with no file left to build from
      deleted_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      _ =
        Fixtures.device_fixture(org, product, deleted_firmware)
        |> Deployments.update_deployment_group(deployment_group)

      {:ok, _} = Firmwares.delete_firmware(deleted_firmware, user)

      assert Deployments.get_device_firmware_for_delta_generation_by_deployment_group(deployment_group.id) == []
    end
  end

  describe "delta_ready?/2" do
    test "returns false when no matching delta for source is found", %{
      device: device,
      firmware: firmware,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      firmware2 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      _ = Fixtures.firmware_delta_fixture(firmware2, firmware)

      refute Firmwares.delta_ready?(device, firmware2)
    end

    test "returns false when no matching delta for target is found", %{
      device: device,
      firmware: firmware,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      firmware2 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      firmware3 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      _ = Fixtures.firmware_delta_fixture(firmware, firmware2)

      refute Firmwares.delta_ready?(device, firmware3)
    end

    test "returns false when no matching delta that's completed is found", %{
      device: device,
      firmware: firmware,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      firmware2 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      _ = Fixtures.firmware_delta_fixture(firmware, firmware2, %{status: :processing})

      refute Firmwares.delta_ready?(device, firmware2)
    end

    test "returns true when no completed delta is found", %{
      device: device,
      firmware: firmware,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      firmware2 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      %{status: :completed} = Fixtures.firmware_delta_fixture(firmware, firmware2)

      assert Firmwares.delta_ready?(device, firmware2)
    end

    test "finds the delta when a deleted firmware shares the device's firmware uuid", %{
      device: device,
      firmware: firmware,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      _ = Fixtures.deleted_firmware_twin_fixture(firmware)
      firmware2 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      delta = Fixtures.firmware_delta_fixture(firmware, firmware2)

      assert Firmwares.delta_ready?(device, firmware2)
      assert {:ok, found} = Firmwares.get_delta(device, firmware2)
      assert found.id == delta.id
    end
  end

  describe "get_delta_or_firmware_url/2" do
    test "returns delta url when delta is ready", %{
      device: device,
      deployment_group: deployment_group,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      target_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      _ = Fixtures.firmware_delta_fixture(deployment_group.current_release.firmware, target_firmware)
      device = %{device | firmware_metadata: %{device.firmware_metadata | fwup_version: "1.13.0"}}

      deployment_group = %{
        deployment_group
        | delta_updatable: true,
          current_release: %{deployment_group.current_release | firmware: %{target_firmware | delta_updatable: true}}
      }

      {:ok, firmware} = Firmwares.get_delta_or_firmware(device, deployment_group)

      {:ok, url} = Firmwares.get_firmware_url(firmware)

      assert String.ends_with?(url, ".delta.fw")
    end

    test "returns firmware url when deployment group and firmware are not delta updatable", %{
      device: device,
      deployment_group: deployment_group,
      firmware: firmware
    } do
      refute deployment_group.delta_updatable
      refute firmware.delta_updatable

      {:ok, firmware} = Firmwares.get_delta_or_firmware(device, deployment_group)

      {:ok, url} = Firmwares.get_firmware_url(firmware)

      assert String.ends_with?(url, "#{firmware.uuid}.fw")
    end

    test "returns firmware url when deployment_group is not delta updatable", %{
      device: device,
      deployment_group: deployment_group,
      firmware: firmware
    } do
      deployment_group = %{
        deployment_group
        | delta_updatable: false,
          current_release: %DeploymentRelease{firmware: %{firmware | delta_updatable: true}}
      }

      {:ok, firmware} = Firmwares.get_delta_or_firmware(device, deployment_group)

      {:ok, url} = Firmwares.get_firmware_url(firmware)

      assert String.ends_with?(url, "#{firmware.uuid}.fw")
    end

    test "returns firmware url when firmware is not delta updatable", %{
      device: device,
      deployment_group: deployment_group,
      firmware: firmware
    } do
      deployment_group = %{
        deployment_group
        | delta_updatable: true,
          current_release: %DeploymentRelease{
            firmware: %{firmware | delta_updatable: false}
          }
      }

      {:ok, firmware} = Firmwares.get_delta_or_firmware(device, deployment_group)

      {:ok, url} = Firmwares.get_firmware_url(firmware)

      assert String.ends_with?(url, "#{firmware.uuid}.fw")
    end

    test "returns the full firmware if device does not support deltas", %{
      device: device,
      deployment_group: deployment_group,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      target_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      _ = Fixtures.firmware_delta_fixture(deployment_group.current_release.firmware, target_firmware)

      deployment_group = %{
        deployment_group
        | delta_updatable: true,
          current_release: %{deployment_group.current_release | firmware: %{target_firmware | delta_updatable: true}}
      }

      assert {:ok, %Firmware{}} = Firmwares.get_delta_or_firmware(device, deployment_group)
    end

    test "returns the full firmware if delta isn't ready", %{
      device: device,
      deployment_group: deployment_group,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      target_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      _ =
        Fixtures.firmware_delta_fixture(deployment_group.current_release.firmware, target_firmware, %{
          status: :processing
        })

      device = %{device | firmware_metadata: %{device.firmware_metadata | fwup_version: "1.13.0"}}

      deployment_group = %{
        deployment_group
        | delta_updatable: true,
          current_release: %{deployment_group.current_release | firmware: %{target_firmware | delta_updatable: true}}
      }

      assert {:ok, %Firmware{}} = Firmwares.get_delta_or_firmware(device, deployment_group)
    end

    test "returns full firmware url when source firmware can't be found", %{
      device: device,
      deployment_group: deployment_group,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      target_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      _ =
        Fixtures.firmware_delta_fixture(deployment_group.current_release.firmware, target_firmware, %{
          status: :processing
        })

      device = %{device | firmware_metadata: %{device.firmware_metadata | uuid: "abc123"}}

      deployment_group = %{
        deployment_group
        | delta_updatable: true,
          current_release: %{deployment_group.current_release | firmware: %{target_firmware | delta_updatable: true}}
      }

      {:ok, firmware} = Firmwares.get_delta_or_firmware(device, deployment_group)

      {:ok, url} = Firmwares.get_firmware_url(firmware)

      assert String.ends_with?(url, "#{target_firmware.uuid}.fw")
    end
  end

  describe "remove_many_from_deployment_group/2" do
    test "removes deployment group from devices that have one", %{
      product: product,
      device: device,
      device2: device2,
      deployment_group: deployment_group
    } do
      Repo.update!(Changeset.change(device, deployment_id: deployment_group.id))
      Repo.update!(Changeset.change(device2, deployment_id: deployment_group.id))

      %{ok: count} = BulkActions.remove_many_from_deployment_group({[device.id, device2.id], product})

      assert count == 2

      assert Repo.get!(Device, device.id).deployment_id == nil
      assert Repo.get!(Device, device2.id).deployment_id == nil
    end

    test "supports an Ecto.Query for the first argument", %{
      device: device,
      device2: device2,
      deployment_group: deployment_group
    } do
      Repo.update!(Changeset.change(device, deployment_id: deployment_group.id))
      Repo.update!(Changeset.change(device2, deployment_id: deployment_group.id))

      %{ok: count} =
        Device
        |> where([d], d.id in [^device.id, ^device2.id])
        |> BulkActions.remove_many_from_deployment_group()

      assert count == 2

      assert Repo.get!(Device, device.id).deployment_id == nil
      assert Repo.get!(Device, device2.id).deployment_id == nil
    end

    test "only counts devices that had a deployment group", %{
      product: product,
      device: device,
      device2: device2,
      deployment_group: deployment_group
    } do
      Repo.update!(Changeset.change(device, deployment_id: deployment_group.id))
      # device2 has no deployment group

      %{ok: count} = BulkActions.remove_many_from_deployment_group({[device.id, device2.id], product})

      assert count == 1
    end

    test "returns zero when no devices have a deployment group", %{
      product: product,
      device: device
    } do
      refute device.deployment_id

      %{ok: count} = BulkActions.remove_many_from_deployment_group({[device.id], product})

      assert count == 0
    end
  end

  describe "filter/3 health preload" do
    setup %{device: device} do
      {:ok, _} =
        Health.save_device_health(%{
          "device_id" => device.id,
          "status" => "warning",
          "status_reasons" => %{"warning" => %{"cpu_temp" => %{"value" => 41.2, "threshold" => 40}}}
        })

      :ok
    end

    test "loads what the device list renders", %{product: product, user: user, device: device} do
      health = filtered_health(product, user, device)

      assert health.status == :warning
      assert health.status_reasons == %{"warning" => %{"cpu_temp" => %{"value" => 41.2, "threshold" => 40}}}
    end

    defp filtered_health(product, user, device) do
      opts = %{
        sort: {:asc, :identifier},
        filters: %{display_deleted: "exclude", identifier: device.identifier}
      }

      {[%Device{} = filtered], _meta} = Devices.filter(product, user, opts)

      filtered.latest_health
    end
  end

  describe "filter/3 with Pinned only" do
    # The user pinned device; another member of the org pinned device2.
    setup %{org: org, user: user, device: device, device2: device2} do
      other_user = Fixtures.user_fixture()
      {:ok, _} = Accounts.add_org_user(org, other_user, %{role: :view})
      {:ok, _} = Pinning.pin_device(user.id, device.id)
      {:ok, _} = Pinning.pin_device(other_user.id, device2.id)

      %{other_user: other_user, filters: %{DeviceFiltering.default_filters() | is_pinned: true}}
    end

    test "lists only the devices the user pinned", context do
      %{product: product, user: user, other_user: other_user, filters: filters} = context

      assert pinned_ids(product, user, filters) == [context.device.id]
      assert pinned_ids(product, other_user, filters) == [context.device2.id]
    end

    test "counts only the user's pinned devices, like any other filter", context do
      %{product: product, user: user, device: device, filters: filters} = context
      Fixtures.device_connection_fixture(device, %{status: :connected})
      Fixtures.device_connection_fixture(context.device2, %{status: :connected})

      assert %{"all" => 1, "online" => 1, "offline" => 0} = Devices.state_counts(product, user, %{filters: filters})

      assert Devices.facet_counts(product, user, %{filters: filters}, %{connection: ["connected"]}) == %{
               connection: %{"connected" => 1}
             }
    end

    test "builds the query bulk actions use from only the user's pinned devices", context do
      %{product: product, user: user, filters: filters} = context

      ids =
        product
        |> Devices.filter_query(user, %{sort: {:asc, :identifier}, filters: filters})
        |> Repo.all()
        |> Enum.map(& &1.id)

      assert ids == [context.device.id]
    end

    defp pinned_ids(product, user, filters) do
      {devices, _meta} = Devices.filter(product, user, %{sort: {:asc, :identifier}, filters: filters})
      Enum.map(devices, & &1.id)
    end
  end

  describe "count_by_product/2" do
    test "counts each product's devices, leaving out deleted ones", context do
      %{user: user, org: org, product: product, device: device} = context

      other_product = Fixtures.product_fixture(user, org)
      {:ok, _} = Devices.delete_device(device)

      assert Devices.count_by_product([product.id, other_product.id], user) == %{product.id => 2}
    end

    test "counts only the devices a role limited to tags can see", %{org: org, product: product, device: device} do
      {:ok, _} = Devices.update_device(device, %{tags: ["support"]})

      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})

      assert Devices.count_by_product([product.id], member) == %{product.id => 1}
    end

    test "is empty for no products", %{user: user} do
      assert Devices.count_by_product([], user) == %{}
    end
  end

  describe "state_counts/3" do
    # device: online and unhealthy; device2: online and installing an update;
    # device3: last seen 15 days ago; failing: blocked after failed updates.
    setup %{org: org, product: product, firmware: firmware, device: device, device2: device2, device3: device3} do
      Fixtures.device_connection_fixture(device, %{status: :connected})
      Fixtures.device_connection_fixture(device2, %{status: :connected})

      Fixtures.device_connection_fixture(device3, %{
        status: :disconnected,
        last_seen_at: DateTime.add(DateTime.utc_now(), -15, :day)
      })

      {:ok, _} = Health.save_device_health(%{"device_id" => device.id, "status" => "unhealthy"})
      Fixtures.inflight_update(device2, firmware)

      failing = Fixtures.device_fixture(org, product, firmware, %{tags: ["field"]})

      Repo.update_all(
        where(Device, id: ^failing.id),
        set: [updates_blocked_until: DateTime.add(DateTime.utc_now(), 1, :hour), consecutive_failed_updates: 3]
      )

      %{failing: failing}
    end

    test "counts each tab's devices in one query", %{product: product, user: user} do
      opts = %{filters: DeviceFiltering.default_filters()}

      # device3 hasn't been seen in 15 days, which doesn't need attention.
      assert Devices.state_counts(product, user, opts) == %{
               "all" => 4,
               "attention" => 2,
               "online" => 2,
               "updating" => 1,
               "offline" => 2,
               "unhealthy" => 1,
               "failing" => 1,
               "anomaly" => 0,
               "peers" => 0,
               "problems" => 2,
               "held" => 0,
               "pending" => 0
             }
    end

    test "applies the other filters but not the state or reason", %{product: product, user: user} do
      filters = %{DeviceFiltering.default_filters() | tags: "field", state: "online", reason: "unhealthy"}

      assert Devices.state_counts(product, user, %{filters: filters}) == %{
               "all" => 1,
               "attention" => 1,
               "online" => 0,
               "updating" => 0,
               "offline" => 1,
               "unhealthy" => 0,
               "failing" => 1,
               "anomaly" => 0,
               "peers" => 0,
               "problems" => 1,
               "held" => 0,
               "pending" => 0
             }
    end

    test "agrees with the devices each tab lists", %{product: product, user: user} do
      counts = Devices.state_counts(product, user, %{filters: DeviceFiltering.default_filters()})

      for state <- DeviceFiltering.states() do
        opts = %{sort: {:asc, :identifier}, filters: %{DeviceFiltering.default_filters() | state: state}}
        {_devices, meta} = Devices.filter(product, user, opts)

        assert meta.total_count == counts[state], "#{state} lists #{meta.total_count}, counted #{counts[state]}"
      end
    end

    test "facet_counts/4 counts each choice with the other filters but not its own", context do
      %{product: product, user: user, device: device} = context
      filters = %{DeviceFiltering.default_filters() | health_status: "healthy", connection: "connected"}
      facets = %{health_status: ["unhealthy", "unknown"], connection: ["connected", "not_seen"], updates: ["sickly"]}

      assert Devices.facet_counts(product, user, %{filters: filters}, facets) == %{
               # online: device (unhealthy) and device2 (unknown)
               health_status: %{"unhealthy" => 1, "unknown" => 1},
               # healthy: none, so every choice is 0
               connection: %{"connected" => 0, "not_seen" => 0},
               updates: %{}
             }

      {devices, _meta} =
        Devices.filter(product, user, %{
          sort: {:asc, :identifier},
          filters: %{filters | health_status: "unhealthy"}
        })

      assert Enum.map(devices, & &1.id) == [device.id]
    end

    test "lists each reason's devices, as many as it counts", context do
      %{product: product, user: user, device: device, device3: device3, failing: failing} = context
      counts = Devices.state_counts(product, user, %{filters: DeviceFiltering.default_filters()})

      expected = %{
        "unhealthy" => [device.id],
        "failing" => [failing.id],
        "not_seen" => [device3.id],
        "anomaly" => [],
        "peers" => []
      }

      for reason <- DeviceFiltering.reasons() do
        filters = %{DeviceFiltering.default_filters() | state: "attention", reason: reason}
        {devices, meta} = Devices.filter(product, user, %{sort: {:asc, :identifier}, filters: filters})

        assert meta.total_count == counts[reason]
        assert Enum.map(devices, & &1.id) == expected[reason], "#{reason} listed the wrong devices"
      end
    end
  end

  describe "the Needs attention tab's anomalies" do
    # device: unhealthy, and an anomaly of its own; device2: an anomaly of its
    # own, confirmed; device3: unlike its peers on memory, suspected.
    setup %{product: product, device: device, device2: device2, device3: device3} do
      product = set_anomalies(product, :on)
      {:ok, _} = Health.save_device_health(%{"device_id" => device.id, "status" => "unhealthy"})

      {:ok, _} = Anomalies.suspect(product.id, episode(device, "basic"))
      {:ok, %{id: confirmed}} = Anomalies.suspect(product.id, episode(device2, "basic"))
      {:ok, _} = Anomalies.confirm(confirmed, %{confirmed_at: DateTime.utc_now()})
      {:ok, _} = Anomalies.suspect(product.id, episode(device3, "peers", %{"family" => "memory"}))

      %{product: product}
    end

    test "count as reasons, and split the tab into sections", %{product: product, user: user} do
      counts = Devices.state_counts(product, user, %{filters: DeviceFiltering.default_filters()})

      assert Map.take(counts, ~w(attention unhealthy anomaly peers problems held pending)) == %{
               "attention" => 3,
               "unhealthy" => 1,
               "anomaly" => 2,
               "peers" => 1,
               "problems" => 1,
               "held" => 1,
               "pending" => 1
             }
    end

    test "list each section's devices, as many as it counts", context do
      %{product: product, user: user, device: device, device2: device2, device3: device3} = context
      counts = Devices.state_counts(product, user, %{filters: DeviceFiltering.default_filters()})
      expected = %{"problems" => [device.id], "held" => [device2.id], "pending" => [device3.id]}

      for section <- DeviceFiltering.sections() do
        filters = %{DeviceFiltering.default_filters() | state: "attention"}
        opts = %{sort: {:asc, :identifier}, filters: filters, section: section}
        {devices, meta} = Devices.filter(product, user, opts)

        assert meta.total_count == counts[section]
        assert Enum.map(devices, & &1.id) == expected[section], "#{section} listed the wrong devices"
      end
    end

    test "list the unusual devices held first, whatever the sort", context do
      %{product: product, user: user, device2: device2, device3: device3} = context
      filters = %{DeviceFiltering.default_filters() | state: "attention"}

      for direction <- [:asc, :desc] do
        opts = %{sort: {direction, :identifier}, filters: filters, section: "unusual"}
        {devices, meta} = Devices.filter(product, user, opts)

        assert meta.total_count == 2
        assert Enum.map(devices, & &1.id) == [device2.id, device3.id]
      end
    end

    test "count every device the tab lists for the sidebar", %{product: product, user: user} do
      assert Devices.attention_count(product, user) == 3
    end

    test "narrow the peers reason to a family of metrics", %{product: product, user: user, device3: device3} do
      counts =
        Devices.state_counts(product, user, %{filters: DeviceFiltering.default_filters(), peer_families: ~w(memory cpu)})

      assert %{"peers:memory" => 1, "peers:cpu" => 0} = counts

      filters = %{DeviceFiltering.default_filters() | reason: "peers"}
      {devices, _meta} = Devices.filter(product, user, %{filters: filters, peers_family: "memory"})
      assert Enum.map(devices, & &1.id) == [device3.id]

      assert {[], _meta} = Devices.filter(product, user, %{filters: filters, peers_family: "cpu"})
    end

    test "count nothing while the product's anomalies are off", %{product: product, user: user} do
      set_anomalies(product, :off)
      counts = Devices.state_counts(product, user, %{filters: DeviceFiltering.default_filters()})

      assert Map.take(counts, ~w(attention anomaly peers held pending)) == %{
               "attention" => 1,
               "anomaly" => 0,
               "peers" => 0,
               "held" => 0,
               "pending" => 0
             }
    end

    test "count and list no device unlike its peers while the product's outliers are off", context do
      %{product: product, user: user} = context
      {:ok, product} = Products.update_product(product, %{outliers_enabled: false})

      counts =
        Devices.state_counts(product, user, %{filters: DeviceFiltering.default_filters(), peer_families: ~w(memory)})

      assert %{"anomaly" => 2, "peers" => 0, "peers:memory" => 0} = counts

      assert {[], _meta} =
               Devices.filter(product, user, %{filters: %{DeviceFiltering.default_filters() | reason: "peers"}})
    end

    test "count in preview for a server admin only", %{product: product, user: user} do
      set_anomalies(product, :preview)

      assert %{"anomaly" => 0, "peers" => 0} = Devices.state_counts(product, user, %{filters: %{}})

      admin = user |> Changeset.change(server_role: :admin) |> Repo.update!()
      assert %{"anomaly" => 2, "peers" => 1} = Devices.state_counts(product, admin, %{filters: %{}})
    end

    test "leave the peers detector's out for a member who sees only some devices", context do
      %{org: org, product: product, device2: device2, device3: device3} = context
      for d <- [device2, device3], do: {:ok, _} = Devices.update_device(d, %{tags: ["support"]})

      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})

      assert %{"all" => 2, "anomaly" => 1, "peers" => 0, "pending" => 0} =
               Devices.state_counts(product, member, %{filters: %{}})

      assert {[], _meta} =
               Devices.filter(product, member, %{filters: %{DeviceFiltering.default_filters() | reason: "peers"}})
    end

    test "count for list_summaries/3's caller as for the web UI", %{product: product, user: user} do
      {:ok, page} = Devices.list_summaries(product, user, %{filters: %{reason: "peers"}})

      assert %{"peers" => 1, "problems" => 1, "held" => 1} = page.state_counts
      assert [_device3] = page.devices
    end

    test "can't be widened by a viewer in the filters a caller passes", context do
      %{org: org, product: product, device3: device3} = context
      {:ok, _} = Devices.update_device(device3, %{tags: ["support"]})

      member = Fixtures.user_fixture()
      role = Fixtures.org_role_fixture(org, %{device_tags: ["support"]})
      {:ok, _} = Accounts.add_org_user(org, member, %{org_role_id: role.id})

      viewer = %{anomaly_modes: ["on"], sees_every_device: Ecto.Query.dynamic(true), peers?: true}
      {:ok, page} = Devices.list_summaries(product, member, %{filters: %{viewer: viewer, reason: "peers"}})

      assert page.devices == []
      assert page.state_counts["peers"] == 0
    end
  end

  defp set_anomalies(product, mode), do: product |> Product.anomalies_changeset(mode) |> Repo.update!()

  defp episode(device, detector, metadata \\ %{}) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    %{
      device_id: device.id,
      key: "mem_used_percent",
      detector: detector,
      detector_version: "1",
      started_at: DateTime.add(now, -1, :hour),
      detected_at: now,
      usual_low: 20.0,
      typical: 30.0,
      usual_high: 40.0,
      latest: 80.0,
      latest_at: now,
      peak: 80.0,
      last_outside_at: now,
      firmware_uuid: nil,
      metadata: metadata
    }
  end
end
