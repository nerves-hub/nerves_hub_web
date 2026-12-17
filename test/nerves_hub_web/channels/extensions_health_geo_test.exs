defmodule NervesHubWeb.Extensions.HealthGeoTest do
  use NervesHubWeb.ChannelCase
  use DefaultMocks

  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Devices.DeviceLocation
  alias NervesHub.Devices.Metrics
  alias NervesHub.Devices.PubSub
  alias NervesHub.Extensions.Geo
  alias NervesHub.Extensions.Health
  alias NervesHub.Extensions.PubSub, as: ExtPubSub
  alias NervesHub.Fixtures
  alias NervesHubWeb.DeviceChannel
  alias NervesHubWeb.DeviceSocket
  alias NervesHubWeb.ExtensionsChannel
  # ---- Helpers ----
  alias Phoenix.Socket.Broadcast
  alias Phoenix.Socket.Message

  defp build_socket(tmp_dir) do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    org_key = Fixtures.org_key_fixture(org, user, tmp_dir)

    firmware =
      Fixtures.firmware_fixture(org_key, product, %{
        version: "0.0.1",
        dir: tmp_dir
      })

    _deployment_group = Fixtures.deployment_group_fixture(firmware, %{user: user})

    device = Fixtures.device_fixture(org, product, firmware, %{tags: ["beta"]})
    %{db_cert: certificate} = Fixtures.device_certificate_fixture(device)

    {:ok, socket} =
      connect(DeviceSocket, %{}, connect_info: %{peer_data: %{ssl_cert: certificate.der}})

    params = %{"device_api_version" => "2.2.0"}

    {:ok, _, _device_channel} =
      subscribe_and_join(socket, DeviceChannel, "device:#{device.id}", params)

    assert_push("extensions:get", _)

    {socket, device}
  end

  defp join_extensions(socket, extension_versions) do
    params = Map.merge(%{"device_api_version" => "2.2.0"}, extension_versions)
    {:ok, _attach_list, ext_channel} = subscribe_and_join(socket, ExtensionsChannel, "extensions", params)
    ext_channel
  end

  defp attach_extension(ext_channel, name) do
    push(ext_channel, "#{name}:attached", %{})
    :sys.get_state(ext_channel.channel_pid)
  end

  # ---- Product with the health extension disabled ----

  describe "product with the health extension disabled" do
    test "attaches nothing health-shaped and stores nothing", %{tmp_dir: tmp_dir} do
      user = Fixtures.user_fixture()
      org = Fixtures.org_fixture(user)
      product = Fixtures.product_fixture(user, org, %{extensions: %{health: false, geo: true}})
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{version: "0.0.1", dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware, %{tags: ["beta"]})
      %{db_cert: certificate} = Fixtures.device_certificate_fixture(device)

      {:ok, socket} = connect(DeviceSocket, %{}, connect_info: %{peer_data: %{ssl_cert: certificate.der}})

      params = %{"device_api_version" => "2.2.0"}
      {:ok, _, _device_channel} = subscribe_and_join(socket, DeviceChannel, "device:#{device.id}", params)
      assert_push("extensions:get", _)

      # The device offers health; the server's attach list must not take it.
      params = Map.merge(%{"device_api_version" => "2.2.0"}, %{"health" => "0.0.1", "geo" => "0.0.1"})
      {:ok, attach_list, ext_channel} = subscribe_and_join(socket, ExtensionsChannel, "extensions", params)

      refute "health" in attach_list

      # Even a rogue report from an unattached extension is refused untouched:
      # the server replies "detach" and processes nothing.
      ref = push(ext_channel, "health:report", %{"value" => %{"metrics" => %{"cpu_usage_percent" => 99.0}}})
      assert_reply(ref, :error, "detach")

      assert NervesHub.Repo.aggregate(DeviceHealth, :count) == 0
      assert Metrics.get_latest_metric_set(device.id) == %{}
    end
  end

  # ---- Extensions.Health ----

  describe "Extensions.Health attach" do
    test "starts a health check timer on attach", %{tmp_dir: tmp_dir} do
      # The first check fires at a random point in this window. An hour keeps
      # it from landing inside the test, which a minute does not.
      original = Application.get_env(:nerves_hub, :extension_config)
      Application.put_env(:nerves_hub, :extension_config, health: [first_check_window_seconds: 3600])
      on_exit(fn -> Application.put_env(:nerves_hub, :extension_config, original) end)

      {socket, _device} = build_socket(tmp_dir)
      ext_channel = join_extensions(socket, %{"health" => "0.0.1"})

      push(ext_channel, "health:attached", %{})
      state = :sys.get_state(ext_channel.channel_pid)

      assert Map.has_key?(state.assigns.link_timers, {"health", :check})
      # Nobody has the device's page open, so the first report is asked for at
      # a random point in the window rather than straight away.
      assert {:send_after, _ref} = state.assigns.link_timers[{"health", :first_check}]

      # An immediate check would be a message the channel sent itself while
      # attaching. Waiting on the channel again means it has handled that
      # message, so its push would already be here.
      :sys.get_state(ext_channel.channel_pid)
      refute_received %Message{event: "health:check"}

      close_cleanly(ext_channel)
    end

    test "the first check, when it fires, asks the device for a report", %{tmp_dir: tmp_dir} do
      {socket, _device} = build_socket(tmp_dir)
      ext_channel = join_extensions(socket, %{"health" => "0.0.1"})
      attach_extension(ext_channel, "health")

      send(ext_channel.channel_pid, {Health, :first_check})

      assert_push("health:check", %{})

      close_cleanly(ext_channel)
    end
  end

  describe "Extensions.Health detach" do
    test "cancels health timer on detach", %{tmp_dir: tmp_dir} do
      {socket, _device} = build_socket(tmp_dir)
      ext_channel = join_extensions(socket, %{"health" => "0.0.1"})
      attach_extension(ext_channel, "health")

      push(ext_channel, "health:detached", %{})
      state = :sys.get_state(ext_channel.channel_pid)

      refute Map.has_key?(state.assigns.link_timers, {"health", :check})
      refute Map.has_key?(state.assigns.link_timers, {"health", :first_check})

      close_cleanly(ext_channel)
    end
  end

  describe "Extensions.Health handle_info :check" do
    test "pushes health:check to device on :check message", %{tmp_dir: tmp_dir} do
      {socket, _device} = build_socket(tmp_dir)
      ext_channel = join_extensions(socket, %{"health" => "0.0.1"})
      attach_extension(ext_channel, "health")

      send(ext_channel.channel_pid, {Health, :check})

      assert_push("health:check", %{})

      close_cleanly(ext_channel)
    end
  end

  describe "Extensions.Health handle_in report — success" do
    test "saves health report and broadcasts health_check_report", %{tmp_dir: tmp_dir} do
      {socket, device} = build_socket(tmp_dir)
      ext_channel = join_extensions(socket, %{"health" => "0.0.1"})
      attach_extension(ext_channel, "health")

      # Subscribe to health report broadcasts via the Extension PubSub
      ExtPubSub.subscribe_reports(device.id)

      report = %{"value" => %{"metrics" => %{}}}
      push(ext_channel, "health:report", report)
      :sys.get_state(ext_channel.channel_pid)

      assert_receive %Broadcast{event: "health_check_report"}, 500

      close_cleanly(ext_channel)
    end

    test "handles empty metrics without crashing", %{tmp_dir: tmp_dir} do
      {socket, _device} = build_socket(tmp_dir)
      ext_channel = join_extensions(socket, %{"health" => "0.0.1"})
      attach_extension(ext_channel, "health")

      push(ext_channel, "health:report", %{"value" => %{}})
      :sys.get_state(ext_channel.channel_pid)

      assert Process.alive?(ext_channel.channel_pid)

      close_cleanly(ext_channel)
    end
  end

  # ---- Extensions.Geo ----

  describe "Extensions.Geo attach" do
    test "sends location_request on attach when geo_interval is 0", %{tmp_dir: tmp_dir} do
      # With geo_interval = 0, no timer is set but location_request is sent immediately
      Application.put_env(:nerves_hub, :extension_config, geo: [interval_minutes: 0])

      on_exit(fn -> Application.delete_env(:nerves_hub, :extension_config) end)

      {socket, _device} = build_socket(tmp_dir)
      ext_channel = join_extensions(socket, %{"geo" => "0.0.1"})

      push(ext_channel, "geo:attached", %{})
      state = :sys.get_state(ext_channel.channel_pid)

      # With interval 0, no timer assigned
      refute Map.has_key?(state.assigns.link_timers, {"geo", :location_request})

      assert_push("geo:location:request", %{})

      close_cleanly(ext_channel)
    end

    test "sets geo timer when interval > 0", %{tmp_dir: tmp_dir} do
      Application.put_env(:nerves_hub, :extension_config, geo: [interval_minutes: 60])
      on_exit(fn -> Application.delete_env(:nerves_hub, :extension_config) end)

      {socket, _device} = build_socket(tmp_dir)
      ext_channel = join_extensions(socket, %{"geo" => "0.0.1"})

      push(ext_channel, "geo:attached", %{})
      state = :sys.get_state(ext_channel.channel_pid)

      assert Map.has_key?(state.assigns.link_timers, {"geo", :location_request})

      assert_push("geo:location:request", %{})

      close_cleanly(ext_channel)
    end
  end

  describe "Extensions.Geo detach" do
    test "cancels geo timer on detach", %{tmp_dir: tmp_dir} do
      Application.put_env(:nerves_hub, :extension_config, geo: [interval_minutes: 60])
      on_exit(fn -> Application.delete_env(:nerves_hub, :extension_config) end)

      {socket, _device} = build_socket(tmp_dir)
      ext_channel = join_extensions(socket, %{"geo" => "0.0.1"})
      attach_extension(ext_channel, "geo")

      assert_push("geo:location:request", %{})

      push(ext_channel, "geo:detached", %{})
      state = :sys.get_state(ext_channel.channel_pid)

      refute Map.has_key?(state.assigns.link_timers, {"geo", :location_request})

      close_cleanly(ext_channel)
    end
  end

  describe "Extensions.Geo handle_in location:update" do
    test "records the location and broadcasts location:updated", %{tmp_dir: tmp_dir} do
      Application.put_env(:nerves_hub, :extension_config, geo: [interval_minutes: 0])
      on_exit(fn -> Application.delete_env(:nerves_hub, :extension_config) end)

      {socket, device} = build_socket(tmp_dir)
      ext_channel = join_extensions(socket, %{"geo" => "0.0.1"})
      attach_extension(ext_channel, "geo")

      assert_push("geo:location:request", %{})

      PubSub.subscribe(device.id)

      location = %{"latitude" => 37.77, "longitude" => -122.41, "source" => "geoip"}
      push(ext_channel, "geo:location:update", location)
      :sys.get_state(ext_channel.channel_pid)

      assert_receive %Broadcast{event: "location:updated"}, 500

      assert %DeviceLocation{latitude: 37.77, longitude: -122.41, source: "geoip"} =
               NervesHub.Repo.get_by(DeviceLocation, device_id: device.id)

      close_cleanly(ext_channel)
    end
  end

  describe "Extensions.Geo handle_info :location_request" do
    test "pushes geo:location:request on :location_request message", %{tmp_dir: tmp_dir} do
      Application.put_env(:nerves_hub, :extension_config, geo: [interval_minutes: 0])
      on_exit(fn -> Application.delete_env(:nerves_hub, :extension_config) end)

      {socket, _device} = build_socket(tmp_dir)
      ext_channel = join_extensions(socket, %{"geo" => "0.0.1"})
      attach_extension(ext_channel, "geo")

      # Consume the one from attach
      assert_push("geo:location:request", %{})

      send(ext_channel.channel_pid, {Geo, :location_request})

      assert_push("geo:location:request", %{})

      close_cleanly(ext_channel)
    end
  end
end
