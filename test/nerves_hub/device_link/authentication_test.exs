defmodule NervesHub.DeviceLink.AuthenticationTest do
  # Not async: shared secrets are switched on through application env.
  use NervesHub.DataCase

  alias NervesHub.Accounts
  alias NervesHub.Analytics.Buffer
  alias NervesHub.AnalyticsRepo
  alias NervesHub.DeviceLink
  alias NervesHub.DeviceLink.Authentication
  alias NervesHub.Devices
  alias NervesHub.Devices.ConnectionRefusal
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceConnectionRefusalHistory
  alias NervesHub.Fixtures
  alias NervesHub.Products
  alias NervesHub.Products.Notification
  alias NervesHub.RateLimit.ConnectionRefusals, as: RateLimit
  alias NervesHub.Repo
  alias NervesHub.Support.Utils
  alias Plug.Crypto.Keys

  setup do
    Application.put_env(:nerves_hub, NervesHubWeb.DeviceSocket, shared_secrets: [enabled: true])

    on_exit(fn ->
      Application.put_env(:nerves_hub, NervesHubWeb.DeviceSocket, shared_secrets: [enabled: false])
    end)

    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)
    {:ok, auth} = Products.create_shared_secret_auth(product)

    %{auth: auth, user: user, org: org}
  end

  describe "authenticate/2 with the hostname the device asked for" do
    setup %{auth: auth, user: user} do
      identifier = Ecto.UUID.generate()
      credentials = {:shared_secret, Map.new(Utils.nh1_key_secret_headers(auth, identifier))}

      %{
        identifier: identifier,
        credentials: credentials,
        other_org: Fixtures.org_fixture(user, %{name: "other_org"})
      }
    end

    test "admits a device on a hostname no org has claimed", %{credentials: credentials} do
      assert {:ok, _} = Authentication.authenticate(credentials, "link.example.com")
    end

    test "admits a device that asked for none", %{credentials: credentials, other_org: other_org} do
      {:ok, _} = Accounts.set_org_device_hostnames(other_org, ["link.example.com"])

      assert {:ok, _} = Authentication.authenticate(credentials, nil)
      assert {:ok, _} = Authentication.authenticate(credentials)
    end

    test "admits a device on a hostname its org has claimed, in any spelling", %{
      credentials: credentials,
      org: org
    } do
      {:ok, _} = Accounts.set_org_device_hostnames(org, ["link.example.com"])

      assert {:ok, _} = Authentication.authenticate(credentials, "link.example.com")
      assert {:ok, _} = Authentication.authenticate(credentials, "LINK.example.com.")
    end

    test "admits a device on a hostname its org shares with another", %{
      credentials: credentials,
      org: org,
      other_org: other_org
    } do
      {:ok, _} = Accounts.set_org_device_hostnames(org, ["link.example.com"])
      {:ok, _} = Accounts.set_org_device_hostnames(other_org, ["link.example.com"])

      assert {:ok, _} = Authentication.authenticate(credentials, "link.example.com")
    end

    test "refuses a device on a hostname only other orgs have claimed, and says why", %{
      credentials: credentials,
      identifier: identifier,
      org: org,
      other_org: other_org
    } do
      {:ok, _} = Accounts.set_org_device_hostnames(other_org, ["link.example.com"])

      ref = :telemetry_test.attach_event_handlers(self(), [[:nerves_hub, :devices, :invalid_auth]])

      assert {:error, :invalid_auth} = Authentication.authenticate(credentials, "LINK.example.com")

      org_id = org.id

      assert_received {[:nerves_hub, :devices, :invalid_auth], ^ref, _,
                       %{reason: :wrong_hostname, server_name: "LINK.example.com", org_id: ^org_id}}

      # It hasn't connected, so it hasn't been provisioned.
      assert %{status: :registered} = Repo.get_by!(Device, identifier: identifier)
    end

    test "a deleted org's claim no longer counts", %{credentials: credentials, other_org: other_org} do
      {:ok, other_org} = Accounts.set_org_device_hostnames(other_org, ["link.example.com"])
      {:ok, _} = Accounts.soft_delete_org(other_org)

      assert {:ok, _} = Authentication.authenticate(credentials, "link.example.com")
    end
  end

  # Deleting a product, or an org with its products, leaves the devices and
  # their certificates and keys where they were.
  describe "authenticate/2 once the device, its product or its org is deleted" do
    setup %{org: org, user: user, tmp_dir: tmp_dir} do
      product = Fixtures.product_fixture(user, org, %{name: "deleted_later"})
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)
      %{cert: cert} = Fixtures.device_certificate_fixture(device, X509.PrivateKey.new_ec(:secp256r1))
      {:ok, device_key} = Devices.create_shared_secret_auth(device)
      {:ok, product_key} = Products.create_shared_secret_auth(product)

      %{
        product: product,
        firmware: firmware,
        device: device,
        cert: {:ssl_cert, X509.Certificate.to_der(cert)},
        device_key: {:shared_secret, Map.new(Utils.nh1_key_secret_headers(device_key, device.identifier))},
        product_key: {:shared_secret, Map.new(Utils.nh1_key_secret_headers(product_key, device.identifier))}
      }
    end

    test "refuses the device however it authenticates once its org is deleted, and says why", context do
      {:ok, _} = Accounts.soft_delete_org(context.org)

      ref = :telemetry_test.attach_event_handlers(self(), [[:nerves_hub, :devices, :invalid_auth]])

      for credentials <- [context.cert, context.device_key, context.product_key] do
        assert {:error, :invalid_auth} = Authentication.authenticate(credentials)
      end

      identifier = context.device.identifier

      # The product key already stopped working with its product.
      for _ <- [:cert, :device_key] do
        assert_received {[:nerves_hub, :devices, :invalid_auth], ^ref, _, %{reason: :deleted, identifier: ^identifier}}
      end

      assert %{status: :registered} = Repo.reload!(context.device)
    end

    test "refuses the device once its product is deleted, and not the org's other devices", context do
      other_product = Fixtures.product_fixture(context.user, context.org, %{name: "still_here"})
      other_device = Fixtures.device_fixture(context.org, other_product, context.firmware)
      %{cert: other_cert} = Fixtures.device_certificate_fixture(other_device, X509.PrivateKey.new_ec(:secp256r1))

      {:ok, _} = Products.delete_product(context.product)

      for credentials <- [context.cert, context.device_key, context.product_key] do
        assert {:error, :invalid_auth} = Authentication.authenticate(credentials)
      end

      assert {:ok, %{device_id: other_device_id}} =
               Authentication.authenticate({:ssl_cert, X509.Certificate.to_der(other_cert)})

      assert other_device_id == other_device.id
    end

    # Deleting a device removes its certificates, and the TLS handshake turns a
    # deleted device away, but neither is the socket's own check.
    test "refuses a deleted device whose certificate is still on record", context do
      context.device
      |> Ecto.Changeset.change(deleted_at: DateTime.truncate(DateTime.utc_now(), :second))
      |> Repo.update!()

      assert {:error, :invalid_auth} = Authentication.authenticate(context.cert)
    end
  end

  # Request params could once set a device's product without its org, and a
  # CA's JITP settings could name another org's product.
  describe "authenticate/2 for a device in another org's product" do
    setup %{org: org, user: user, tmp_dir: tmp_dir} do
      other_user = Fixtures.user_fixture()
      other_org = Fixtures.org_fixture(other_user)
      other_product = Fixtures.product_fixture(other_user, other_org)
      other_key = Fixtures.org_key_fixture(other_org, other_user, tmp_dir)
      firmware = Fixtures.firmware_fixture(other_key, other_product, %{dir: tmp_dir})

      device = Fixtures.device_fixture(org, other_product, firmware)
      %{cert: cert} = Fixtures.device_certificate_fixture(device, X509.PrivateKey.new_ec(:secp256r1))
      {:ok, device_key} = Devices.create_shared_secret_auth(device)
      {:ok, product_key} = Products.create_shared_secret_auth(other_product)

      %{
        device: device,
        credentials: [
          {:ssl_cert, X509.Certificate.to_der(cert)},
          {:shared_secret, Map.new(Utils.nh1_key_secret_headers(device_key, device.identifier))},
          {:shared_secret, Map.new(Utils.nh1_key_secret_headers(product_key, device.identifier))}
        ]
      }
    end

    test "refuses the device however it authenticates, and says why", context do
      ref = :telemetry_test.attach_event_handlers(self(), [[:nerves_hub, :devices, :invalid_auth]])
      identifier = context.device.identifier

      for credentials <- context.credentials do
        assert {:error, :invalid_auth} = Authentication.authenticate(credentials)

        assert_received {[:nerves_hub, :devices, :invalid_auth], ^ref, _,
                         %{reason: :product_in_other_org, identifier: ^identifier}}
      end

      assert %{status: :registered} = Repo.reload!(context.device)
    end
  end

  describe "authenticate/1 with a shared secret" do
    # Every salt carries its signing time, so a cached key is never reused and
    # the table only grows. On a device node that was 150,917 rows in 12 days.
    test "leaves no derived key in Plug.Crypto's cache", %{auth: auth} do
      identifier = Ecto.UUID.generate()

      # The helper signs through Plug.Crypto too, which would cache the very
      # key this test looks for.
      headers = Map.new(Utils.nh1_key_secret_headers(auth, identifier, cache: nil))

      assert {:ok, %{device_identifier: ^identifier}} =
               Authentication.authenticate({:shared_secret, headers})

      assert :ets.match_object(Keys, {{auth.secret, :_, :_, :_, :_}, :_}) == []
    end

    # A device with an RTC and no NTP drifts, and can't be sent a fix until it
    # connects.
    test "admits a device whose clock is up to an hour ahead", %{auth: auth} do
      identifier = Ecto.UUID.generate()
      headers = Utils.nh1_key_secret_headers(auth, identifier, signed_at: System.os_time(:second) + 3500)

      assert {:ok, %{device_identifier: ^identifier}} =
               Authentication.authenticate({:shared_secret, Map.new(headers)})
    end

    test "refuses a device whose clock is further ahead, and says why", %{auth: auth} do
      ref = :telemetry_test.attach_event_handlers(self(), [[:nerves_hub, :devices, :invalid_auth]])
      identifier = Ecto.UUID.generate()
      headers = Utils.nh1_key_secret_headers(auth, identifier, signed_at: System.os_time(:second) + 3700)

      assert {:error, :invalid_auth} = Authentication.authenticate({:shared_secret, Map.new(headers)})

      assert_received {[:nerves_hub, :devices, :invalid_auth], ^ref, _,
                       %{reason: :signed_in_future, identifier: ^identifier, clock_offset_seconds: offset}}

      assert offset in 3690..3700
    end

    test "says how old an expired signature was, and whose", %{auth: auth} do
      ref = :telemetry_test.attach_event_handlers(self(), [[:nerves_hub, :devices, :invalid_auth]])
      identifier = Ecto.UUID.generate()
      headers = Utils.nh1_key_secret_headers(auth, identifier, signed_at: System.os_time(:second) - 180)

      assert {:error, :invalid_auth} = Authentication.authenticate({:shared_secret, Map.new(headers)})

      assert_received {[:nerves_hub, :devices, :invalid_auth], ^ref, _,
                       %{reason: :signature_expired, identifier: ^identifier, clock_offset_seconds: offset}}

      assert offset in -190..-180
    end

    test "says what was wrong with the headers, the key or the signature", %{auth: auth} do
      ref = :telemetry_test.attach_event_handlers(self(), [[:nerves_hub, :devices, :invalid_auth]])
      headers = Map.new(Utils.nh1_key_secret_headers(auth, Ecto.UUID.generate()))

      for {headers, reason} <- [
            {Map.delete(headers, "x-nh-alg"), {:missing_header, "x-nh-alg"}},
            {Map.delete(headers, "x-nh-key"), {:missing_header, "x-nh-key"}},
            {Map.delete(headers, "x-nh-time"), {:missing_header, "x-nh-time"}},
            {Map.delete(headers, "x-nh-signature"), {:missing_header, "x-nh-signature"}},
            {Map.put(headers, "x-nh-alg", "NH2-HMAC-sha256-1000-32"), :unsupported_algorithm},
            {Map.put(headers, "x-nh-alg", "NH1-HMAC-md5-1000-32"), :unsupported_algorithm},
            {Map.put(headers, "x-nh-alg", "NH1-HMAC-sha256-many-32"), :unsupported_algorithm},
            {Map.put(headers, "x-nh-time", "yesterday"), :invalid_time_header},
            {Map.put(headers, "x-nh-key", "nhp_unknown"), :key_not_found},
            {Map.put(headers, "x-nh-key", "nhd_unknown"), :key_not_found},
            {Map.put(headers, "x-nh-signature", "not a token"), :malformed_token},
            {Map.put(headers, "x-nh-time", "1000000"), :signature_mismatch}
          ] do
        assert {:error, :invalid_auth} = Authentication.authenticate({:shared_secret, headers})
        assert_received {[:nerves_hub, :devices, :invalid_auth], ^ref, _, %{reason: ^reason}}
      end
    end

    test "names the device that used another device's key", %{auth: auth} do
      {:ok, %{device_id: device_id}} =
        Authentication.authenticate({:shared_secret, Map.new(Utils.nh1_key_secret_headers(auth, "its-device"))})

      {:ok, device_key} = Devices.create_shared_secret_auth(Repo.get!(Device, device_id))
      ref = :telemetry_test.attach_event_handlers(self(), [[:nerves_hub, :devices, :invalid_auth]])
      headers = Map.new(Utils.nh1_key_secret_headers(device_key, "another-device"))

      assert {:error, :invalid_auth} = Authentication.authenticate({:shared_secret, headers})

      assert_received {[:nerves_hub, :devices, :invalid_auth], ^ref, _,
                       %{reason: :bad_identifier, identifier: "another-device"}}
    end

    test "admits a key derivation up to the limits", %{auth: auth} do
      identifier = Ecto.UUID.generate()

      headers =
        Utils.nh1_key_secret_headers(auth, identifier,
          key_digest: :sha512,
          key_iterations: 10_000,
          key_length: 64
        )

      assert {:ok, %{device_identifier: ^identifier}} =
               Authentication.authenticate({:shared_secret, Map.new(headers)})
    end

    # A shared secret sits in firmware, and anyone who can create a product can
    # mint one, so a valid signature doesn't make the payload trustworthy. The
    # helper signs whatever term it is given, as an attacker holding a secret
    # can.
    test "refuses a correctly signed identifier that isn't a string, and creates no device", %{auth: auth} do
      ref = :telemetry_test.attach_event_handlers(self(), [[:nerves_hub, :devices, :invalid_auth]])
      devices = Repo.aggregate(Device, :count)

      for identifier <- [
            %URI{host: "example.com"},
            %{identifier: "a-device"},
            {"a-device", "another"},
            ["a-device"],
            ~c"a-device",
            :a_device,
            nil,
            42,
            ""
          ] do
        headers = Map.new(Utils.nh1_key_secret_headers(auth, identifier))

        assert {:error, :invalid_auth} = Authentication.authenticate({:shared_secret, headers})
        assert_received {[:nerves_hub, :devices, :invalid_auth], ^ref, _, %{reason: :invalid_payload}}
      end

      assert Repo.aggregate(Device, :count) == devices
    end

    # The key is derived before the signature is checked, so these carry a
    # real key and a signature that can't match, as an attacker's would. The
    # reason shows they were turned away before any derivation started.
    test "refuses more key derivation than the limits allow, before deriving it", %{auth: auth} do
      headers = Map.new(Utils.nh1_key_secret_headers(auth, Ecto.UUID.generate()))
      ref = :telemetry_test.attach_event_handlers(self(), [[:nerves_hub, :devices, :invalid_auth]])

      for {iterations, key_length} <- [{10_001, 32}, {1000, 65}, {0, 32}, {1000, 0}] do
        headers = Map.put(headers, "x-nh-alg", "NH1-HMAC-sha256-#{iterations}-#{key_length}")

        assert {:error, :invalid_auth} = Authentication.authenticate({:shared_secret, headers})

        assert_received {[:nerves_hub, :devices, :invalid_auth], ^ref, _, %{reason: :key_derivation_out_of_range}}
      end
    end
  end

  # What's recorded here becomes a notification once it has gone on for long
  # enough, which NervesHub.Devices.ConnectionRefusalsTest covers.
  describe "authenticate/1 recording a shared secret it refused" do
    setup %{auth: auth, org: org, user: user, tmp_dir: tmp_dir} do
      product = Repo.get!(Products.Product, auth.product_id)
      org_key = Fixtures.org_key_fixture(org, user, tmp_dir)
      firmware = Fixtures.firmware_fixture(org_key, product, %{dir: tmp_dir})
      device = Fixtures.device_fixture(org, product, firmware)
      {:ok, device_auth} = Devices.create_shared_secret_auth(device)

      %{product: product, device: device, device_auth: device_auth}
    end

    @describetag :tmp_dir

    defp refuse(auth, identifier, opts \\ []) do
      headers = Map.new(Utils.nh1_key_secret_headers(auth, identifier, opts))
      assert {:error, :invalid_auth} = Authentication.authenticate({:shared_secret, headers})
    end

    # What was recorded for each, once it has become a notification.
    defp recorded(auth, identifier, opts \\ []) do
      refuse(auth, identifier, opts)
      assert [refusal] = Repo.all(ConnectionRefusal)
      Repo.update_all(ConnectionRefusal, set: [first_refused_at: DateTime.add(DateTime.utc_now(:second), -10, :minute)])

      # Past the limit of one a minute, which goes by what was refused.
      Mimic.stub(RateLimit, :hit, fn _key, _rate, _capacity, _cost -> {:allow, 1} end)
      refuse(auth, identifier, opts)

      assert [notification] = Repo.all(Notification)
      assert notification.kind == refusal.kind
      assert notification.product_id == refusal.product_id
      {refusal, notification}
    end

    test "for a clock that's behind, or too far ahead", %{auth: auth, product: product} do
      now = System.system_time(:second)

      {refusal, notification} = recorded(auth, "sp-1", signed_at: now - 420)

      assert %{kind: :wrong_device_clock, subject: "sp-1", identifier: "sp-1"} = refusal
      assert refusal.product_id == product.id
      assert notification.message =~ "its clock is about 7 minutes behind"

      refuse(auth, "sp-1", signed_at: now + 4 * 3600)
      assert Repo.one!(Notification).message =~ "its clock is about 4 hours ahead"
    end

    test "for a product key that was deactivated, by device when the product has it", %{
      auth: auth,
      product: product,
      device: device
    } do
      {:ok, _} = Products.deactivate_shared_secret_auth(product, auth.id)

      {refusal, notification} = recorded(auth, device.identifier)

      assert %{kind: :deactivated_shared_secret, subject: subject, identifier: identifier} = refusal
      assert {subject, identifier} == {device.identifier, device.identifier}
      assert notification.message =~ "The device '#{device.identifier}' still uses the shared secret"
      assert notification.message =~ String.slice(auth.key, 0, 12)
      refute notification.message =~ auth.key
    end

    test "for a deactivated product key, once for all the devices the product doesn't have, naming none", %{
      auth: auth,
      product: product
    } do
      {:ok, _} = Products.deactivate_shared_secret_auth(product, auth.id)

      {refusal, notification} = recorded(auth, "made-up-1")
      refuse(auth, "made-up-2", signed_at: System.system_time(:second) - 86_400)

      assert %{kind: :deactivated_secret_unregistered_device, subject: subject, identifier: nil} = refusal
      assert subject == auth.key
      assert Repo.aggregate(ConnectionRefusal, :count) == 1

      # None of the names it was used under can be believed.
      assert %{message: message, metadata: metadata} = Repo.reload!(notification)
      refute message =~ "made-up"
      refute Map.has_key?(metadata, "identifier")
    end

    test "for a device's own key that was deactivated", %{device: device, device_auth: device_auth, user: user} do
      {:ok, _} = Devices.deactivate_shared_secret_auth(device, device_auth.key, user)

      assert {%{kind: :deactivated_shared_secret, subject: subject}, _} = recorded(device_auth, device.identifier)
      assert subject == device.identifier
    end

    test "for a device's own key that was deactivated, naming no device the product doesn't have", %{
      device: device,
      device_auth: device_auth,
      user: user
    } do
      {:ok, _} = Devices.deactivate_shared_secret_auth(device, device_auth.key, user)

      {refusal, notification} = recorded(device_auth, "made-up-1")
      refuse(device_auth, "made-up-2", signed_at: System.system_time(:second) - 86_400)

      assert %{kind: :deactivated_secret_unregistered_device, subject: subject, identifier: nil} = refusal
      assert subject == device_auth.key
      assert Repo.aggregate(ConnectionRefusal, :count) == 1

      # The key's own device is the only name its holder didn't choose.
      assert %{message: message, metadata: metadata} = Repo.reload!(notification)
      assert message =~ "of the device '#{device.identifier}'"
      refute message =~ "made-up"
      refute inspect(metadata) =~ "made-up"
    end

    test "for the wrong secret, naming the device only when the key is its own", %{
      auth: auth,
      device: device,
      device_auth: device_auth
    } do
      refuse(%{auth | secret: "wrong"}, "sp-1")

      assert %{kind: :wrong_shared_secret, subject: subject, identifier: nil} = Repo.one!(ConnectionRefusal)
      assert subject == auth.key

      Repo.delete_all(ConnectionRefusal)
      {refusal, notification} = recorded(%{device_auth | secret: "wrong"}, "sp-1")

      assert refusal.identifier == device.identifier
      assert notification.message =~ "The device '#{device.identifier}' uses the shared secret key"
    end

    test "for a device using another's key, whenever it was signed", %{device: device, device_auth: device_auth} do
      {refusal, notification} = recorded(device_auth, "sp-1", signed_at: System.system_time(:second) - 420)

      assert %{kind: :device_key_reused, subject: owner, identifier: "sp-1"} = refusal
      assert owner == device.identifier
      assert notification.message =~ "The device 'sp-1' uses a shared secret that belongs to the device '#{owner}'"

      # However many names it's used under.
      refuse(device_auth, "sp-2")
      assert Repo.aggregate(ConnectionRefusal, :count) == 1
    end

    test "records nothing it can't tie to a product, or that its members can't put right", %{
      auth: auth,
      product: product,
      device: device,
      device_auth: device_auth
    } do
      refuse(%{key: "nhp_unknown", secret: auth.secret}, "sp-1")
      refuse(auth, "sp-1", key_iterations: 10_001)

      {:ok, _} = Products.deactivate_shared_secret_auth(product, auth.id)
      refuse(%{auth | secret: "wrong"}, "sp-1")

      {:ok, _} = Products.delete_product(product)
      refuse(device_auth, device.identifier, signed_at: System.system_time(:second) - 420)

      refute Repo.exists?(ConnectionRefusal)
    end

    test "as history for every attempt, under the device's name and never a made-up one", %{
      auth: auth,
      product: product,
      device: device,
      device_auth: device_auth
    } do
      behind = System.system_time(:second) - 420
      for _ <- 1..3, do: refuse(auth, "sp-1", signed_at: behind)
      refuse(%{device_auth | secret: "wrong"}, "made-up")

      {:ok, _} = Products.deactivate_shared_secret_auth(product, auth.id)
      refuse(auth, device.identifier)
      refuse(auth, "made-up")

      :ok = Buffer.flush(DeviceConnectionRefusalHistory)

      assert DeviceConnectionRefusalHistory
             |> where(product_id: ^product.id)
             |> order_by(asc: :timestamp)
             |> select([r], {r.kind, r.identifier})
             |> AnalyticsRepo.all() ==
               List.duplicate({"wrong_device_clock", "sp-1"}, 3) ++
                 [{"wrong_shared_secret", device.identifier}, {"deactivated_shared_secret", device.identifier}]
    end

    test "nothing for a device it admits, which clears the rest by connecting", %{auth: auth} do
      refuse(auth, "sp-1", signed_at: System.system_time(:second) - 420)
      assert Repo.exists?(ConnectionRefusal)

      headers = Map.new(Utils.nh1_key_secret_headers(auth, "sp-1"))
      assert {:ok, device_info} = Authentication.authenticate({:shared_secret, headers})
      assert {:ok, _} = DeviceLink.connect(device_info)

      refute Repo.exists?(ConnectionRefusal)
    end
  end
end
