defmodule NervesHub.ComponentUpdates.RolloutTest do
  # Component snapshots write ClickHouse history, which every test shares.
  use NervesHub.DataCase, async: false

  alias NervesHub.AnalyticsRepo
  alias NervesHub.ComponentArtifacts
  alias NervesHub.ComponentUpdates
  alias NervesHub.ComponentUpdates.Rollout
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Components
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.Support.ComponentArtifactFiles, as: Files

  @lock %{namespace: "zwave", vendor: "0129", model: "lock"}
  @sensor %{namespace: "ble", vendor: "acme", model: "door-sensor"}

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

    # An artifact can only be uploaded for a model the product reports. This
    # one is on a device outside the group, so it's never counted.
    outside = Fixtures.device_fixture(org, product, firmware)
    Fixtures.device_components_fixture(outside, [door_lock("outside", %{"firmware" => "2.2.1"})])

    artifact = Fixtures.component_artifact_fixture(product, user, @lock, %{"version" => "2.2.2"})

    %{
      user: user,
      org: org,
      org_key: org_key,
      product: product,
      firmware: firmware,
      deployment_group: deployment_group,
      device: device,
      device_info: %DeviceInfo{device_id: device.id, product_id: product.id, org_id: org.id},
      artifact: artifact
    }
  end

  defp door_lock(serial, versions) do
    %{"namespace" => "zwave", "vendor" => "0129", "model" => "lock", "serial" => serial, "versions" => versions}
  end

  defp release(context, artifacts) do
    {:ok, {_release, deployment_group}} =
      ManagedDeployments.create_deployment_release(context.deployment_group, context.firmware, nil, context.user, %{},
        component_artifacts: artifacts
      )

    deployment_group
  end

  defp rollout(context) do
    context.product
    |> ManagedDeployments.get_by_product_and_id!(context.deployment_group.id)
    |> Rollout.for_group()
  end

  defp snapshot(device_info, components) do
    {:ok, entries} = Components.parse(components)
    :ok = Components.sync_snapshot(device_info, entries)
    ComponentUpdates.settle(device_info, entries)
  end

  defp report(device_info, update_id, serial, status, extra \\ %{}) do
    payload = Map.merge(%{"update_id" => update_id, "serial" => serial, "status" => status}, extra)
    :ok = ComponentUpdates.record_status(device_info, payload)
  end

  defp container(versions) do
    %{
      "namespace" => "container",
      "vendor" => "ghcr.io",
      "model" => "nerves-hub/nerves-hub",
      "serial" => "web",
      "versions" => versions
    }
  end

  defp update_id(device) do
    {:ok, [%{"update_id" => update_id}]} = ComponentUpdates.target_versions(device.id)
    update_id
  end

  test "nil for a release that carries no artifacts", context do
    assert rollout(context) == nil
  end

  test "counts each component of the model on devices running the release's firmware", context do
    %{device: device, device_info: device_info} = context

    Fixtures.device_components_fixture(device, [
      door_lock("done", %{"firmware" => "2.2.2"}),
      door_lock("updating", %{"firmware" => "2.2.1"}),
      door_lock("unconfirmed", %{}),
      door_lock("failed", %{"firmware" => "2.2.1"}),
      door_lock("waiting", %{"firmware" => "2.2.1"}),
      door_lock("pending", %{"firmware" => "2.2.1"})
    ])

    # On other firmware, so it isn't sent the release's artifacts yet.
    other_firmware = Fixtures.firmware_fixture(context.org_key, context.product, %{dir: context.tmp_dir})

    elsewhere =
      Fixtures.device_fixture(context.org, context.product, other_firmware, %{
        deployment_id: context.deployment_group.id
      })

    Fixtures.device_components_fixture(elsewhere, [door_lock("elsewhere", %{"firmware" => "2.2.1"})])

    _ = release(context, [context.artifact])
    update_id = update_id(device)

    report(device_info, update_id, "updating", "downloading", %{"progress" => 40})
    report(device_info, update_id, "unconfirmed", "installed")
    report(device_info, update_id, "failed", "failed", %{"reason" => "rejected"})
    report(device_info, update_id, "waiting", "waiting")

    snapshot(device_info, [door_lock("unconfirmed", %{})])

    assert %{rows: [row], left_out: []} = rollout(context)

    assert row.artifact.id == context.artifact.id
    assert row.previous == nil

    assert %{total: 6, done: 1, updating: 1, unconfirmed: 1, failed: 1, waiting: 1, pending: 1} = row
  end

  test "a component reporting another digest the image goes by is done", context do
    %{device: device, device_info: device_info} = context
    web = %{namespace: "container", vendor: "ghcr.io", model: "nerves-hub/nerves-hub"}

    Fixtures.device_components_fixture(device, [container(%{})])

    {archive, digests} = Files.image_archive(store: :containerd)
    path = Files.write!("web.tar.gz", archive)
    {:ok, info} = ComponentArtifacts.inspect_file(path, "web.tar.gz")
    {:ok, artifact} = ComponentArtifacts.create(context.product, context.user, web, info, path, %{})
    _ = release(context, [artifact])

    snapshot(device_info, [container(%{"image_id" => digests.index_digest})])
    assert %{rows: [%{total: 1, done: 1}]} = rollout(context)

    snapshot(device_info, [container(%{"image_id" => digests.config_digest})])
    assert %{rows: [%{total: 1, done: 1}]} = rollout(context)
  end

  test "an installed component counts as updating until a snapshot settles it", context do
    %{device: device, device_info: device_info} = context
    Fixtures.device_components_fixture(device, [door_lock("a", %{"firmware" => "2.2.1"})])
    _ = release(context, [context.artifact])

    report(device_info, update_id(device), "a", "installed")
    assert %{rows: [%{updating: 1, done: 0}]} = rollout(context)

    snapshot(device_info, [door_lock("a", %{"firmware" => "2.2.2"})])
    assert %{rows: [%{updating: 0, done: 1}]} = rollout(context)
  end

  test "a retried failure waits to be heard from again", context do
    %{device: device, device_info: device_info, product: product} = context
    Fixtures.device_components_fixture(device, [door_lock("a", %{"firmware" => "2.2.1"})])
    _ = release(context, [context.artifact])

    report(device_info, update_id(device), "a", "failed", %{"reason" => "install_failed"})
    assert %{rows: [%{failed: 1}]} = rollout(context)

    assert {:ok, 1} = ComponentUpdates.retry_failures(product, Map.put(@lock, :model_name, "Lock"), context.user)
    assert %{rows: [%{failed: 0, pending: 1}]} = rollout(context)

    report(device_info, update_id(device), "a", "installing")
    assert %{rows: [%{pending: 0, updating: 1}]} = rollout(context)
  end

  test "names what the release before carried for the same model and key", context do
    newer = Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{"version" => "2.2.3"})

    keypad =
      Fixtures.component_artifact_fixture(context.product, context.user, @lock, %{
        "key" => "keypad_config",
        "version" => "7"
      })

    _ = release(context, [context.artifact])
    _ = release(context, [newer, keypad])

    assert %{rows: [firmware_row, keypad_row], previous_release: previous_release} = rollout(context)
    assert firmware_row.artifact.id == newer.id
    assert firmware_row.previous.id == context.artifact.id
    assert keypad_row.artifact.id == keypad.id
    assert keypad_row.previous == nil
    assert previous_release.firmware.id == context.firmware.id
  end

  test "lists the models with an upload that the release leaves out", context do
    %{device: device, product: product, user: user} = context

    Fixtures.device_components_fixture(device, [
      door_lock("a", %{"firmware" => "2.2.1"}),
      Map.merge(Map.new(@sensor, fn {key, value} -> {to_string(key), value} end), %{
        "serial" => "s1",
        "versions" => %{"firmware" => "1"}
      }),
      %{"namespace" => "usb", "vendor" => "0403", "model" => "6001", "serial" => "u1", "versions" => %{}}
    ])

    _ = Fixtures.component_artifact_fixture(product, user, @sensor, %{"version" => "2"})
    _ = release(context, [context.artifact])

    assert %{left_out: [left_out]} = rollout(context)
    assert %{namespace: "ble", vendor: "acme", model: "door-sensor", devices: 1} = left_out
  end
end
