defmodule NervesHubWeb.Extensions.ComponentsTest do
  @moduledoc """
  Component updates end to end, through a real device socket: a device on its
  release's firmware is sent the release's artifacts as the extension
  attaches, reports how one goes, and its next snapshot settles it.
  """

  use NervesHubWeb.ChannelCase
  use DefaultMocks

  alias NervesHub.AnalyticsRepo
  alias NervesHub.ComponentUpdates.ComponentStatus
  alias NervesHub.Fixtures
  alias NervesHub.ManagedDeployments
  alias NervesHub.Repo
  alias NervesHubWeb.DeviceChannel
  alias NervesHubWeb.DeviceSocket
  alias NervesHubWeb.ExtensionsChannel

  @lock %{"namespace" => "zwave", "vendor" => "0129", "model" => "lock", "serial" => "a"}

  setup %{tmp_dir: tmp_dir} do
    AnalyticsRepo.query!("TRUNCATE TABLE device_component_history")
    on_exit(fn -> AnalyticsRepo.query!("TRUNCATE TABLE device_component_history") end)

    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org, %{extensions: %{components: true}})
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
    firmware = Fixtures.firmware_fixture(org_key, product, %{version: "0.0.1", dir: tmp_dir})
    deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user, is_active: true})
    device = Fixtures.device_fixture(org, product, firmware, %{deployment_id: deployment_group.id})
    %{db_cert: certificate} = Fixtures.device_certificate_fixture(device)

    Fixtures.device_components_fixture(device, [Map.put(@lock, "versions", %{"firmware" => "2.2.1"})])

    artifact =
      Fixtures.component_artifact_fixture(product, user, %{namespace: "zwave", vendor: "0129", model: "lock"}, %{
        "version" => "2.2.2"
      })

    {:ok, _} =
      ManagedDeployments.create_deployment_release(deployment_group, firmware, nil, user, %{},
        component_artifacts: [artifact]
      )

    %{device: device, certificate: certificate}
  end

  defp connect_device(certificate, device) do
    {:ok, socket} = connect(DeviceSocket, %{}, connect_info: %{peer_data: %{ssl_cert: certificate.der}})

    params = %{"device_api_version" => "2.2.0"}
    {:ok, _, _device_channel} = subscribe_and_join(socket, DeviceChannel, "device:#{device.id}", params)
    assert_push("extensions:get", _)

    {:ok, attach_list, ext_channel} =
      subscribe_and_join(socket, ExtensionsChannel, "extensions", Map.put(params, "components", "0.1.0"))

    assert "components" in attach_list
    ext_channel
  end

  # Pushes are handled in order by the channel process, so once it has answered
  # a state read, everything pushed before has been handled.
  defp settle(ext_channel), do: :sys.get_state(ext_channel.channel_pid)

  test "sends the release's artifacts, takes a status, and settles it", %{certificate: certificate, device: device} do
    ext_channel = connect_device(certificate, device)

    push(ext_channel, "components:attached", %{})
    assert_push("components:sync", %{})
    assert_push("components:target_versions", %{"artifacts" => [artifact]})
    assert %{"update_id" => update_id, "key" => "firmware", "version" => "2.2.2", "url" => _} = artifact

    push(ext_channel, "components:update_status", %{"update_id" => update_id, "serial" => "a", "status" => "installed"})
    settle(ext_channel)
    assert %{status: :installed, outcome: nil} = Repo.one!(ComponentStatus)

    lock = Map.put(@lock, "versions", %{"firmware" => "2.2.2"})
    push(ext_channel, "components:snapshot", %{"components" => [lock]})
    settle(ext_channel)
    assert %{outcome: :done} = Repo.one!(ComponentStatus)

    push(ext_channel, "components:request_target_versions", %{})
    assert_push("components:target_versions", %{"artifacts" => [%{"update_id" => ^update_id}]})

    close_cleanly(ext_channel)
  end
end
