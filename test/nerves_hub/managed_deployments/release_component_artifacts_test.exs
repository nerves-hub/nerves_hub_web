defmodule NervesHub.ManagedDeployments.ReleaseComponentArtifactsTest do
  use NervesHub.DataCase, async: false

  alias NervesHub.AnalyticsRepo
  alias NervesHub.ComponentArtifacts
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.ManagedDeployments.Workflows
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.Support.ComponentArtifactFiles, as: Files
  alias Phoenix.Socket.Broadcast

  @lock %{namespace: "zwave", vendor: "0129", model: "lock"}
  @probe %{namespace: "zwave", vendor: "0129", model: "probe"}
  @web %{namespace: "container", vendor: "ghcr.io", model: "nerves-hub/nerves-hub"}

  setup %{tmp_dir: tmp_dir} do
    AnalyticsRepo.query!("TRUNCATE TABLE device_component_history")
    on_exit(fn -> AnalyticsRepo.query!("TRUNCATE TABLE device_component_history") end)

    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    {:ok, product} = product |> Product.changeset(%{"extensions" => %{"components" => true}}) |> Repo.update()
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{version: "1.0.0", dir: tmp_dir})
    deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user})

    device = Fixtures.device_fixture(org, product, firmware, %{deployment_id: deployment_group.id})
    other = Fixtures.device_fixture(org, product, firmware, %{deployment_id: deployment_group.id})
    elsewhere = Fixtures.device_fixture(org, product, firmware)

    Fixtures.device_components_fixture(device, [
      component(@lock, "a", %{"firmware" => "2.2.1", "keypad_config" => "7"}),
      component(@lock, "b", %{"firmware" => "2.2.1"}),
      component(@probe, "c", %{"firmware" => "0x00001004"})
    ])

    Fixtures.device_components_fixture(other, [component(@lock, "d", %{"firmware" => "2.2.0", "keypad_config" => "7"})])
    Fixtures.device_components_fixture(elsewhere, [component(@lock, "e", %{"firmware" => "1.0.0"})])

    %{
      user: user,
      org: org,
      product: product,
      org_key: org_key,
      firmware: firmware,
      deployment_group: ManagedDeployments.load_current_release(deployment_group)
    }
  end

  defp component(model, serial, versions) do
    %{
      "namespace" => model.namespace,
      "vendor" => model.vendor,
      "model" => model.model,
      "serial" => serial,
      "versions" => versions
    }
  end

  defp release(context, artifacts, firmware \\ nil) do
    ManagedDeployments.create_deployment_release(
      context.deployment_group,
      firmware || context.firmware,
      nil,
      context.user,
      %{},
      component_artifacts: artifacts
    )
  end

  describe "a release carrying component artifacts" do
    test "keeps them, with the model and key each fills", context do
      firmware = Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{"version" => "2.2.2"})

      keypad =
        Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{
          "key" => "keypad_config",
          "version" => "8"
        })

      assert {:ok, {release, _group}} = release(context, [firmware, keypad])

      carried = release |> Repo.preload(:release_component_artifacts) |> Map.fetch!(:release_component_artifacts)

      assert carried |> Enum.map(&{&1.model, &1.key, &1.component_artifact_id}) |> Enum.sort() == [
               {"lock", "firmware", firmware.id},
               {"lock", "keypad_config", keypad.id}
             ]

      assert Enum.sort(DeploymentRelease.component_artifact_ids(release)) == Enum.sort([firmware.id, keypad.id])
    end

    test "can only carry one version of a model's key", context do
      older = Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{"version" => "2.2.1"})
      newer = Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{"version" => "2.2.2"})

      assert {:error, changeset} = release(context, [older, newer])
      assert {"can only carry one version of each key of a model", _} = changeset.errors[:component_artifacts]
    end

    test "can only carry one image of each container, whichever key it fills", context do
      device = Fixtures.device_fixture(context.org, context.product, context.firmware)

      Fixtures.device_components_fixture(device, [
        component(@web, "web", %{"image_id" => "sha256:" <> String.duplicate("0", 64)})
      ])

      {archive, _digests} = Files.image_archive(store: :containerd)
      path = Files.write!("web.tar.gz", archive)
      {:ok, info} = ComponentArtifacts.inspect_file(path, "web.tar.gz")
      {:ok, archive} = ComponentArtifacts.create(context.product, context.user, @web, info, path, %{})

      digest = "sha256:" <> String.duplicate("1", 64)

      {:ok, reference} =
        ComponentArtifacts.add_image(
          context.product,
          context.user,
          @web,
          %{
            digest: digest,
            reference: "ghcr.io/nerves-hub/nerves-hub@" <> digest,
            tag: nil,
            manifest_digests: [digest],
            platforms: ["linux/arm64"],
            size: 1234
          },
          %{}
        )

      assert {:error, changeset} = release(context, [archive, reference])
      assert {"can only carry one image of each container", _} = changeset.errors[:component_artifacts]

      assert {:ok, _} = release(context, [reference])
    end

    test "gets the group's workflow steps only when it changes the firmware", %{tmp_dir: tmp_dir} = context do
      definition = %{"version" => 1, "steps" => [%{"name" => "Sign-off", "type" => "approval_required"}]}

      {:ok, group} =
        ManagedDeployments.update_deployment_group(
          context.deployment_group,
          %{workflow_definition: definition},
          context.user
        )

      context = %{context | deployment_group: ManagedDeployments.load_current_release(group)}
      new_firmware = Fixtures.firmware_fixture(context.org_key, context.product, %{version: "1.0.1", dir: tmp_dir})
      artifact = Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{"version" => "2.2.2"})

      assert {:ok, {with_firmware, group}} = release(context, [], new_firmware)
      assert [%{name: "Sign-off"}, %{type: :catch_all}] = Workflows.release_steps(with_firmware.id)

      context = %{context | deployment_group: group}
      assert {:ok, {components_only, _group}} = release(context, [artifact], new_firmware)
      assert Workflows.release_steps(components_only.id) == []
    end

    test "can't carry an artifact deleted since it was picked", context do
      artifact = Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{"version" => "2.2.2"})
      {:ok, _} = ComponentArtifacts.delete(context.product, context.user, artifact)

      assert {:error, changeset} = release(context, [artifact])
      assert {"includes a version that was deleted", _} = changeset.errors[:component_artifacts]
    end

    test "can't carry another product's artifact", context do
      artifact = Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{"version" => "2.2.2"})

      assert {:error, changeset} = release(context, [%{artifact | product_id: artifact.product_id + 1}])
      assert {"must be uploaded to this product", _} = changeset.errors[:component_artifacts]
    end

    test "can keep the firmware when its components change, but not when nothing does", context do
      artifact = Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{"version" => "2.2.2"})

      assert {:ok, {_release, group}} = release(context, [artifact])

      assert {:error, changeset} = release(%{context | deployment_group: group}, [artifact])

      assert {"The current release already has this firmware, archive and components", _} =
               changeset.errors[:firmware]

      assert {:ok, _} = release(%{context | deployment_group: group}, [])
    end
  end

  describe "deleting an artifact" do
    test "is refused while a release carries it", context do
      artifact = Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{"version" => "2.2.2"})
      {:ok, _} = release(context, [artifact])

      assert {:error, :in_release} = ComponentArtifacts.delete(context.product, context.user, artifact)
      assert ComponentArtifacts.get(context.product, artifact.uuid)
    end
  end

  describe "release_choices/2" do
    test "sums up each model on the group's devices and what can be sent to it", context do
      older = Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{"version" => "2.2.1"})
      newer = Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{"version" => "2.2.2"})

      keypad =
        Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{
          "key" => "keypad_config",
          "version" => "8"
        })

      assert [lock, probe] = ComponentArtifacts.release_choices(context.product, context.deployment_group)

      # The lock on the device outside the group isn't counted.
      assert %{model: "lock", count: 3, devices: 2} = lock

      assert [firmware_key, keypad_key] = lock.keys
      assert %{key: "firmware", reporting: 3, version: "2.2.1"} = firmware_key
      assert Enum.map(firmware_key.artifacts, & &1.id) == [newer.id, older.id]
      assert %{key: "keypad_config", reporting: 2, version: "7"} = keypad_key
      assert Enum.map(keypad_key.artifacts, & &1.id) == [keypad.id]

      assert %{model: "probe", count: 1, devices: 1, keys: []} = probe
    end
  end

  describe "telling the group's devices" do
    setup %{deployment_group: deployment_group} do
      :ok = Phoenix.PubSub.subscribe(NervesHub.PubSub, "deployment:#{deployment_group.id}")
    end

    test "a release that keeps the firmware sends its components now", context do
      artifact = Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{"version" => "2.2.2"})

      assert {:ok, _} = release(context, [artifact])

      assert_receive %Broadcast{event: "components/updated"}
    end

    test "a release with new firmware waits for devices to run it", context do
      artifact = Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{"version" => "2.2.2"})

      new_firmware =
        Fixtures.firmware_fixture(context.org_key, context.product, %{version: "1.0.1", dir: context.tmp_dir})

      assert {:ok, _} = release(context, [artifact], new_firmware)

      assert_receive %Broadcast{event: "deployments/update"}
      refute_receive %Broadcast{event: "components/updated"}, 100
    end

    test "resuming the group sends its components", %{deployment_group: deployment_group, user: user} do
      refute deployment_group.is_active

      {:ok, _} = ManagedDeployments.update_deployment_group(deployment_group, %{is_active: true}, user)

      assert_receive %Broadcast{event: "components/updated"}
    end

    test "pausing it doesn't", %{deployment_group: deployment_group, user: user} do
      {:ok, deployment_group} = ManagedDeployments.update_deployment_group(deployment_group, %{is_active: true}, user)
      assert_receive %Broadcast{event: "components/updated"}

      {:ok, _} = ManagedDeployments.update_deployment_group(deployment_group, %{is_active: false}, user)

      refute_receive %Broadcast{event: "components/updated"}, 100
    end
  end
end
