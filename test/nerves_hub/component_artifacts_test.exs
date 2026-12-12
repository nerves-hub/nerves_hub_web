defmodule NervesHub.ComponentArtifactsTest do
  use NervesHub.DataCase, async: false

  alias NervesHub.Accounts.User
  alias NervesHub.AuditLogs
  alias NervesHub.ComponentArtifacts
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentArtifacts.ImageRegistry
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Components
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.Products.ApiKey
  alias NervesHub.Support.ComponentArtifactFiles, as: Files
  alias NervesHub.Workers.DeleteComponentArtifact

  @rp2350 %{namespace: "mcu", vendor: "raspberrypi", model: "rp2350"}
  @probe %{namespace: "zigbee", vendor: "1286", model: "SNZB-02D"}
  @web %{namespace: "container", vendor: "ghcr.io", model: "nerves-hub/nerves-hub"}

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

  defp sha256(data), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, data), case: :lower)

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

    test "records who uploaded it in the product's audit log", %{product: product, user: user} do
      {info, path} = inspect!("power-1.5.1.uf2", Files.uf2())
      params = %{"key" => "firmware", "version" => "1.5.1", "label" => "Brown-out fix"}

      assert {:ok, artifact} = ComponentArtifacts.create(product, user, @rp2350, info, path, params)
      assert artifact.uploaded_by_id == user.id

      assert [entry] = AuditLogs.logs_for(product)
      assert {entry.actor_type, entry.actor_id} == {User, user.id}

      assert entry.description ==
               "User #{user.name} uploaded raspberrypi rp2350 firmware 1.5.1 (#{artifact.uuid}) to product #{product.name}"

      # A version refused writes nothing.
      assert {:error, %Ecto.Changeset{}} = ComponentArtifacts.create(product, user, @rp2350, info, path, params)
      assert [^entry] = AuditLogs.logs_for(product)
    end

    test "names a product API key that uploads it, and leaves the uploader empty", %{product: product, user: user} do
      api_key = Fixtures.api_key_fixture(product, user)
      {info, path} = inspect!("probe.ota", Files.zigbee_ota())

      assert {:ok, artifact} =
               ComponentArtifacts.create(product, api_key, @probe, info, path, %{"version" => "0x00001006"})

      assert artifact.uploaded_by_id == nil

      assert [entry] = uploads(product)
      assert {entry.actor_type, entry.actor_id} == {ApiKey, api_key.id}

      assert entry.description ==
               "API key #{api_key.name} uploaded 1286 SNZB-02D firmware 0x00001006 (#{artifact.uuid}) to product #{product.name}"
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

  test "delete/3 removes the row, then the file", %{product: product, user: user} do
    {info, path} = inspect!("power.uf2", Files.uf2())

    {:ok, artifact} =
      ComponentArtifacts.create(product, user, @rp2350, info, path, %{"key" => "firmware", "version" => "1.0.0"})

    assert {:ok, _artifact} = ComponentArtifacts.delete(product, user, artifact)
    assert ComponentArtifacts.list_for_model(product, @rp2350) == []
    assert_enqueued(worker: DeleteComponentArtifact, args: %{storage_key: artifact.storage_key})

    assert :ok = perform_job(DeleteComponentArtifact, %{storage_key: artifact.storage_key})
    refute File.exists?(Path.join(System.tmp_dir(), artifact.storage_key))
  end

  test "delete/3 records who deleted it in the product's audit log", %{product: product, user: user} do
    {info, path} = inspect!("power.uf2", Files.uf2())

    {:ok, artifact} =
      ComponentArtifacts.create(product, user, @rp2350, info, path, %{
        "key" => "firmware",
        "version" => "1.0.0",
        "label" => "First build"
      })

    assert {:ok, _artifact} = ComponentArtifacts.delete(product, user, artifact)

    assert [entry] = deletes(product)
    assert {entry.actor_type, entry.actor_id} == {User, user.id}

    assert entry.description ==
             "User #{user.name} deleted raspberrypi rp2350 firmware 1.0.0 (#{artifact.uuid}) from product #{product.name}"
  end

  test "delete/3 says when somebody else deleted it first", %{product: product, user: user} do
    {info, path} = inspect!("power.uf2", Files.uf2())

    {:ok, artifact} =
      ComponentArtifacts.create(product, user, @rp2350, info, path, %{"key" => "firmware", "version" => "1.0.0"})

    assert {:ok, _artifact} = ComponentArtifacts.delete(product, user, artifact)
    assert ComponentArtifacts.delete(product, user, artifact) == {:error, :already_deleted}
    assert [_entry] = deletes(product)
  end

  test "delete/3 only deletes an artifact from its own product", %{product: product, user: user} do
    {info, path} = inspect!("power.uf2", Files.uf2())

    {:ok, artifact} =
      ComponentArtifacts.create(product, user, @rp2350, info, path, %{"key" => "firmware", "version" => "1.0.0"})

    other = Fixtures.product_fixture(user, NervesHub.Repo.preload(product, :org).org, %{name: "other"})

    assert_raise FunctionClauseError, fn -> ComponentArtifacts.delete(other, user, artifact) end
    assert ComponentArtifacts.get(product, artifact.uuid)
  end

  defp uploads(product), do: Enum.filter(AuditLogs.logs_for(product), &(&1.description =~ " uploaded "))
  defp deletes(product), do: Enum.filter(AuditLogs.logs_for(product), &(&1.description =~ " deleted "))

  describe "container images" do
    setup %{tmp_dir: tmp_dir, user: user, product: product, device: device} do
      org = NervesHub.Repo.preload(product, :org).org
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      arm64 = Fixtures.device_fixture(org, product, firmware)

      # The fixture's firmware is built for x86_64; this one is a 64-bit Arm device.
      NervesHub.Repo.query!(
        "UPDATE devices SET firmware_metadata = jsonb_set(firmware_metadata, '{architecture}', to_jsonb($1::text)) WHERE id = $2",
        ["aarch64", arm64.id]
      )

      for device <- [device, arm64] do
        sync(device, [
          %{
            "namespace" => "container",
            "vendor" => "ghcr.io",
            "model" => "nerves-hub/nerves-hub",
            "serial" => "web",
            "versions" => %{"image_id" => "sha256:" <> String.duplicate("0", 64)}
          }
        ])
      end

      :ok
    end

    test "inspect_file/2 reads an image archive, and suggests its config digest for image_id" do
      {archive, digests} = Files.image_archive(store: :containerd)
      {info, _path} = inspect!("web.tar.gz", archive)

      assert info.format == :docker_archive
      assert info.suggested_key == "image_id"
      assert info.suggested_version == digests.config_digest
      assert info.suggested_label == "2.6.1"
      assert info.details.index_digest == digests.index_digest
    end

    test "inspect_file/2 suggests an archive's tag as its label only when it fits one" do
      for {tag, label} <- [{String.duplicate("a", 64), String.duplicate("a", 64)}, {String.duplicate("a", 65), nil}] do
        {archive, _digests} = Files.image_archive(annotations: %{"org.opencontainers.image.ref.name" => tag})
        {info, _path} = inspect!("web.tar.gz", archive)

        assert {info.details.tag, info.suggested_label} == {tag, label}
      end
    end

    test "inspect_file/2 refuses an image archive a device couldn't load" do
      {archive, _digests} = Files.image_archive(layout: :legacy)
      path = Files.write!("web.tar.gz", archive)
      assert ComponentArtifacts.inspect_file(path, "web.tar.gz") == {:error, :not_oci_layout}
    end

    test "check_model/2 keeps image archives and container models to each other" do
      {archive, _digests} = Files.image_archive()
      {image, _path} = inspect!("web.tar.gz", archive)
      {uf2, _path} = inspect!("power.uf2", Files.uf2())

      assert ComponentArtifacts.check_model(image, @web) == :ok
      assert ComponentArtifacts.check_model(image, @rp2350) == {:error, :image_not_container}
      assert ComponentArtifacts.check_model(uf2, @web) == {:error, :container_needs_image}
    end

    test "create/6 fills image_id with the config digest, and counts the index digest too", context do
      %{product: product, user: user} = context
      {archive, digests} = Files.image_archive(store: :containerd)
      {info, path} = inspect!("web.tar.gz", archive)

      assert {:ok, artifact} =
               ComponentArtifacts.create(product, user, @web, info, path, %{
                 "key" => "firmware",
                 "version" => "2.6.1",
                 "label" => "2.6.1"
               })

      assert artifact.key == "image_id"
      assert artifact.version == digests.config_digest
      assert artifact.alternate_versions == [digests.index_digest]
      assert ComponentArtifact.versions(artifact) == [digests.config_digest, digests.index_digest]
      assert artifact.format == :docker_archive
      assert artifact.label == "2.6.1"

      assert artifact.details == %{
               "platform" => "linux/arm64",
               "index_digest" => digests.index_digest,
               "tag" => "2.6.1",
               "name" => "ghcr.io/nerves-hub/nerves-hub"
             }

      assert {:error, changeset} = ComponentArtifacts.create(product, user, @web, info, path, %{})
      assert "is already added" in errors_on(changeset).version
    end

    test "device_architectures/2 names them as container platforms do", %{product: product} do
      assert ComponentArtifacts.device_architectures(product, @web) == [
               %{architecture: "amd64", devices: 1},
               %{architecture: "arm64", devices: 1}
             ]

      assert ComponentArtifacts.device_architectures(product, %{@rp2350 | model: "rp2040"}) == []
    end

    test "parse_image_reference/2 reads only the model's image" do
      assert ComponentArtifacts.parse_image_reference(@web, "2.6.1") ==
               {:ok, %{host: "ghcr.io", repository: "nerves-hub/nerves-hub", tag: "2.6.1", digest: nil}}

      assert ComponentArtifacts.parse_image_reference(@web, "ghcr.io/nerves-hub/other:1") ==
               {:error, {:other_image, "ghcr.io/nerves-hub/other"}}
    end

    test "look_up_image/4 finds an image, and the devices it can't run on", %{product: product} do
      config = Jason.encode!(%{"os" => "linux", "architecture" => "arm64"})

      manifest =
        Jason.encode!(%{
          "mediaType" => "application/vnd.oci.image.manifest.v1+json",
          "config" => %{"digest" => sha256(config), "size" => byte_size(config)},
          "layers" => [%{"digest" => sha256("layer"), "size" => 1000}]
        })

      Req.Test.stub(ImageRegistry, fn conn ->
        if String.contains?(conn.request_path, "/manifests/") do
          conn
          |> Plug.Conn.put_resp_content_type("application/vnd.oci.image.manifest.v1+json", nil)
          |> Plug.Conn.send_resp(200, manifest)
        else
          Plug.Conn.send_resp(conn, 200, config)
        end
      end)

      {:ok, reference} = ComponentArtifacts.parse_image_reference(@web, "2.6.1")

      assert {:ok, image} = ComponentArtifacts.look_up_image(product, @web, reference)
      assert image.digest == sha256(manifest)
      assert image.platforms == ["linux/arm64"]
      assert image.size == byte_size(config) + 1000
      assert image.unsupported == [%{architecture: "amd64", devices: 1}]
    end

    test "add_image/5 adds what a lookup found as a version of image_digest", context do
      %{product: product, user: user} = context
      index = "sha256:" <> String.duplicate("1", 64)
      arm64 = "sha256:" <> String.duplicate("2", 64)

      image = %{
        digest: index,
        reference: "ghcr.io/nerves-hub/nerves-hub@" <> index,
        tag: "2.6.1",
        manifest_digests: [arm64],
        platforms: ["linux/arm64"],
        size: 1234,
        architectures: [],
        unsupported: []
      }

      assert {:ok, artifact} = ComponentArtifacts.add_image(product, user, @web, image, %{"label" => "2.6.1"})

      assert artifact.format == :image_reference
      assert {artifact.key, artifact.version, artifact.alternate_versions} == {"image_digest", index, [arm64]}
      assert {artifact.filename, artifact.sha256, artifact.storage_key, artifact.size} == {nil, nil, nil, 1234}
      assert artifact.details["reference"] == image.reference

      assert {:error, changeset} = ComponentArtifacts.add_image(product, user, @web, image, %{})
      assert "is already added" in errors_on(changeset).version

      assert ComponentArtifacts.add_image(product, user, @web, %{image | reference: "ghcr.io/other@" <> index}, %{}) ==
               {:error, :other_image}

      assert ComponentArtifacts.add_image(product, user, %{@web | model: "nerves-hub/other"}, image, %{}) ==
               {:error, :other_image}

      assert {:ok, _artifact} = ComponentArtifacts.delete(product, user, artifact)
      refute_enqueued(worker: DeleteComponentArtifact)

      assert [entry] = deletes(product)
      assert entry.actor_id == user.id

      assert entry.description ==
               "User #{user.name} deleted image #{image.reference} (#{artifact.uuid}) from product #{product.name}"
    end
  end

  describe "image_from_index/4" do
    setup %{device: device} do
      sync(device, [
        %{"namespace" => "container", "vendor" => "ghcr.io", "model" => "nerves-hub/nerves-hub", "serial" => "web"}
      ])

      arm64 = sha256("arm64")
      amd64 = sha256("amd64")

      # Pretty-printed with a trailing newline, as a file can be: the digest is
      # of these bytes, whatever they are.
      index =
        Jason.encode!(
          %{
            "schemaVersion" => 2,
            "mediaType" => "application/vnd.oci.image.index.v1+json",
            "manifests" => [
              manifest_entry(arm64, %{"architecture" => "arm64", "os" => "linux"}),
              manifest_entry(amd64, %{"architecture" => "amd64", "os" => "linux"}),
              # An attestation, which buildx adds and no device runs.
              manifest_entry(sha256("attestation"), %{"architecture" => "unknown", "os" => "unknown"})
              |> Map.put("annotations", %{"vnd.docker.reference.type" => "attestation-manifest"})
            ]
          },
          pretty: true
        ) <> "\n"

      %{index: index, arm64: arm64, amd64: amd64}
    end

    test "reads an index as the model's image, and adds it", context do
      %{product: product, user: user, index: index, arm64: arm64, amd64: amd64} = context
      digest = sha256(index)

      assert {:ok, image} = ComponentArtifacts.image_from_index(product, @web, "2.6.1", index)
      assert image.digest == digest
      assert image.reference == "ghcr.io/nerves-hub/nerves-hub@" <> digest
      assert image.tag == "2.6.1"
      assert image.platforms == ["linux/arm64", "linux/amd64"]
      assert image.manifest_digests == [arm64, amd64]
      assert image.size == nil

      assert {:ok, artifact} = ComponentArtifacts.add_image(product, user, @web, image, %{"label" => "2.6.1"})
      assert {artifact.version, artifact.alternate_versions} == {digest, [arm64, amd64]}
      assert artifact.uploaded_by_id == user.id

      assert [%{actor_id: actor_id, description: description}] = AuditLogs.logs_for(product)
      assert actor_id == user.id
      assert description =~ "added image ghcr.io/nerves-hub/nerves-hub@#{digest} (#{artifact.uuid})"
    end

    test "takes no reference, or the index's own digest, but not another", %{product: product, index: index} do
      digest = sha256(index)

      assert {:ok, %{digest: ^digest, tag: nil}} = ComponentArtifacts.image_from_index(product, @web, "", index)
      assert {:ok, %{digest: ^digest}} = ComponentArtifacts.image_from_index(product, @web, "@" <> digest, index)

      assert ComponentArtifacts.image_from_index(product, @web, "@" <> sha256("other"), index) ==
               {:error, :digest_mismatch}

      # The same index with its trailing newline dropped is another digest.
      assert ComponentArtifacts.image_from_index(product, @web, "@" <> digest, String.trim_trailing(index)) ==
               {:error, :digest_mismatch}
    end

    test "reads only the model's image", %{product: product, index: index} do
      assert ComponentArtifacts.image_from_index(product, @web, "ghcr.io/nerves-hub/other:1", index) ==
               {:error, {:other_image, "ghcr.io/nerves-hub/other"}}

      assert ComponentArtifacts.image_from_index(product, %{@web | vendor: "local"}, "", index) ==
               {:error, :local_image}
    end

    test "refuses one platform's manifest, and anything that isn't an index", %{product: product} do
      manifest =
        Jason.encode!(%{
          "schemaVersion" => 2,
          "mediaType" => "application/vnd.oci.image.manifest.v1+json",
          "config" => %{"digest" => sha256("config"), "size" => 10},
          "layers" => []
        })

      assert ComponentArtifacts.image_from_index(product, @web, "", manifest) == {:error, :not_an_index}

      for body <- ["", "not json", "[]", Jason.encode!(%{"manifests" => []})] do
        assert ComponentArtifacts.image_from_index(product, @web, "", body) == {:error, :not_an_image}
      end

      # An index read but for its size, so only the limit can refuse it.
      too_large =
        Jason.encode!(%{
          "manifests" => [manifest_entry(sha256("arm64"), %{"architecture" => "arm64", "os" => "linux"})],
          "pad" => String.duplicate("a", ImageRegistry.max_manifest_size())
        })

      assert ComponentArtifacts.image_from_index(product, @web, "", too_large) == {:error, :not_an_image}
    end

    test "takes an index with no mediaType, as Docker can write it", %{product: product, arm64: arm64} do
      index =
        Jason.encode!(%{
          "schemaVersion" => 2,
          "manifests" => [manifest_entry(arm64, %{"architecture" => "arm64", "os" => "linux"})]
        })

      assert {:ok, %{platforms: ["linux/arm64"]}} = ComponentArtifacts.image_from_index(product, @web, "", index)
    end

    test "drops a platform PostgreSQL can't store", %{product: product, arm64: arm64, amd64: amd64} do
      index =
        Jason.encode!(%{
          "manifests" => [
            manifest_entry(arm64, %{"architecture" => "arm64", "os" => "linux"}),
            manifest_entry(amd64, %{"architecture" => "amd64", "os" => "lin\u0000ux"})
          ]
        })

      assert {:ok, %{platforms: ["linux/arm64"], manifest_digests: [^arm64]}} =
               ComponentArtifacts.image_from_index(product, @web, "", index)
    end
  end

  defp manifest_entry(digest, platform) do
    %{
      "mediaType" => "application/vnd.oci.image.manifest.v1+json",
      "digest" => digest,
      "size" => 1000,
      "platform" => platform
    }
  end

  describe "sent_by/1" do
    setup %{tmp_dir: tmp_dir, user: user, product: product} do
      org = NervesHub.Repo.preload(product, :org).org
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{version: "2.4.1", dir: tmp_dir})
      field_trial = Fixtures.deployment_group_fixture(firmware, %{user: user, name: "Field Trial"})
      lab_bench = Fixtures.deployment_group_fixture(firmware, %{user: user, name: "Lab Bench"})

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
