defmodule NervesHub.ComponentUpdatesTest do
  # Component snapshots write ClickHouse history, which every test shares.
  use NervesHub.DataCase, async: false

  alias NervesHub.AnalyticsRepo
  alias NervesHub.AuditLogs
  alias NervesHub.ComponentArtifacts
  alias NervesHub.ComponentUpdates
  alias NervesHub.ComponentUpdates.ComponentStatus
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Components
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.Repo
  alias NervesHub.Support.ComponentArtifactFiles, as: Files

  @lock %{namespace: "zwave", vendor: "0129", model: "lock"}
  @web %{namespace: "container", vendor: "ghcr.io", model: "nerves-hub/nerves-hub"}
  @api %{namespace: "container", vendor: "ghcr.io", model: "nerves-hub/api"}

  setup %{tmp_dir: tmp_dir} do
    AnalyticsRepo.query!("TRUNCATE TABLE device_component_history")
    on_exit(fn -> AnalyticsRepo.query!("TRUNCATE TABLE device_component_history") end)

    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
    deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user, is_active: true})
    device = Fixtures.device_fixture(org, product, firmware, %{deployment_id: deployment_group.id})

    Fixtures.device_components_fixture(device, [door_lock("a", %{"firmware" => "2.2.1"}), door_lock("b", %{})])

    artifact = Fixtures.component_artifact_fixture(product, user, @lock, %{"version" => "2.2.2", "label" => "Relock"})

    {:ok, {_release, deployment_group}} =
      ManagedDeployments.create_deployment_release(deployment_group, firmware, nil, user, %{},
        component_artifacts: [artifact]
      )

    device_info = %DeviceInfo{device_id: device.id, product_id: product.id, org_id: org.id}

    %{
      user: user,
      org: org,
      org_key: org_key,
      product: product,
      firmware: firmware,
      deployment_group: deployment_group,
      device: device,
      device_info: device_info,
      artifact: artifact
    }
  end

  defp door_lock(serial, versions) do
    %{"namespace" => "zwave", "vendor" => "0129", "model" => "lock", "serial" => serial, "versions" => versions}
  end

  defp container(model, serial, versions) do
    %{
      "namespace" => "container",
      "vendor" => model.vendor,
      "model" => model.model,
      "serial" => serial,
      "versions" => versions
    }
  end

  defp update_id(device) do
    {:ok, [%{"update_id" => update_id}]} = ComponentUpdates.target_versions(device.id)
    update_id
  end

  defp snapshot(device_info, components) do
    {:ok, entries} = Components.parse(components)
    :ok = Components.sync_snapshot(device_info, entries)
    ComponentUpdates.settle(device_info, entries)
  end

  defp status!(serial) do
    ComponentStatus
    |> join(:inner, [s], c in assoc(s, :device_component))
    |> where([_s, c], c.serial == ^serial)
    |> Repo.one!()
  end

  describe "target_versions/2" do
    test "lists the release's artifacts for a device on its firmware", %{device: device, artifact: artifact} do
      now = ~U[2026-12-03 10:00:00.000000Z]

      assert {:ok, [sent]} = ComponentUpdates.target_versions(device.id, now)

      assert %{
               "update_id" => update_id,
               "namespace" => "zwave",
               "vendor" => "0129",
               "model" => "lock",
               "key" => "firmware",
               "version" => "2.2.2",
               "label" => "Relock",
               "format" => "binary",
               "url" => url,
               "size" => size,
               "sha256" => sha256,
               "expires_at" => "2026-12-04T10:00:00Z"
             } = sent

      assert {:ok, _} = Ecto.UUID.cast(update_id)
      assert is_binary(url)
      assert size == artifact.size
      assert sha256 == artifact.sha256
    end

    test "names the same update however often it's sent", %{device: device} do
      assert update_id(device) == update_id(device)
    end

    test "a new release names new updates", context do
      %{device: device, deployment_group: deployment_group, firmware: firmware, user: user} = context
      before = update_id(device)

      keypad =
        Fixtures.component_artifact_fixture(context.product, user, @lock, %{"key" => "keypad_config", "version" => "8"})

      {:ok, _} =
        ManagedDeployments.create_deployment_release(deployment_group, firmware, nil, user, %{},
          component_artifacts: [context.artifact, keypad]
        )

      assert {:ok, sent} = ComponentUpdates.target_versions(device.id)
      assert [firmware_update, _keypad] = sent
      assert firmware_update["key"] == "firmware"
      refute firmware_update["update_id"] == before
    end

    test "is empty for a release that carries nothing", context do
      %{deployment_group: deployment_group, user: user} = context
      firmware = Fixtures.firmware_fixture(context.org_key, context.product, %{dir: context.tmp_dir})
      {:ok, _} = ManagedDeployments.create_deployment_release(deployment_group, firmware, nil, user, %{})

      device = Fixtures.device_fixture(context.org, context.product, firmware, %{deployment_id: deployment_group.id})

      assert ComponentUpdates.target_versions(device.id) == {:ok, []}
    end

    test "sends nothing to a device not yet on its release's firmware", context do
      %{device: device, deployment_group: deployment_group, user: user} = context
      firmware = Fixtures.firmware_fixture(context.org_key, context.product, %{dir: context.tmp_dir})

      {:ok, _} =
        ManagedDeployments.create_deployment_release(deployment_group, firmware, nil, user, %{},
          component_artifacts: [context.artifact]
        )

      assert ComponentUpdates.target_versions(device.id) == :none
    end

    test "sends nothing in a paused group", %{device: device, deployment_group: deployment_group, user: user} do
      {:ok, _} = ManagedDeployments.update_deployment_group(deployment_group, %{is_active: false}, user)

      assert ComponentUpdates.target_versions(device.id) == :none
    end

    test "sends nothing to a device whose updates are off", %{device: device} do
      {:ok, device} = device |> Ecto.Changeset.change(update_mode: :off) |> Repo.update()

      assert ComponentUpdates.target_versions(device.id) == :none
    end

    test "sends the same list to a device that manages its own updates", %{device: device} do
      {:ok, device} = device |> Ecto.Changeset.change(update_mode: :device_managed) |> Repo.update()

      assert {:ok, [_]} = ComponentUpdates.target_versions(device.id)
    end

    test "sends nothing to a device in no group", %{device: device} do
      {:ok, device} = device |> Ecto.Changeset.change(deployment_id: nil) |> Repo.update()

      assert ComponentUpdates.target_versions(device.id) == :none
    end
  end

  describe "record_status/2" do
    test "keeps the latest status for each component", %{device: device, device_info: device_info} do
      update_id = update_id(device)

      report = %{"update_id" => update_id, "serial" => "a", "status" => "downloading", "progress" => 40}
      assert ComponentUpdates.record_status(device_info, report) == :ok
      assert %{status: :downloading, progress: 40, outcome: nil} = status!("a")

      report = %{
        "update_id" => update_id,
        "serial" => "a",
        "status" => "retrying",
        "reason" => "download_failed",
        "attempt" => 2
      }

      assert ComponentUpdates.record_status(device_info, report) == :ok
      assert %{status: :retrying, progress: nil, attempt: 2, reason: :download_failed} = status!("a")
    end

    test "a failure is failed at once", %{device: device, device_info: device_info} do
      report = %{
        "update_id" => update_id(device),
        "serial" => "a",
        "status" => "failed",
        "reason" => "rejected",
        "detail" => String.duplicate("x", 300)
      }

      assert ComponentUpdates.record_status(device_info, report) == :ok
      assert %{status: :failed, outcome: :failed, reason: :rejected, detail: detail} = status!("a")
      assert String.length(detail) == 255
    end

    test "cuts a detail to as many code points as the column holds", %{device: device, device_info: device_info} do
      # Each "é" here is two code points, so 200 of them fit in 255 graphemes
      # but not in 255 code points.
      report = %{
        "update_id" => update_id(device),
        "serial" => "a",
        "status" => "failed",
        "reason" => "other",
        "detail" => String.duplicate("e\u0301", 200)
      }

      assert ComponentUpdates.record_status(device_info, report) == :ok
      assert %{detail: detail} = status!("a")
      assert length(String.codepoints(detail)) == 255
    end

    test "ignores an update that isn't the device's", %{device_info: device_info} do
      report = %{"update_id" => Ecto.UUID.generate(), "serial" => "a", "status" => "queued"}

      assert ComponentUpdates.record_status(device_info, report) == :ignored
      assert Repo.aggregate(ComponentStatus, :count) == 0
    end

    test "ignores a component of another model", %{device: device, device_info: device_info} do
      Fixtures.device_components_fixture(device, [
        door_lock("a", %{}),
        %{"namespace" => "zwave", "vendor" => "0129", "model" => "probe", "serial" => "p", "versions" => %{}}
      ])

      report = %{"update_id" => update_id(device), "serial" => "p", "status" => "queued"}

      assert ComponentUpdates.record_status(device_info, report) == :ignored
    end

    test "refuses a report the contract doesn't allow", %{device: device, device_info: device_info} do
      update_id = update_id(device)

      assert {:error, :bad_status} =
               ComponentUpdates.record_status(device_info, %{
                 "update_id" => update_id,
                 "serial" => "a",
                 "status" => "done"
               })

      assert {:error, :bad_reason} =
               ComponentUpdates.record_status(device_info, %{
                 "update_id" => update_id,
                 "serial" => "a",
                 "status" => "failed"
               })

      assert {:error, :out_of_range} =
               ComponentUpdates.record_status(device_info, %{
                 "update_id" => update_id,
                 "serial" => "a",
                 "status" => "installing",
                 "progress" => 101
               })

      assert {:error, :bad_update_id} =
               ComponentUpdates.record_status(device_info, %{
                 "update_id" => "nope",
                 "serial" => "a",
                 "status" => "queued"
               })

      # Postgres won't take a NUL, or a string that isn't UTF-8.
      for serial <- ["a\0", <<0xFF>>] do
        assert {:error, :bad_serial} =
                 ComponentUpdates.record_status(device_info, %{
                   "update_id" => update_id,
                   "serial" => serial,
                   "status" => "failed",
                   "reason" => "other"
                 })
      end

      assert {:error, :bad_detail} =
               ComponentUpdates.record_status(device_info, %{
                 "update_id" => update_id,
                 "serial" => "a",
                 "status" => "failed",
                 "reason" => "other",
                 "detail" => "bad\0"
               })
    end
  end

  describe "settle/2" do
    setup %{device: device, device_info: device_info} do
      update_id = update_id(device)

      for serial <- ["a", "b"] do
        :ok =
          ComponentUpdates.record_status(device_info, %{
            "update_id" => update_id,
            "serial" => serial,
            "status" => "installed"
          })
      end

      %{update_id: update_id}
    end

    test "a component reporting the artifact's version is done", %{device_info: device_info} do
      snapshot(device_info, [door_lock("a", %{"firmware" => "2.2.2"}), door_lock("b", %{"firmware" => "2.2.1"})])

      assert %{outcome: :done, reported_version: nil} = status!("a")
      assert %{outcome: :failed, reported_version: "2.2.1"} = status!("b")
    end

    test "one that has never reported the key can't be confirmed", %{device_info: device_info} do
      snapshot(device_info, [door_lock("a", %{"firmware" => "2.2.2"}), door_lock("b", %{"keypad_config" => "7"})])

      assert %{outcome: :unconfirmed} = status!("b")
    end

    test "one the snapshot can't reach waits for the next", %{device_info: device_info} do
      snapshot(device_info, [door_lock("a", %{"firmware" => "2.2.2"}), Map.put(door_lock("b", %{}), "reachable", false)])

      assert %{outcome: nil} = status!("b")

      snapshot(device_info, [door_lock("a", %{"firmware" => "2.2.2"}), door_lock("b", %{"firmware" => "2.2.2"})])
      assert %{outcome: :done} = status!("b")
    end

    test "installed sent again keeps what was settled", %{device_info: device_info, update_id: update_id} do
      snapshot(device_info, [door_lock("a", %{"firmware" => "2.2.2"}), door_lock("b", %{})])

      :ok =
        ComponentUpdates.record_status(device_info, %{
          "update_id" => update_id,
          "serial" => "a",
          "status" => "installed"
        })

      assert %{outcome: :done} = status!("a")

      :ok =
        ComponentUpdates.record_status(device_info, %{
          "update_id" => update_id,
          "serial" => "a",
          "status" => "installing"
        })

      assert %{outcome: nil} = status!("a")
    end
  end

  describe "failures/3 and retry_failures/3" do
    setup %{device: device, device_info: device_info} do
      update_id = update_id(device)

      :ok =
        ComponentUpdates.record_status(device_info, %{
          "update_id" => update_id,
          "serial" => "a",
          "status" => "failed",
          "reason" => "rejected",
          "detail" => "bootloader refused the image"
        })

      %{update_id: update_id}
    end

    test "lists a component whose update failed on its group's current release", context do
      assert {[failure], 1} = ComponentUpdates.failures(context.product, @lock, 10)

      assert failure.device.identifier == context.device.identifier
      assert failure.deployment_group.name == context.deployment_group.name
      assert failure.component.serial == "a"
      assert failure.artifact.id == context.artifact.id
      assert %{reason: :rejected, detail: "bootloader refused the image"} = failure.status
    end

    test "leaves out a component that reports the version now", %{device_info: device_info, product: product} do
      snapshot(device_info, [door_lock("a", %{"firmware" => "2.2.2"}), door_lock("b", %{})])

      assert {[], 0} = ComponentUpdates.failures(product, @lock, 10)
    end

    test "leaves out a failure once the group has a newer release", context do
      %{deployment_group: deployment_group, firmware: firmware, user: user, product: product} = context
      newer = Fixtures.component_artifact_fixture(product, user, @lock, %{"version" => "2.2.3"})

      {:ok, _} =
        ManagedDeployments.create_deployment_release(deployment_group, firmware, nil, user, %{},
          component_artifacts: [newer]
        )

      assert {[], 0} = ComponentUpdates.failures(product, @lock, 10)
    end

    test "retrying sends the artifact under a new update_id and tells the device", context do
      %{device: device, product: product, user: user, update_id: before} = context
      :ok = Phoenix.PubSub.subscribe(NervesHub.PubSub, "device:#{device.id}:extensions")

      assert {:ok, 1} = ComponentUpdates.retry_failures(product, Map.put(@lock, :model_name, "Lock"), user)

      assert_receive {NervesHub.Extensions.Components, :send_target_versions}
      refute update_id(device) == before
      assert {[], 0} = ComponentUpdates.failures(product, @lock, 10)

      assert [%{description: description}] =
               context.deployment_group |> AuditLogs.logs_for() |> Enum.filter(&(&1.description =~ "retried"))

      assert description ==
               "User #{user.name} retried 1 failed 0129 Lock update for deployment group #{context.deployment_group.name}"
    end

    test "a retry that fails again is listed again", context do
      %{device: device, device_info: device_info, product: product, user: user} = context
      {:ok, 1} = ComponentUpdates.retry_failures(product, @lock, user)

      :ok =
        ComponentUpdates.record_status(device_info, %{
          "update_id" => update_id(device),
          "serial" => "a",
          "status" => "failed",
          "reason" => "install_failed"
        })

      assert {[%{status: %{reason: :install_failed}}], 1} = ComponentUpdates.failures(product, @lock, 10)
    end

    test "nothing to retry sends nothing", %{product: product, user: user, device_info: device_info} do
      snapshot(device_info, [door_lock("a", %{"firmware" => "2.2.2"}), door_lock("b", %{})])

      assert {:ok, 0} = ComponentUpdates.retry_failures(product, @lock, user)
    end
  end

  describe "container images" do
    setup context do
      %{device: device, product: product, user: user} = context

      # A container runs one image, so the archive is one container's and the
      # registry image another's.
      Fixtures.device_components_fixture(device, [
        door_lock("a", %{"firmware" => "2.2.2"}),
        container(@web, "web", %{"image_id" => "sha256:" <> String.duplicate("0", 64)}),
        container(@api, "api", %{"image_digest" => "sha256:" <> String.duplicate("0", 64)})
      ])

      {archive, digests} = Files.image_archive(store: :containerd)
      path = Files.write!("web.tar.gz", archive)
      {:ok, info} = ComponentArtifacts.inspect_file(path, "web.tar.gz")
      {:ok, archive} = ComponentArtifacts.create(product, user, @web, info, path, %{})

      index = "sha256:" <> String.duplicate("1", 64)
      arm64 = "sha256:" <> String.duplicate("2", 64)

      {:ok, reference} =
        ComponentArtifacts.add_image(
          product,
          user,
          @api,
          %{
            digest: index,
            reference: "ghcr.io/nerves-hub/api@" <> index,
            tag: "2.6.1",
            manifest_digests: [arm64],
            platforms: ["linux/arm64"],
            size: 1234
          },
          %{"label" => "2.6.1"}
        )

      {:ok, _} =
        ManagedDeployments.create_deployment_release(context.deployment_group, context.firmware, nil, user, %{},
          component_artifacts: [archive, reference]
        )

      {:ok, sent} = ComponentUpdates.target_versions(device.id, ~U[2026-12-03 10:00:00.000000Z])
      sent = Map.new(sent, &{&1["key"], &1})

      %{archive: archive, reference: reference, digests: digests, index: index, arm64: arm64, sent: sent}
    end

    test "sends an archive as a file, and a reference as what to pull", context do
      %{sent: sent, archive: archive, digests: digests, index: index, arm64: arm64} = context

      assert %{
               "format" => "docker_archive",
               "version" => config_digest,
               "url" => url,
               "size" => size,
               "sha256" => sha256,
               "expires_at" => "2026-12-04T10:00:00Z",
               "platform" => "linux/arm64",
               "index_digest" => index_digest
             } = sent["image_id"]

      assert config_digest == digests.config_digest
      assert index_digest == digests.index_digest
      assert is_binary(url)
      assert {size, sha256} == {archive.size, archive.sha256}

      assert sent["image_digest"] |> Map.delete("update_id") == %{
               "namespace" => "container",
               "vendor" => "ghcr.io",
               "model" => "nerves-hub/api",
               "key" => "image_digest",
               "version" => index,
               "label" => "2.6.1",
               "format" => "image_reference",
               "reference" => "ghcr.io/nerves-hub/api@" <> index,
               "tag" => "2.6.1",
               "manifest_digests" => [arm64]
             }
    end

    test "a component reporting another digest the image goes by is done", context do
      %{device_info: device_info, sent: sent} = context

      for {key, serial} <- [{"image_id", "web"}, {"image_digest", "api"}] do
        :ok =
          ComponentUpdates.record_status(device_info, %{
            "update_id" => sent[key]["update_id"],
            "serial" => serial,
            "status" => "installed"
          })
      end

      snapshot(device_info, [
        door_lock("a", %{"firmware" => "2.2.2"}),
        container(@web, "web", %{"image_id" => context.digests.index_digest}),
        container(@api, "api", %{"image_digest" => context.arm64})
      ])

      assert [:done, :done] = ComponentStatus |> Repo.all() |> Enum.map(& &1.outcome)
    end

    test "a failure isn't listed once the component reports another digest the image goes by", context do
      %{device_info: device_info, sent: sent, product: product} = context

      :ok =
        ComponentUpdates.record_status(device_info, %{
          "update_id" => sent["image_id"]["update_id"],
          "serial" => "web",
          "status" => "failed",
          "reason" => "install_failed"
        })

      assert {[_failure], 1} = ComponentUpdates.failures(product, @web, 10)

      snapshot(device_info, [
        door_lock("a", %{"firmware" => "2.2.2"}),
        container(@web, "web", %{"image_id" => context.digests.index_digest}),
        container(@api, "api", %{"image_digest" => "sha256:" <> String.duplicate("0", 64)})
      ])

      assert {[], 0} = ComponentUpdates.failures(product, @web, 10)
    end
  end
end
