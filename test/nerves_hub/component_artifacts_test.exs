defmodule NervesHub.ComponentArtifactsTest do
  use NervesHub.DataCase, async: false

  alias NervesHub.ComponentArtifacts
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Components
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.Support.ComponentArtifactFiles, as: Files
  alias NervesHub.Workers.DeleteComponentArtifact

  @rp2350 %{namespace: "mcu", vendor: "raspberrypi", model: "rp2350"}
  @probe %{namespace: "zigbee", vendor: "1286", model: "SNZB-02D"}

  setup %{tmp_dir: tmp_dir} do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    device = Fixtures.device_fixture(org, product, firmware)

    sync(device, [
      %{
        "namespace" => "mcu",
        "vendor" => "raspberrypi",
        "model" => "rp2350",
        "serial" => "e661",
        "versions" => %{"firmware" => "1.4.2", "power_profile" => "3"}
      },
      %{
        "namespace" => "zigbee",
        "vendor" => "1286",
        "model" => "SNZB-02D",
        "serial" => "00:12",
        "versions" => %{"firmware" => "0x00001004"}
      }
    ])

    %{user: user, product: product, device: device}
  end

  @moduletag :tmp_dir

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

  defp inspect!(name, contents) do
    path = Files.write!(name, contents)
    {:ok, info} = ComponentArtifacts.inspect_file(path, name)
    {info, path}
  end

  describe "inspect_file/2" do
    test "reads a Zigbee OTA file's header, and suggests its file version for firmware" do
      {info, _path} = inspect!("SNZB-02D_v1006.ota", Files.zigbee_ota())

      assert info.format == :zigbee_ota
      assert info.suggested_key == "firmware"
      assert info.suggested_version == "0x00001006"
      assert info.details.manufacturer_code == "1286"
      assert info.sha256 =~ ~r/\A[0-9a-f]{64}\z/
    end

    test "reads a UF2 file, and takes the version from its name" do
      {info, _path} = inspect!("power-controller-1.5.1.uf2", Files.uf2())

      assert info.format == :uf2
      assert info.details.families == ["0xe48bff59"]
      assert info.suggested_version == "1.5.1"
      assert info.suggested_key == nil
    end

    test "stops a pre-release version at the file's extension" do
      {info, _path} = inspect!("fw-1.2.3-rc.1.uf2", Files.uf2())
      assert info.suggested_version == "1.2.3-rc.1"
    end

    test "keeps the file name the browser sent as a short base name, without control characters" do
      path = Files.write!("upload.bin", "keypad")

      {:ok, info} = ComponentArtifacts.inspect_file(path, "dir/key\0pad\n.bin")
      assert info.filename == "keypad.bin"

      {:ok, info} = ComponentArtifacts.inspect_file(path, String.duplicate("a", 300) <> ".bin")
      assert String.length(info.filename) == 255

      # Postgres counts characters by codepoint, so an `é` written as `e`
      # and a combining accent is two of them.
      {:ok, info} = ComponentArtifacts.inspect_file(path, String.duplicate("e\u0301", 200) <> ".bin")
      assert length(String.codepoints(info.filename)) == 255
    end

    test "looks for a version only in the name it keeps" do
      path = Files.write!("upload.bin", "keypad")

      # Every digit is somewhere the version pattern can start, and each
      # start runs to the end of the name, so matching the whole of it takes
      # time that grows with its square: 12 seconds for 40 KB.
      {:ok, info} = ComponentArtifacts.inspect_file(path, String.duplicate("1.", 200_000) <> "1!")
      assert String.length(info.suggested_version) == 255

      {:ok, info} = ComponentArtifacts.inspect_file(path, String.duplicate("a", 300) <> "-1.2.3.bin")
      assert info.suggested_version == nil
    end

    test "takes anything else as it is" do
      {info, _path} = inspect!("keypad_config.bin", "keypad")

      assert info.format == :binary
      assert info.details == %{}
      assert info.suggested_version == nil
    end

    test "refuses an empty file, and a malformed one" do
      path = Files.write!("empty.bin", "")
      assert ComponentArtifacts.inspect_file(path, "empty.bin") == {:error, :empty}

      path = Files.write!("short.ota", Files.zigbee_ota(total_size: 5))
      assert ComponentArtifacts.inspect_file(path, "short.ota") == {:error, :size_mismatch}
    end
  end

  describe "check_model/2" do
    test "keeps a Zigbee OTA file to Zigbee models from its manufacturer" do
      {info, _path} = inspect!("probe.ota", Files.zigbee_ota())

      assert ComponentArtifacts.check_model(info, @probe) == :ok
      assert ComponentArtifacts.check_model(info, %{@probe | vendor: "115f"}) == {:error, {:other_manufacturer, "1286"}}
      assert ComponentArtifacts.check_model(info, @rp2350) == {:error, :zigbee_ota_not_zigbee}
    end

    test "only takes Zigbee OTA files for a Zigbee model" do
      {info, _path} = inspect!("probe.bin", "firmware")
      assert ComponentArtifacts.check_model(info, @probe) == {:error, :zigbee_needs_ota}
    end

    test "refuses a UF2 file for another chip" do
      {info, _path} = inspect!("rp2040.uf2", Files.uf2(family: 0xE48BFF56))
      assert ComponentArtifacts.check_model(info, @rp2350) == {:error, {:other_family, ["0xe48bff56"]}}
    end

    test "narrows a product's models to those a file can be for" do
      {info, _path} = inspect!("probe.ota", Files.zigbee_ota())
      assert ComponentArtifacts.matching_models(info, [@rp2350, @probe]) == [@probe]
    end
  end

  describe "create/6" do
    test "stores the file and the version chosen", %{product: product, user: user} do
      {info, path} = inspect!("power-controller-1.5.1.uf2", Files.uf2())

      assert {:ok, artifact} =
               ComponentArtifacts.create(product, user, @rp2350, info, path, %{
                 "key" => "firmware",
                 "version" => " 1.5.1 ",
                 "label" => "",
                 "notes" => "Rides through a brown-out."
               })

      assert artifact.version == "1.5.1"
      assert artifact.label == nil
      assert artifact.format == :uf2
      assert artifact.storage_key == "/component_artifacts/#{product.org_id}/#{product.id}/#{artifact.uuid}"
      assert File.exists?(Path.join(System.tmp_dir(), artifact.storage_key))

      assert [%ComponentArtifact{id: id}] = ComponentArtifacts.list_for_model(product, @rp2350)
      assert id == artifact.id
    end

    test "always fills firmware from a Zigbee OTA file", %{product: product, user: user} do
      {info, path} = inspect!("probe.ota", Files.zigbee_ota())

      assert {:ok, artifact} =
               ComponentArtifacts.create(product, user, @probe, info, path, %{
                 "key" => "other",
                 "version" => "0x00001006"
               })

      assert artifact.key == "firmware"
      assert artifact.format == :zigbee_ota
    end

    test "refuses a version already uploaded for the key", %{product: product, user: user} do
      {info, path} = inspect!("power-1.5.1.uf2", Files.uf2())
      params = %{"key" => "firmware", "version" => "1.5.1"}

      assert {:ok, _artifact} = ComponentArtifacts.create(product, user, @rp2350, info, path, params)
      assert {:error, changeset} = ComponentArtifacts.create(product, user, @rp2350, info, path, params)
      assert "is already uploaded" in errors_on(changeset).version

      assert {:ok, _artifact} =
               ComponentArtifacts.create(product, user, @rp2350, info, path, %{params | "key" => "power_profile"})
    end

    test "leaves out a label of spaces, and refuses a NUL character", %{product: product, user: user} do
      {info, path} = inspect!("power.uf2", Files.uf2())

      assert {:ok, artifact} =
               ComponentArtifacts.create(product, user, @rp2350, info, path, %{
                 "key" => "firmware",
                 "version" => "1.0.0",
                 "label" => "   "
               })

      assert artifact.label == nil

      assert {:error, changeset} =
               ComponentArtifacts.create(product, user, @rp2350, info, path, %{
                 "key" => "firmware",
                 "version" => "1.0\0"
               })

      assert errors_on(changeset).version == ["can't contain a NUL character"]

      # Postgres limits the column by codepoint, not by what reads as one
      # character.
      assert {:error, changeset} =
               ComponentArtifacts.create(product, user, @rp2350, info, path, %{
                 "key" => "firmware",
                 "version" => String.duplicate("e\u0301", 200)
               })

      assert errors_on(changeset).version == ["should be at most 255 character(s)"]

      # Notes have no limit in the database, so 600 characters that each
      # carry an accent are 1,200 codepoints, past the 1,000 allowed.
      assert {:error, changeset} =
               ComponentArtifacts.create(product, user, @rp2350, info, path, %{
                 "key" => "firmware",
                 "version" => "1.0",
                 "notes" => String.duplicate("é", 600)
               })

      assert errors_on(changeset).notes == ["should be at most 1000 character(s)"]
    end

    test "removes the stored file when the insert raises", %{product: product, user: user} do
      {info, path} = inspect!("power.uf2", Files.uf2())
      dir = Path.join(System.tmp_dir(), "/component_artifacts/#{product.org_id}/#{product.id}")

      # A name longer than the column holds, which inspect_file/2 never gives.
      info = %{info | filename: String.duplicate("a", 300)}

      assert_raise Postgrex.Error, fn ->
        ComponentArtifacts.create(product, user, @rp2350, info, path, %{"key" => "firmware", "version" => "1.0.0"})
      end

      assert dir
             |> File.ls()
             |> then(fn
               {:ok, files} -> files
               {:error, _} -> []
             end) == []
    end

    test "refuses a key no component could report, and a blank version", %{product: product, user: user} do
      {info, path} = inspect!("power.uf2", Files.uf2())

      assert {:error, changeset} =
               ComponentArtifacts.create(product, user, @rp2350, info, path, %{"key" => "Firmware", "version" => ""})

      assert errors_on(changeset).key == ["isn't a key a component reports"]
      assert errors_on(changeset).version == ["can't be blank"]
    end

    test "refuses a model no device reports, and a file for another model", %{product: product, user: user} do
      {info, path} = inspect!("power.uf2", Files.uf2())
      params = %{"key" => "firmware", "version" => "1.0.0"}

      assert ComponentArtifacts.create(product, user, %{@rp2350 | model: "rp2350b"}, info, path, params) ==
               {:error, :unknown_model}

      assert ComponentArtifacts.create(product, user, @probe, info, path, params) == {:error, :zigbee_needs_ota}
    end
  end

  test "delete/1 removes the row, then the file", %{product: product, user: user} do
    {info, path} = inspect!("power.uf2", Files.uf2())

    {:ok, artifact} =
      ComponentArtifacts.create(product, user, @rp2350, info, path, %{"key" => "firmware", "version" => "1.0.0"})

    assert {:ok, _artifact} = ComponentArtifacts.delete(artifact)
    assert ComponentArtifacts.list_for_model(product, @rp2350) == []
    assert_enqueued(worker: DeleteComponentArtifact, args: %{storage_key: artifact.storage_key})

    assert :ok = perform_job(DeleteComponentArtifact, %{storage_key: artifact.storage_key})
    refute File.exists?(Path.join(System.tmp_dir(), artifact.storage_key))
  end

  test "delete/1 says when somebody else deleted it first", %{product: product, user: user} do
    {info, path} = inspect!("power.uf2", Files.uf2())

    {:ok, artifact} =
      ComponentArtifacts.create(product, user, @rp2350, info, path, %{"key" => "firmware", "version" => "1.0.0"})

    assert {:ok, _artifact} = ComponentArtifacts.delete(artifact)
    assert ComponentArtifacts.delete(artifact) == {:error, :already_deleted}
  end

  describe "sent_by/1" do
    setup %{tmp_dir: tmp_dir, user: user, product: product, device: device} do
      org = NervesHub.Repo.preload(product, :org).org
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{version: "2.4.1", dir: tmp_dir})
      field_trial = Fixtures.deployment_group_fixture(firmware, %{user: user, name: "Field Trial"})
      lab_bench = Fixtures.deployment_group_fixture(firmware, %{user: user, name: "Lab Bench"})
      _ = device

      %{firmware: firmware, field_trial: field_trial, lab_bench: lab_bench}
    end

    defp release!(deployment_group, firmware, user, artifacts) do
      {:ok, {release, _group}} =
        deployment_group
        |> ManagedDeployments.load_current_release()
        |> ManagedDeployments.create_deployment_release(firmware, nil, user, %{}, component_artifacts: artifacts)

      release
    end

    test "names the groups whose current release carries each artifact", context do
      %{user: user, product: product, firmware: firmware} = context
      {info, path} = inspect!("power-1.5.0.uf2", Files.uf2())

      {:ok, newer} =
        ComponentArtifacts.create(product, user, @rp2350, info, path, %{"key" => "firmware", "version" => "1.5.0"})

      {info, path} = inspect!("power-1.4.0.uf2", Files.uf2())

      {:ok, older} =
        ComponentArtifacts.create(product, user, @rp2350, info, path, %{"key" => "firmware", "version" => "1.4.0"})

      {info, path} = inspect!("power-1.4.3.uf2", Files.uf2())

      {:ok, unsent} =
        ComponentArtifacts.create(product, user, @rp2350, info, path, %{"key" => "firmware", "version" => "1.4.3"})

      _ = release!(context.lab_bench, firmware, user, [older])
      _ = release!(context.lab_bench, firmware, user, [newer])
      _ = release!(context.field_trial, firmware, user, [newer])

      sent_by = ComponentArtifacts.sent_by([newer, older, unsent])

      assert sent_by[newer.id] == %{
               groups: [%{name: "Field Trial", version: "2.4.1"}, %{name: "Lab Bench", version: "2.4.1"}],
               released?: true
             }

      assert sent_by[older.id] == %{groups: [], released?: true}
      assert sent_by[unsent.id] == %{groups: [], released?: false}
    end
  end
end
