defmodule NervesHub.FirmwaresTest do
  use NervesHub.DataCase, async: true
  use Mimic

  import Ecto.Query

  alias NervesHub.Devices.DeviceFirmwares
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Firmwares
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.Firmwares.FirmwareDelta
  alias NervesHub.Firmwares.UpdateTool.Fwup, as: UpdateToolDefault
  alias NervesHub.Firmwares.Upload.File, as: UploadFile
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.Repo
  alias NervesHub.Support.Fwup
  alias NervesHub.Workers.DeleteFirmware
  alias NervesHub.Workers.FirmwareDeltaBuilder

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)

    {:ok,
     %{
       user: user,
       org: org,
       org_key: org_key,
       firmware: firmware,
       matching_device: device,
       product: product,
       tmp_dir: tmp_dir
     }}
  end

  describe "create_firmware/2" do
    test "remote creation failure triggers transaction rollback", %{
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      firmwares = Firmwares.get_firmwares_by_product(product.id)
      upload_file_2 = fn _, _ -> {:error, :nope} end
      filepath = Fixtures.firmware_file_fixture(org_key, product, %{dir: tmp_dir})

      assert {:error, _} = Firmwares.create_firmware(org, filepath, upload_file_2: upload_file_2)

      assert ^firmwares = Firmwares.get_firmwares_by_product(product.id)
    end

    test "enforces uuid uniqueness within a product",
         %{firmware: %{upload_metadata: %{local_path: filepath}}, org: org} do
      assert {:error, %Ecto.Changeset{errors: [uuid: {"has already been taken", [_ | _]}]}} =
               Firmwares.create_firmware(org, filepath)
    end

    test "rejects a duplicate version when the product requires unique versions",
         %{user: user, org: org, org_key: org_key, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org, %{require_unique_firmware_version: true})

      path_a = Fixtures.firmware_file_fixture(org_key, product, %{dir: tmp_dir, version: "9.9.9"})
      assert {:ok, _} = Firmwares.create_firmware(org, path_a)

      path_b = Fixtures.firmware_file_fixture(org_key, product, %{dir: tmp_dir, version: "9.9.9"})
      assert {:error, changeset} = Firmwares.create_firmware(org, path_b)
      assert "has already been taken for this product" in errors_on(changeset).version
    end

    test "allows the same version for a different platform when unique versions are required",
         %{user: user, org: org, org_key: org_key, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org, %{require_unique_firmware_version: true})

      path_a =
        Fixtures.firmware_file_fixture(org_key, product, %{dir: tmp_dir, version: "9.9.9", platform: "rpi0"})

      assert {:ok, _} = Firmwares.create_firmware(org, path_a)

      path_b =
        Fixtures.firmware_file_fixture(org_key, product, %{dir: tmp_dir, version: "9.9.9", platform: "rpi4"})

      assert {:ok, _} = Firmwares.create_firmware(org, path_b)
    end

    test "allows a duplicate version when the product does not require unique versions",
         %{user: user, org: org, org_key: org_key, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org, %{require_unique_firmware_version: false})

      path_a = Fixtures.firmware_file_fixture(org_key, product, %{dir: tmp_dir, version: "9.9.9"})
      assert {:ok, _} = Firmwares.create_firmware(org, path_a)

      path_b = Fixtures.firmware_file_fixture(org_key, product, %{dir: tmp_dir, version: "9.9.9"})
      assert {:ok, _} = Firmwares.create_firmware(org, path_b)
    end
  end

  describe "get_newest_firmware/1" do
    test "is the firmware uploaded last, whatever its version, and leaves out deleted firmware", %{
      user: user,
      org: org,
      org_key: org_key,
      firmware: firmware,
      product: product,
      tmp_dir: tmp_dir
    } do
      older_version = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "0.0.1"})

      assert Firmwares.get_newest_firmware(product).id == older_version.id

      {:ok, _} = Firmwares.delete_firmware(older_version, user)

      assert Firmwares.get_newest_firmware(product).id == firmware.id
      assert Firmwares.get_newest_firmware(Fixtures.product_fixture(user, org, %{name: "Empty"})) == nil
    end
  end

  describe "delete_firmware/2" do
    test "marks the firmware deleted and queues the file for removal", %{
      user: user,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      assert {:ok, deleted} = Firmwares.delete_firmware(firmware, user)

      assert deleted.deleted_at
      assert deleted.deleted_by_id == user.id

      assert_enqueued(
        worker: DeleteFirmware,
        args: %{
          "local_path" => firmware.upload_metadata[:local_path],
          "public_path" => firmware.upload_metadata[:public_path]
        }
      )

      # The row survives, so history can still resolve it when it asks to...
      assert {:ok, %Firmware{}} =
               Firmwares.get_firmware_by_product_and_uuid(product, firmware.uuid, include_deleted: true)

      # ...but every getter that has not asked hides it.
      assert {:error, :not_found} = Firmwares.get_firmware(org, firmware.id)
      assert {:error, :not_found} = Firmwares.get_firmware_by_product_and_uuid(product, firmware.uuid)
      refute firmware.id in Enum.map(Firmwares.get_firmwares_by_product(product.id), & &1.id)
    end

    test "deletes firmware a device has run", %{
      user: user,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)
      {:ok, metadata} = Firmwares.metadata_from_firmware(firmware)

      {:ok, _} = DeviceFirmwares.add_reported_firmware(device, metadata, :validated, false)

      # `device_firmwares` references firmwares with ON DELETE NO ACTION, which
      # is what made deleting any firmware that shipped impossible.
      assert {:ok, _} = Firmwares.delete_firmware(firmware, user)
    end

    test "refuses firmware backing a deployment group's current release", %{
      user: user,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      deployment_group = Fixtures.deployment_group_fixture(firmware, %{name: "a deployment", user: user})

      assert {:error, {:blocked, [{:current_release, [blocking_group]}]}} =
               Firmwares.delete_firmware(firmware, user)

      assert blocking_group.id == deployment_group.id
      assert is_nil(Repo.reload(firmware).deleted_at)
    end

    test "allows firmware that only a past release references", %{
      user: user,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      newer = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "1.0.1"})

      deployment_group = Fixtures.deployment_group_fixture(firmware, %{name: "a deployment", user: user})

      {:ok, _} = ManagedDeployments.create_deployment_release(deployment_group, newer, nil, user, %{})

      assert {:ok, _} = Firmwares.delete_firmware(firmware, user)
    end

    test "refuses firmware with an update in flight", %{
      user: user,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)

      {:ok, _} = Repo.insert(DeviceUpdateAttempt.manual_requested_changeset(device.id, firmware))

      assert {:error, {:blocked, [{:inflight_updates, 1}]}} = Firmwares.delete_firmware(firmware, user)
    end

    test "refuses firmware that is already deleted", %{
      user: user,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      {:ok, deleted} = Firmwares.delete_firmware(firmware, user)

      assert {:error, {:blocked, [:already_deleted]}} = Firmwares.delete_firmware(deleted, user)
    end

    test "takes its deltas and their files with it", %{
      user: user,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      other = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "1.0.1"})

      from_it = Fixtures.firmware_delta_fixture(firmware, other)
      to_it = Fixtures.firmware_delta_fixture(other, firmware)

      assert {:ok, _} = Firmwares.delete_firmware(firmware, user)

      assert {:error, :not_found} = Firmwares.get_firmware_delta(from_it.id)
      assert {:error, :not_found} = Firmwares.get_firmware_delta(to_it.id)

      for delta <- [from_it, to_it] do
        assert_enqueued(
          worker: DeleteFirmware,
          args: %{
            "local_path" => delta.upload_metadata[:local_path],
            "public_path" => delta.upload_metadata[:public_path]
          }
        )
      end
    end
  end

  describe "re-uploading a deleted firmware" do
    test "the same uuid can be uploaded again once the firmware is deleted", %{
      user: user,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      path = Fixtures.firmware_file_fixture(org_key, product, %{dir: tmp_dir})
      firmware = Fixtures.firmware_fixture_from_file(org, path)

      {:ok, _} = Firmwares.delete_firmware(firmware, user)

      # The uuid belongs to the build, so the same file carries it back in. Only
      # live firmware is covered by `firmwares_product_id_uuid_index`.
      reuploaded = Fixtures.firmware_fixture_from_file(org, path)

      assert reuploaded.uuid == firmware.uuid
      refute reuploaded.id == firmware.id

      # One uuid, two rows. Anything asking for history gets the live one...
      assert {:ok, resolved} =
               Firmwares.get_firmware_by_product_and_uuid(product, firmware.uuid, include_deleted: true)

      assert resolved.id == reuploaded.id

      # ...and the deleted row stays put, still holding device history.
      assert Repo.reload(firmware).deleted_at
    end

    test "a live firmware's uuid still cannot be uploaded twice", %{
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      path = Fixtures.firmware_file_fixture(org_key, product, %{dir: tmp_dir})
      _firmware = Fixtures.firmware_fixture_from_file(org, path)

      assert {:error, %Ecto.Changeset{errors: errors}} = Firmwares.create_firmware(org, path)
      assert {"has already been taken", _} = errors[:uuid]
    end

    test "the deleted row is the fallback when nothing live carries the uuid", %{
      user: user,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      path = Fixtures.firmware_file_fixture(org_key, product, %{dir: tmp_dir})
      firmware = Fixtures.firmware_fixture_from_file(org, path)

      {:ok, _} = Firmwares.delete_firmware(firmware, user)

      assert {:ok, resolved} =
               Firmwares.get_firmware_by_product_and_uuid(product, firmware.uuid, include_deleted: true)

      assert resolved.id == firmware.id
    end
  end

  describe "deletion_warnings/1" do
    test "reports the deltas built from this firmware without blocking", %{
      user: user,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "1.0.1"})

      _delta = Fixtures.firmware_delta_fixture(firmware, target)

      assert Firmwares.deletion_warnings(firmware) == [{:delta_source, 1}]
      assert Firmwares.deletable?(firmware)
      assert {:ok, _} = Firmwares.delete_firmware(firmware, user)
    end

    test "says nothing when no deltas are built from it", %{firmware: firmware} do
      assert Firmwares.deletion_warnings(firmware) == []
    end
  end

  test "deletes delta firmware and enqueues job", %{org_key: org_key, product: product, tmp_dir: tmp_dir} do
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    firmware2 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    delta = Fixtures.firmware_delta_fixture(firmware2, firmware)
    {:ok, _} = Firmwares.delete_firmware_delta(delta)

    assert {:error, :not_found} = Firmwares.get_firmware_delta(delta.id)

    assert_enqueued(
      worker: DeleteFirmware,
      args: %{
        "local_path" => delta.upload_metadata[:local_path],
        "public_path" => delta.upload_metadata[:public_path]
      }
    )
  end

  test "deleting a delta that was never built queues no file removal", %{
    org_key: org_key,
    product: product,
    tmp_dir: tmp_dir
  } do
    source = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "1.0.1"})

    {:ok, delta} = Firmwares.start_firmware_delta(source.id, target.id)
    {:ok, delta} = Firmwares.fail_firmware_delta(delta)

    assert {:ok, _} = Firmwares.delete_firmware_delta(delta)

    assert {:error, :not_found} = Firmwares.get_firmware_delta(delta.id)
    assert all_enqueued(worker: DeleteFirmware) == []
  end

  test "deleting firmware skips its deltas that were never built", %{
    user: user,
    org_key: org_key,
    product: product,
    tmp_dir: tmp_dir
  } do
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    other = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "1.0.1"})

    {:ok, _delta} = Firmwares.start_firmware_delta(firmware.id, other.id)

    assert {:ok, _} = Firmwares.delete_firmware(firmware, user)

    assert [%{args: %{"local_path" => local_path}}] = all_enqueued(worker: DeleteFirmware)
    assert local_path == firmware.upload_metadata[:local_path]
  end

  test "firmware stores size", %{
    org: org,
    org_key: org_key,
    product: product,
    tmp_dir: tmp_dir
  } do
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    assert File.exists?(firmware.upload_metadata[:local_path])

    expected_size =
      firmware.upload_metadata[:local_path]
      |> to_charlist()
      |> :filelib.file_size()

    {:ok, firmware} = Firmwares.get_firmware(org, firmware.id)

    assert firmware.size == expected_size
  end

  test "firmware stores its sha256 checksum, base16 encoded", %{
    org: org,
    org_key: org_key,
    product: product,
    tmp_dir: tmp_dir
  } do
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    assert File.exists?(firmware.upload_metadata[:local_path])

    expected_checksum = Firmwares.firmware_checksum(firmware.upload_metadata[:local_path])

    {:ok, firmware} = Firmwares.get_firmware(org, firmware.id)

    assert firmware.checksum == expected_checksum
  end

  test "firmware stores checksums of 1MB parts of its full file, base16 encoded", %{
    org: org,
    org_key: org_key,
    product: product,
    tmp_dir: tmp_dir
  } do
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    assert File.exists?(firmware.upload_metadata[:local_path])

    expected_checksums = Firmwares.partials_checksums(firmware.upload_metadata[:local_path])

    {:ok, firmware} = Firmwares.get_firmware(org, firmware.id)

    assert firmware.partials_checksums == expected_checksums
    assert length(firmware.partials_checksums) == 1
  end

  test "firmware stores checksums of 1MB parts of its full file, base16 encoded, using a larger file", %{
    org: org,
    org_key: org_key,
    product: product,
    tmp_dir: tmp_dir
  } do
    firmware =
      Fixtures.firmware_fixture(org_key, product, %{
        version: "1.0.0",
        resource_contents_path: "test/fixtures/fwup/dummy_4mb.txt",
        dir: tmp_dir
      })

    assert File.exists?(firmware.upload_metadata[:local_path])

    expected_checksums = Firmwares.partials_checksums(firmware.upload_metadata[:local_path])

    {:ok, firmware} = Firmwares.get_firmware(org, firmware.id)

    assert firmware.partials_checksums == expected_checksums
    assert length(firmware.partials_checksums) == 5
  end

  describe "get_firmwares_by_product/1" do
    test "returns firmwares", %{
      product: product,
      org_key: org_key,
      firmware: %{id: first2_same_ver, version: version},
      tmp_dir: tmp_dir
    } do
      product_id = product.id

      %{id: oldest_ver} = Fixtures.firmware_fixture(org_key, product, %{version: "0.1.0", dir: tmp_dir})

      %{id: middle2_same_ver, inserted_at: dt} =
        Fixtures.firmware_fixture(org_key, product, %{version: "0.5.1", dir: tmp_dir})

      # We need to force the inserted_at times here to be different to test
      # correct ordering with same version, different creation time
      %{id: middle1_same_ver} =
        Fixtures.firmware_fixture(org_key, product, %{version: "0.5.1", dir: tmp_dir})
        |> Firmware.update_changeset(%{})
        |> Ecto.Changeset.put_change(:inserted_at, NaiveDateTime.add(dt, 5))
        |> Repo.update!()

      %{id: first1_same_ver} =
        Fixtures.firmware_fixture(org_key, product, %{version: version, dir: tmp_dir})
        |> Firmware.update_changeset(%{})
        |> Ecto.Changeset.put_change(:inserted_at, NaiveDateTime.add(dt, 6))
        |> Repo.update!()

      firmwares = Firmwares.get_firmwares_by_product(product.id)

      assert [
               %{id: ^first1_same_ver, product_id: ^product_id},
               %{id: ^first2_same_ver, product_id: ^product_id},
               %{id: ^middle1_same_ver, product_id: ^product_id},
               %{id: ^middle2_same_ver, product_id: ^product_id},
               %{id: ^oldest_ver, product_id: ^product_id}
             ] = firmwares
    end
  end

  describe "SemVer version ordering" do
    setup %{user: user, org: org, org_key: org_key, tmp_dir: tmp_dir} do
      product =
        Fixtures.product_fixture(user, org, %{name: "semver-order-#{System.unique_integer([:positive])}"})

      insert = fn version ->
        Fixtures.firmware_fixture(org_key, product, %{version: version, dir: tmp_dir})
      end

      {:ok, %{product: product, insert: insert}}
    end

    test "get_firmwares_by_product/1 orders by precedence, not lexically", %{
      product: product,
      insert: insert
    } do
      # Lexical/naive ordering would put 1.9.0 above 1.10.0 and a release below
      # its pre-release; SemVer precedence must not.
      for v <- ["1.2.0", "1.9.0", "1.10.0", "1.10.0-rc1"], do: insert.(v)

      versions =
        product.id
        |> Firmwares.get_firmwares_by_product()
        |> Enum.map(& &1.version)

      assert versions == ["1.10.0", "1.10.0-rc1", "1.9.0", "1.2.0"]
    end

    test "get_firmwares_by_product_and_platform/2 orders by precedence", %{
      product: product,
      insert: insert
    } do
      platform = insert.("1.9.0").platform
      insert.("1.10.0")

      versions =
        product
        |> Firmwares.get_firmwares_by_product_and_platform(platform)
        |> Enum.map(& &1.version)

      assert versions == ["1.10.0", "1.9.0"]
    end
  end

  describe "get_firmware/2" do
    test "returns firmwares", %{org: %{id: t_id} = org, firmware: %{id: f_id} = firmware} do
      {:ok, gotten_firmware} = Firmwares.get_firmware(org, firmware.id)

      assert %{id: ^f_id, product: %{org_id: ^t_id}} = gotten_firmware
    end
  end

  describe "verify_signature/2" do
    test "returns {:error, :no_public_keys} when no public keys are passed" do
      assert Firmwares.verify_signature("/fake/path", []) == {:error, :no_public_keys}
    end

    test "returns {:ok, key} when signature passes", %{
      user: user,
      org: org,
      org_key: org_key,
      tmp_dir: tmp_dir
    } do
      {:ok, signed_path} = Fwup.create_signed_firmware(org_key.name, "unsigned", "signed", %{dir: tmp_dir})

      assert Firmwares.verify_signature(signed_path, [org_key]) == {:ok, org_key}
      other_org_key = Fixtures.org_key_fixture(org, user)

      assert Firmwares.verify_signature(signed_path, [
               org_key,
               other_org_key
             ]) == {:ok, org_key}

      assert Firmwares.verify_signature(signed_path, [
               other_org_key,
               org_key
             ]) == {:ok, org_key}
    end

    test "returns {:error, :invalid_signature} when signature fails", %{
      user: user,
      org: org,
      org_key: org_key,
      tmp_dir: tmp_dir
    } do
      {:ok, signed_path} = Fwup.create_signed_firmware(org_key.name, "unsigned", "signed", %{dir: tmp_dir})
      other_org_key = Fixtures.org_key_fixture(org, user, tmp_dir)

      assert Firmwares.verify_signature(signed_path, [other_org_key]) ==
               {:error, :invalid_signature}
    end

    test "returns {:error, :invalid_signature} on corrupt files", %{
      org_key: org_key,
      tmp_dir: tmp_dir
    } do
      {:ok, signed_path} = Fwup.create_signed_firmware(org_key.name, "unsigned", "signed", %{dir: tmp_dir})

      {:ok, corrupt_path} = Fwup.corrupt_firmware_file(signed_path, tmp_dir)

      assert Firmwares.verify_signature(corrupt_path, [
               org_key
             ]) == {:error, :invalid_signature}
    end

    test "says when the firmware needs a newer fwup, rather than that its signature is invalid", %{
      org_key: org_key,
      tmp_dir: tmp_dir
    } do
      {:ok, _} = Fwup.create_firmware(tmp_dir, "unsigned")
      {:ok, _} = Fwup.require_newer_fwup(tmp_dir, "unsigned", "newer")
      {:ok, signed_path} = Fwup.sign_firmware(tmp_dir, org_key.name, "newer", "signed")

      assert {:error, {:fwup_too_old, "99.0.0", installed}} = Firmwares.verify_signature(signed_path, [org_key])
      assert installed =~ ~r/^\d+\.\d+\.\d+$/
    end
  end

  describe "firmware transfers" do
    test "create", %{user: user} do
      org = Fixtures.org_fixture(user, %{name: "transfer-create"})
      assert {:ok, _transfer} = Fixtures.firmware_transfer_fixture(org.id, "12345")
    end

    test "cannot create records for orgs that do not exist" do
      assert {:error, _} = Fixtures.firmware_transfer_fixture(9_999_999_999, "12345")
    end
  end

  describe "get_firmware_delta/1" do
    test "a firmware delta is returned for the id", %{
      firmware: firmware,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      new_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      firmware_delta = Fixtures.firmware_delta_fixture(firmware, new_firmware)
      id = firmware_delta.id

      assert {:ok, %{id: ^id}} = Firmwares.get_firmware_delta(firmware_delta.id)
    end
  end

  describe "get_firmware_delta_by_source_and_target/2" do
    test "a firmware delta is returned matching source and target", %{
      firmware: firmware,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      new_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      firmware_delta = Fixtures.firmware_delta_fixture(firmware, new_firmware)
      id = firmware_delta.id

      assert {:ok, %{id: ^id}} =
               Firmwares.get_firmware_delta_by_source_and_target(firmware.id, new_firmware.id)
    end

    test ":not_found is returned when there is no match", %{
      firmware: firmware,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      new_firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      assert {:error, :not_found} =
               Firmwares.get_firmware_delta_by_source_and_target(firmware.id, new_firmware.id)
    end
  end

  describe "generate_firmware_delta/3 for a format that cannot be patched" do
    @tag :tmp_dir
    test "refuses, without downloading either image", %{
      firmware: source,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      # Every format shipped today can be patched, so the format that cannot is
      # a stub. It is still worth covering: a format arrives without an applier
      # and gains one later, and until it does, a deployment group with deltas
      # enabled must not have patches built for it. Downloading is what makes
      # that expensive — two full images fetched to produce a file nothing can
      # use.
      stub(UpdateToolDefault, :supports_deltas?, fn -> false end)

      reject(&UploadFile.download_file/1)
      reject(&UpdateToolDefault.create_firmware_delta_file/3)

      assert {:ok, firmware_delta} = Firmwares.start_firmware_delta(source.id, target.id)

      assert {:error, :no_delta_support_in_firmware} =
               Firmwares.generate_firmware_delta(firmware_delta, source, target)
    end
  end

  describe "create_firmware_delta/2" do
    @tag :tmp_dir
    test "creates a new firmware delta when one doesn't exist, and saves the checksum and partials checksums", %{
      firmware: source,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      source_url = "http://somefilestore.com/source.fw"
      target_url = "http://somefilestore.com/target.fw"
      firmware_delta_path = Path.join(tmp_dir, "firmware_delta.fw")
      File.cp!("test/fixtures/fwup/mixed.conf", firmware_delta_path)

      expect(UploadFile, :download_file, fn ^source -> {:ok, source_url} end)
      expect(UploadFile, :download_file, fn ^target -> {:ok, target_url} end)

      expect(UpdateToolDefault, :create_firmware_delta_file, fn {_, ^source_url}, {_, ^target_url}, _ ->
        {:ok,
         %{
           filepath: firmware_delta_path,
           size: 5,
           source_size: 10,
           target_size: 15,
           tool: "fwup",
           tool_metadata: %{}
         }}
      end)

      expect(UploadFile, :upload_file, fn ^firmware_delta_path, _ -> :ok end)

      expect(UpdateToolDefault, :cleanup_firmware_delta_files, fn ^firmware_delta_path ->
        :ok
      end)

      assert {:ok, firmware_delta} = Firmwares.start_firmware_delta(source.id, target.id)
      Firmwares.generate_firmware_delta(firmware_delta, source, target)

      assert {:ok, firmware_delta} =
               Firmwares.get_firmware_delta_by_source_and_target(source.id, target.id)

      assert firmware_delta.checksum == Firmwares.firmware_checksum(firmware_delta_path)
      assert firmware_delta.partials_checksums == [Firmwares.firmware_checksum(firmware_delta_path)]
    end

    test "creates a new firmware delta when one doesn't exist, and saves the checksum and partials checksums (multiple partials)",
         %{
           firmware: source,
           org_key: org_key,
           product: product,
           tmp_dir: tmp_dir
         } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      source_url = "http://somefilestore.com/source.fw"
      target_url = "http://somefilestore.com/target.fw"
      firmware_delta_path = Path.join(tmp_dir, "firmware_delta.fw")
      File.cp!("test/fixtures/fwup/dummy_4mb.txt", firmware_delta_path)

      expect(UploadFile, :download_file, fn ^source -> {:ok, source_url} end)
      expect(UploadFile, :download_file, fn ^target -> {:ok, target_url} end)

      expect(UpdateToolDefault, :create_firmware_delta_file, fn {_, ^source_url}, {_, ^target_url}, _ ->
        {:ok,
         %{
           filepath: firmware_delta_path,
           size: 5,
           source_size: 10,
           target_size: 15,
           tool: "fwup",
           tool_metadata: %{}
         }}
      end)

      expect(UploadFile, :upload_file, fn ^firmware_delta_path, _ -> :ok end)

      expect(UpdateToolDefault, :cleanup_firmware_delta_files, fn ^firmware_delta_path ->
        :ok
      end)

      assert {:ok, firmware_delta} = Firmwares.start_firmware_delta(source.id, target.id)
      Firmwares.generate_firmware_delta(firmware_delta, source, target)

      assert {:ok, firmware_delta} =
               Firmwares.get_firmware_delta_by_source_and_target(source.id, target.id)

      assert firmware_delta.checksum == Firmwares.firmware_checksum(firmware_delta_path)
      assert firmware_delta.partials_checksums == Firmwares.partials_checksums(firmware_delta_path)
    end

    test "new firmware delta is not created if there is an error", %{
      firmware: source,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      expect(UpdateToolDefault, :create_firmware_delta_file, fn _s, _t, _wd ->
        {:ok,
         %{
           filepath: "test/fixtures/fwup/dummy_100kb.txt",
           size: 5,
           source_size: 10,
           target_size: 15,
           tool: "fwup",
           tool_metadata: %{}
         }}
      end)

      expect(UploadFile, :upload_file, fn _p, _m -> {:error, :failed} end)

      expect(UpdateToolDefault, :cleanup_firmware_delta_files, fn _p -> :ok end)

      assert {:ok, firmware_delta} = Firmwares.start_firmware_delta(source.id, target.id)
      Firmwares.generate_firmware_delta(firmware_delta, source, target)

      assert {:ok, %FirmwareDelta{status: :failed}} =
               Firmwares.get_firmware_delta_by_source_and_target(source.id, target.id)
    end

    test "a delta is not complete until its file is uploaded", %{
      firmware: source,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      test_pid = self()

      expect(UpdateToolDefault, :create_firmware_delta_file, fn _s, _t, _wd ->
        {:ok,
         %{
           filepath: "test/fixtures/fwup/dummy_100kb.txt",
           size: 5,
           source_size: 10,
           target_size: 15,
           tool: "fwup",
           tool_metadata: %{}
         }}
      end)

      # An upload that crashes rather than returning an error, as a timed-out
      # chunk or a node shutting down does.
      expect(UploadFile, :upload_file, fn _p, _m ->
        {:ok, delta} = Firmwares.get_firmware_delta_by_source_and_target(source.id, target.id)
        send(test_pid, {:status_while_uploading, delta.status})
        raise "upload timed out"
      end)

      assert {:ok, firmware_delta} = Firmwares.start_firmware_delta(source.id, target.id)

      assert_raise RuntimeError, fn ->
        Firmwares.generate_firmware_delta(firmware_delta, source, target)
      end

      assert_received {:status_while_uploading, :processing}

      # Still processing, so the builder's retry builds it again.
      assert {:ok, %FirmwareDelta{status: :processing}} =
               Firmwares.get_firmware_delta_by_source_and_target(source.id, target.id)
    end

    test "update tool errors are handled", %{
      firmware: source,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      source_url = "http://somefilestore.com/source.fw"
      target_url = "http://somefilestore.com/target.fw"

      expect(UploadFile, :download_file, fn ^source -> {:ok, source_url} end)
      expect(UploadFile, :download_file, fn ^target -> {:ok, target_url} end)

      expect(UpdateToolDefault, :create_firmware_delta_file, fn {_, ^source_url}, {_, ^target_url}, _ ->
        {:error, :delta_not_created}
      end)

      assert {:ok, firmware_delta} = Firmwares.start_firmware_delta(source.id, target.id)
      Firmwares.generate_firmware_delta(firmware_delta, source, target)

      assert {:ok, _} =
               Firmwares.get_firmware_delta_by_source_and_target(source.id, target.id)
    end

    @tag :tmp_dir
    test "firmware deltas progress through status steps", %{
      firmware: %{id: source_id} = source,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      %{id: target_id} = target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      firmware_delta_path = Path.join(tmp_dir, "firmware_delta.fw")
      File.cp!("test/fixtures/fwup/mixed.conf", firmware_delta_path)

      Firmwares.attempt_firmware_delta(source.id, target.id)
      delta = Repo.get_by!(FirmwareDelta, source_id: source.id, target_id: target.id)
      assert delta.status == :processing
      assert delta.tool == "pending"

      assert_enqueued(
        args: %{source_id: source_id, target_id: target_id},
        worker: FirmwareDeltaBuilder,
        queue: :firmware
      )

      expect(UpdateToolDefault, :create_firmware_delta_file, fn _, _, _ ->
        {:ok,
         %{
           filepath: firmware_delta_path,
           size: 5,
           source_size: 10,
           target_size: 15,
           tool: "fwup",
           tool_metadata: %{}
         }}
      end)

      assert :ok =
               perform_job(FirmwareDeltaBuilder, %{source_id: source_id, target_id: target_id})

      assert {:ok, %FirmwareDelta{status: :completed, tool: "fwup"}} =
               Firmwares.get_firmware_delta_by_source_and_target(source.id, target.id)
    end
  end

  describe "time_out_firmware_delta_generations/1" do
    test "time out old delta generations but not new ones", %{
      firmware: source,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      t1 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      t2 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      t3 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      t4 = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      old_time = DateTime.utc_now() |> DateTime.add(-2, :second)

      {:ok, %{id: d1}} = Firmwares.start_firmware_delta(source.id, t1.id)
      {:ok, %{id: d2}} = Firmwares.start_firmware_delta(source.id, t2.id)

      Repo.update_all(
        from(fd in FirmwareDelta, where: fd.id in [^d1, ^d2]),
        set: [inserted_at: old_time]
      )

      {:ok, %{id: d3}} = Firmwares.start_firmware_delta(source.id, t3.id)
      {:ok, %{id: d4}} = Firmwares.start_firmware_delta(source.id, t4.id)
      Firmwares.time_out_firmware_delta_generations(1000, :millisecond)

      assert [
               %{id: ^d1, status: :timed_out},
               %{id: ^d2, status: :timed_out},
               %{id: ^d3, status: :processing},
               %{id: ^d4, status: :processing}
             ] =
               get_deltas_by_source_firmware(source)
               |> Enum.sort_by(& &1.id)
    end
  end

  describe "time_out_firmware_delta/1" do
    test "leaves a delta whose build finished after it was read", %{
      firmware: source,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      {:ok, read_by_the_sweep} = Firmwares.start_firmware_delta(source.id, target.id)

      {1, _} =
        FirmwareDelta
        |> where([fd], fd.id == ^read_by_the_sweep.id)
        |> Repo.update_all(set: [status: :completed])

      assert {:error, :not_processing} = Firmwares.time_out_firmware_delta(read_by_the_sweep)
      assert %FirmwareDelta{status: :completed} = Repo.reload!(read_by_the_sweep)
    end
  end

  describe "list_firmware/2" do
    test "counts the number of devices that have the firmware installed", %{
      org: org,
      firmware: firmware,
      product: product
    } do
      _device_2 = Fixtures.device_fixture(org, product, firmware)
      _device_3 = Fixtures.device_fixture(org, product, firmware)
      {[firmware], _} = Firmwares.list_firmware(product)
      assert firmware.install_count == 3
    end

    test "falls back to newest first for a sort it doesn't offer", %{firmware: firmware, product: product} do
      {[result], _} = Firmwares.list_firmware(product, %{sort: "uuid", sort_direction: "asc"})
      assert result.id == firmware.id
    end

    test "sorts by how many devices run each firmware", %{
      firmware: running,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      idle = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "2.0.0"})

      {entries, _} = Firmwares.list_firmware(product, %{sort: "install_count", sort_direction: "desc"})
      assert Enum.map(entries, & &1.id) == [running.id, idle.id]

      {entries, _} = Firmwares.list_firmware(product, %{sort: "install_count", sort_direction: "asc"})
      assert Enum.map(entries, & &1.id) == [idle.id, running.id]
    end

    test "splits firmware into in use, not in use and deleted", %{
      firmware: running,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir,
      user: user
    } do
      released = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "2.0.0"})
      idle = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "3.0.0"})
      removed = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "4.0.0"})

      # No device runs it yet, but a deployment group is about to send it.
      _group = Fixtures.deployment_group_fixture(released, %{user: user})
      {:ok, _} = Firmwares.delete_firmware(removed, user)

      ids = fn tab ->
        {entries, _} = Firmwares.list_firmware(product, %{tab: tab})
        entries |> Enum.map(& &1.id) |> Enum.sort()
      end

      assert ids.(:all) == Enum.sort([running.id, released.id, idle.id])
      assert ids.(:in_use) == Enum.sort([running.id, released.id])
      assert ids.(:not_in_use) == [idle.id]
      assert ids.(:deleted) == [removed.id]
    end

    test "searches from the start of a version, UUID or VCS identifier", %{
      firmware: firmware,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      other = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "2.5.0"})

      ids = fn search ->
        {entries, _} = Firmwares.list_firmware(product, %{search: search})
        Enum.map(entries, & &1.id)
      end

      assert ids.("2.5") == [other.id]
      assert ids.(String.slice(firmware.uuid, 0, 8)) == [firmware.id]
      assert ids.(String.upcase(String.slice(other.uuid, 0, 8))) == [other.id]
      # The middle of a version isn't a match.
      assert ids.(".5.0") == []
      # Nor is `%`, which would be a wildcard if it weren't escaped.
      assert ids.("%") == []
    end

    test "narrows by platform and tool", %{firmware: firmware, product: product} do
      ids = fn opts ->
        {entries, _} = Firmwares.list_firmware(product, opts)
        Enum.map(entries, & &1.id)
      end

      assert ids.(%{platform: firmware.platform}) == [firmware.id]
      assert ids.(%{platform: "not-a-platform"}) == []
      assert ids.(%{tool: firmware.tool}) == [firmware.id]
      assert ids.(%{tool: "not-a-tool"}) == []
    end

    test "pages through the list", %{org_key: org_key, product: product, tmp_dir: tmp_dir} do
      _second = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "2.0.0"})

      {[_], meta} = Firmwares.list_firmware(product, %{page: "2", page_size: "1"})
      assert meta.current_page == 2
      assert meta.total_count == 2

      # Nonsense paging falls back to the defaults rather than raising.
      {entries, meta} = Firmwares.list_firmware(product, %{page: "zero", page_size: "-4"})
      assert length(entries) == 2
      assert meta.page_size == 25

      # The pager offers no more than 100 a page, and an edited URL gets no more.
      {_entries, meta} = Firmwares.list_firmware(product, %{page_size: "10000000"})
      assert meta.page_size == 100
    end
  end

  describe "list_counts/1" do
    test "counts each tab, and the versions firmware that isn't deleted spans", %{
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir,
      user: user
    } do
      _idle = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "2.0.0"})
      _same_version = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "2.0.0"})
      removed = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "3.0.0"})
      {:ok, _} = Firmwares.delete_firmware(removed, user)

      assert Firmwares.list_counts(product) == %{
               all: 3,
               in_use: 1,
               not_in_use: 2,
               deleted: 1,
               versions: 2
             }
    end
  end

  describe "used_by/2" do
    test "names the groups releasing each firmware now, and the one before", %{
      firmware: first,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir,
      user: user
    } do
      second = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "2.0.0"})
      idle = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "3.0.0"})

      group = Fixtures.deployment_group_fixture(first, %{user: user})
      {:ok, _} = ManagedDeployments.create_deployment_release(group, second, nil, user, %{})

      used_by = Firmwares.used_by(product, [first.id, second.id, idle.id])

      assert [%{deployment_group: %{id: group_id}, release: :current}] = used_by[second.id]
      assert group_id == group.id
      assert [%{deployment_group: %{id: ^group_id}, release: :previous}] = used_by[first.id]
      refute Map.has_key?(used_by, idle.id)
    end
  end

  describe "usage/1" do
    test "counts the devices running, updating to and ever installing a firmware", %{
      firmware: firmware,
      matching_device: running,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      other = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "2.0.0"})
      moved_on = Fixtures.device_fixture(org, product, other)
      updating = Fixtures.device_fixture(org, product, other)

      {:ok, _} = Fixtures.inflight_update(updating, firmware)

      # Both installed it, and `moved_on` twice, before moving to another
      # firmware. Each device counts once.
      {:ok, metadata} = Firmwares.metadata_from_firmware(firmware)

      for device <- [running, moved_on, moved_on] do
        {:ok, _} = DeviceFirmwares.add_reported_firmware(device, metadata, :validated, false)
      end

      assert Firmwares.usage(firmware) == %{running: 1, product_devices: 3, updating: 1, installed: 2}
    end
  end

  describe "release_progress/2" do
    test "counts each group's devices, those running the firmware and those updating to it", %{
      firmware: firmware,
      matching_device: running,
      org: org,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir,
      user: user
    } do
      group = Fixtures.deployment_group_fixture(firmware, %{user: user})
      empty = Fixtures.deployment_group_fixture(firmware, %{user: user, name: "empty"})

      other = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "0.9.0"})
      behind = Fixtures.device_fixture(org, product, other)

      for device <- [running, behind] do
        device |> Ecto.Changeset.change(deployment_id: group.id) |> Repo.update!()
      end

      {:ok, _} = Fixtures.inflight_update(behind, group)

      assert Firmwares.release_progress(firmware, [group.id, empty.id]) == %{
               group.id => %{devices: 2, running: 1, updating: 1},
               empty.id => %{devices: 0, running: 0, updating: 0}
             }

      assert Firmwares.release_progress(firmware, []) == %{}
    end
  end

  describe "other_builds/1" do
    test "lists the product's other firmware of the same version, leaving out deleted firmware", %{
      firmware: firmware,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir,
      user: user
    } do
      sibling =
        Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: firmware.version, platform: "rpi3"})

      deleted =
        Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: firmware.version, platform: "bbb"})

      {:ok, _} = Firmwares.delete_firmware(deleted, user)
      _other_version = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir, version: "9.9.9"})

      assert [build] = Firmwares.other_builds(firmware)
      assert build.id == sibling.id
      assert build.install_count == 0
    end
  end

  describe "attempt_firmware_delta/2" do
    test "it doesn't start delta worker if delta exists", %{
      firmware: source,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      %FirmwareDelta{} = Fixtures.firmware_delta_fixture(source, target)

      {:ok, :delta_already_exists} = Firmwares.attempt_firmware_delta(source.id, target.id)
    end

    # What a device's assignment finds when another device, joining the same
    # deployment group at the same moment, started the delta between its look
    # and its insert.
    test "losing the race to start a delta leaves the caller's transaction intact", %{
      firmware: source,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      {:ok, %FirmwareDelta{id: started_id}} = Firmwares.start_firmware_delta(source.id, target.id)

      assert {:ok, :committed} =
               Repo.transact(fn ->
                 assert {:error, :already_exists} = Firmwares.start_firmware_delta(source.id, target.id)
                 {:ok, :committed}
               end)

      assert {:ok, %FirmwareDelta{id: ^started_id, status: :processing}} =
               Firmwares.get_firmware_delta_by_source_and_target(source.id, target.id)
    end

    test "it replaces a delta that failed", %{
      firmware: source,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      {:ok, failed} = Firmwares.start_firmware_delta(source.id, target.id)
      {:ok, _} = Firmwares.fail_firmware_delta(failed)

      assert {:ok, :started} = Firmwares.attempt_firmware_delta(source.id, target.id)

      assert {:ok, %FirmwareDelta{status: :processing} = started} =
               Firmwares.get_firmware_delta_by_source_and_target(source.id, target.id)

      refute started.id == failed.id
    end

    # Nothing to record when nothing was attempted. A started-then-failed delta
    # reads in the UI as "Deltas failed to generate", and -- worse -- leaves the
    # deployment group in `:deltas_failed`, where the orchestrator refuses to
    # send anything at all. A whole group would stop receiving updates because
    # of a patch that was never possible.
    test "it records nothing for a format that cannot be patched", %{
      firmware: source,
      org_key: org_key,
      product: product,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      stub(UpdateToolDefault, :supports_deltas?, fn -> false end)

      assert {:ok, :no_delta_support} = Firmwares.attempt_firmware_delta(source.id, target.id)

      assert {:error, :not_found} =
               Firmwares.get_firmware_delta_by_source_and_target(source.id, target.id)

      assert [] = all_enqueued(worker: FirmwareDeltaBuilder)
    end
  end

  describe "get_firmwares_by_product_and_platform/2" do
    test "returns firmwares matching product and platform", %{product: product, firmware: firmware} do
      result = Firmwares.get_firmwares_by_product_and_platform(product, firmware.platform)

      assert length(result) == 1
      assert hd(result).id == firmware.id
    end

    test "returns empty list for non-matching platform", %{product: product} do
      assert [] == Firmwares.get_firmwares_by_product_and_platform(product, "nonexistent")
    end

    test "does not return firmwares from other products", %{firmware: firmware, user: user, org: org} do
      other_product = Fixtures.product_fixture(user, org, %{name: "OtherProduct"})

      assert [] == Firmwares.get_firmwares_by_product_and_platform(other_product, firmware.platform)
    end
  end

  describe "get_delta_or_firmware/2" do
    test "returns completed delta when deployment_group and firmware are delta_updatable and delta exists", %{
      firmware: source,
      matching_device: device,
      org_key: org_key,
      product: product,
      user: user,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      Ecto.Changeset.change(target, delta_updatable: true) |> Repo.update!()

      deployment_group =
        Fixtures.deployment_group_fixture(target, %{user: user, delta_updatable: true})

      source_meta = %{
        uuid: source.uuid,
        architecture: source.architecture,
        platform: source.platform,
        product: product.name,
        version: source.version,
        fwup_version: "2.0.0"
      }

      {:ok, device} =
        NervesHub.Devices.update_firmware_metadata(device, source_meta, :unknown, false)

      firmware_delta = Fixtures.firmware_delta_fixture(source, target, %{status: :completed})

      {:ok, deployment_group} = NervesHub.ManagedDeployments.get_deployment_group(deployment_group)

      assert {:ok, result} = Firmwares.get_delta_or_firmware(device, deployment_group)
      assert result.id == firmware_delta.id
    end

    test "falls through to target firmware when delta status is not completed", %{
      firmware: source,
      matching_device: device,
      org_key: org_key,
      product: product,
      user: user,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})

      Ecto.Changeset.change(target, delta_updatable: true) |> Repo.update!()

      deployment_group =
        Fixtures.deployment_group_fixture(target, %{user: user, delta_updatable: true})

      source_meta = %{
        uuid: source.uuid,
        architecture: source.architecture,
        platform: source.platform,
        product: product.name,
        version: source.version
      }

      {:ok, device} =
        NervesHub.Devices.update_firmware_metadata(device, source_meta, :unknown, false)

      Fixtures.firmware_delta_fixture(source, target, %{status: :processing, tool: "pending"})

      {:ok, deployment_group} = NervesHub.ManagedDeployments.get_deployment_group(deployment_group)

      assert {:ok, result} = Firmwares.get_delta_or_firmware(device, deployment_group)
      assert result.id == target.id
    end

    test "returns target firmware when source UUID not in DB", %{
      matching_device: device,
      org_key: org_key,
      product: product,
      user: user,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      Ecto.Changeset.change(target, delta_updatable: true) |> Repo.update!()

      deployment_group =
        Fixtures.deployment_group_fixture(target, %{user: user, delta_updatable: true})

      device = Map.update!(device, :firmware_metadata, &%{&1 | uuid: Ecto.UUID.generate()})

      {:ok, deployment_group} = NervesHub.ManagedDeployments.get_deployment_group(deployment_group)

      assert {:ok, result} = Firmwares.get_delta_or_firmware(device, deployment_group)
      assert result.id == target.id
    end

    test "returns target firmware when deployment_group delta_updatable is false", %{
      matching_device: device,
      org_key: org_key,
      product: product,
      user: user,
      tmp_dir: tmp_dir
    } do
      target = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      Ecto.Changeset.change(target, delta_updatable: true) |> Repo.update!()

      deployment_group =
        Fixtures.deployment_group_fixture(target, %{user: user, delta_updatable: false})

      {:ok, deployment_group} = NervesHub.ManagedDeployments.get_deployment_group(deployment_group)

      assert {:ok, result} = Firmwares.get_delta_or_firmware(device, deployment_group)
      assert result.id == target.id
    end
  end

  describe "metadata_from_device/2" do
    test "returns {:ok, metadata} when all required fields are present", %{
      product: product
    } do
      params = %{
        "nerves_fw_uuid" => Ecto.UUID.generate(),
        "nerves_fw_architecture" => "arm64",
        "nerves_fw_platform" => "test_host",
        "nerves_fw_product" => product.name,
        "nerves_fw_version" => "1.0.0"
      }

      assert {:ok, meta} = Firmwares.metadata_from_device(params, product.id)
      assert meta.uuid == params["nerves_fw_uuid"]
      assert meta.architecture == "arm64"
    end

    test "returns {:ok, nil} when UUID is missing entirely", %{product: product} do
      params = %{
        "nerves_fw_architecture" => "arm64",
        "nerves_fw_platform" => "test_host",
        "nerves_fw_product" => product.name,
        "nerves_fw_version" => "1.0.0"
      }

      assert {:ok, nil} = Firmwares.metadata_from_device(params, product.id)
    end

    test "returns {:ok, nil} when UUID is present but not in DB", %{product: product} do
      params = %{
        "nerves_fw_uuid" => Ecto.UUID.generate(),
        "nerves_fw_architecture" => "arm64",
        "nerves_fw_platform" => "test_host",
        "nerves_fw_product" => product.name
      }

      assert {:ok, nil} = Firmwares.metadata_from_device(params, product.id)
    end

    test "looks up DB firmware when changeset invalid but UUID is known", %{
      firmware: firmware,
      product: product
    } do
      params = %{
        "nerves_fw_uuid" => firmware.uuid,
        "nerves_fw_architecture" => "arm64",
        "nerves_fw_platform" => "test_host",
        "nerves_fw_product" => product.name
      }

      assert {:ok, meta} = Firmwares.metadata_from_device(params, product.id)
      assert meta.uuid == firmware.uuid
    end
  end

  defp get_deltas_by_source_firmware(firmware) do
    FirmwareDelta
    |> where([fd], fd.source_id == ^firmware.id)
    |> Repo.all()
  end
end
