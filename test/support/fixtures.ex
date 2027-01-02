defmodule NervesHub.Fixtures do
  @moduledoc false

  alias NervesHub.Accounts
  alias NervesHub.Accounts.Org
  alias NervesHub.Accounts.OrgKey
  alias NervesHub.Accounts.TwoFactor
  alias NervesHub.Analytics.Buffer
  alias NervesHub.AnalyticsRepo
  alias NervesHub.Archives
  alias NervesHub.AuditLogs.AuditLog
  alias NervesHub.Certificate
  alias NervesHub.ComponentArtifacts
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices
  alias NervesHub.Devices.CACertificates
  alias NervesHub.Devices.Certificates
  alias NervesHub.Devices.Components
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Devices.DeviceConnectionHistory
  alias NervesHub.Devices.DeviceConnectionRefusalHistory
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Devices.DeviceHealthHistory
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.NetworkIdentity
  alias NervesHub.Firmwares
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.Integrations.Slack
  alias NervesHub.ManagedDeployments
  alias NervesHub.Products
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.Scripts
  alias NervesHub.Support
  alias NervesHub.Support.EspIdf
  alias NervesHub.Support.Fwup
  alias Ueberauth.Auth.Credentials
  alias Ueberauth.Auth.Extra
  alias Ueberauth.Auth.Info
  alias Ueberauth.Strategy.Google
  alias X509.Certificate.Extension
  alias X509.Certificate.Template
  alias X509.Certificate.Validity

  require Ecto.Query

  @uploader Application.compile_env(:nerves_hub, :firmware_upload)

  @device_params %{tags: ["beta", "beta-edge"], extensions: %{health: true, geo: true}}

  defdelegate reload(record), to: Repo

  def path(), do: Path.expand("../fixtures", __DIR__)

  def user_params() do
    %{
      email: "email-#{counter()}@smiths.com",
      name: "User #{counter_in_alpha()}",
      password: "test_password"
    }
  end

  def org_params() do
    %{
      name: "SnootBoops-#{counter()}"
    }
  end

  def product_params() do
    %{
      name: "auto_booper_#{counter()}",
      extensions: %{health: true, geo: true, logging: true},
      # Fixtures model existing/permissive products; many tests create several
      # firmwares sharing a version. Enforcement is covered by explicit tests
      # that set this to true.
      require_unique_firmware_version: false
    }
  end

  def deployment_group_params() do
    %{
      name: "Update the Boops - #{counter()}",
      conditions: %{
        "version" => "<= 1.0.0",
        "tags" => ["beta", "beta-edge"]
      },
      is_active: false,
      delta_updatable: false
    }
  end

  def firmware_params(org_id, filepath) do
    %{
      architecture: "arm",
      author: "test_author",
      description: "test_description",
      platform: "rpi0",
      version: "1.0.0",
      vcs_identifier: "test_vcs_identifier",
      misc: "test_misc",
      upload_metadata: @uploader.metadata(org_id, filepath)
    }
  end

  def firmware_transfer_params(org_id, firmware_uuid) do
    %{
      org_id: org_id,
      firmware_uuid: firmware_uuid,
      remote_ip: "192.0.2.3",
      bytes_sent: 300_000,
      bytes_total: 32_184_752,
      timestamp: DateTime.utc_now()
    }
  end

  def org_fixture(user, params \\ %{}) do
    params = Enum.into(params, org_params())

    {:ok, org} = Accounts.create_org(user, params)

    org
  end

  def org_role_fixture(%Accounts.Org{} = org, params \\ %{}) do
    params = Enum.into(params, %{name: "Role #{counter()}", permissions: []})

    {:ok, role} = Accounts.OrgRoles.create_org_role(org, params)

    role
  end

  def org_key_fixture(%Accounts.Org{} = org, %Accounts.User{} = user, dir \\ System.tmp_dir()) do
    fwup_key_name = "org_key-#{counter()}"

    Fwup.gen_key_pair(fwup_key_name, dir)
    key = Fwup.get_public_key(fwup_key_name, dir)

    {:ok, org_key} = Accounts.create_org_key(org, user, %{key: key, name: fwup_key_name})

    org_key
  end

  # Like org_key_fixture/3 but skips the fwup key-generation subprocess — the
  # key pair already exists on disk under `dir` with the given name. Used when
  # caching key generation across tests (e.g. setup_all in BrowserCase).
  # Each call is for a fresh org, so reusing the same key_name is safe.
  def org_key_fixture_from_existing(%Accounts.Org{} = org, %Accounts.User{} = user, key_name, dir) do
    key = Fwup.get_public_key(key_name, dir)

    {:ok, org_key} = Accounts.create_org_key(org, user, %{key: key, name: key_name})

    org_key
  end

  @doc """
  Register the public key that `Support.EspIdf.signed_image/1` signs with.

  ESP-IDF images must be signed, so an org uploading one needs this the way it
  needs an fwup key for a `.fw`.
  """
  def esp_idf_key_fixture(%Accounts.Org{} = org, %Accounts.User{} = user) do
    params = %{
      name: "esp-idf-key-#{counter()}",
      key: EspIdf.signing_public_key(),
      scheme: :secure_boot_v2_rsa
    }

    {:ok, org_key} = Accounts.create_org_key(org, user, params)

    org_key
  end

  def ca_certificate_fixture(%Accounts.Org{} = org, opts \\ []) do
    opts = Keyword.merge([template: :root_ca], opts)
    ca_key = X509.PrivateKey.new_ec(:secp256r1)
    ca = X509.Certificate.self_signed(ca_key, "CN=#{org.name}", opts)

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

    {:ok, db_cert} = CACertificates.create_ca_certificate(org, params)
    %{cert: ca, key: ca_key, db_cert: db_cert}
  end

  @doc """
  An organization connected to a Slack workspace, without going through
  Slack's OAuth flow. Workspaces are shared by team id, as in
  `NervesHub.Integrations.Slack.connect/3`.
  """
  def slack_connection_fixture(org, user, params \\ %{}) do
    params =
      Map.merge(
        %{
          team_id: "T#{counter()}",
          team_name: "Acme Fleet",
          app_id: "A0KRD7HC3",
          bot_user_id: "U0KRQLJ9H",
          bot_token: "xoxb-test-bot-token",
          scopes: Slack.scopes()
        },
        Map.new(params)
      )

    workspace =
      %Slack.Workspace{}
      |> Slack.Workspace.changeset(params)
      |> Repo.insert!(on_conflict: {:replace, [:team_name]}, conflict_target: :team_id, returning: true)

    org
    |> Slack.Connection.create_changeset(workspace, user)
    |> Repo.insert!()
    |> Repo.preload([:workspace, :connected_by])
  end

  def user_fixture(params \\ %{}) do
    {:ok, user} =
      params
      |> Enum.into(user_params())
      |> Accounts.create_user()

    {:ok, user} = Accounts.confirm_user(user, proves_email: true)

    user
  end

  @doc """
  A user linked to a Google account, with `user_fixture/1`'s password unless
  `password: false`. `:google_id` names the Google account, which is otherwise
  made up from the user's id.
  """
  def google_user_fixture(opts \\ []) do
    user = user_fixture()
    changes = [google_id: Keyword.get(opts, :google_id, "google-#{user.id}")]
    changes = if Keyword.get(opts, :password, true), do: changes, else: [{:password_hash, nil} | changes]

    user |> Ecto.Changeset.change(changes) |> Repo.update!()
  end

  @doc """
  Turns two-factor authentication on for `user`. Returns the TOTP secret, the
  recovery codes and the code that turned it on.

  Turning it on uses up the current period's code, so sign in with
  `next_totp_code/1`.
  """
  def two_factor_fixture(user) do
    secret = TwoFactor.new_secret()
    enable_code = NimbleTOTP.verification_code(secret)
    {:ok, codes} = TwoFactor.enable(user, secret, enable_code)

    %{secret: secret, recovery_codes: codes, enable_code: enable_code}
  end

  @doc """
  The code for the period after this one, which is accepted for clock drift
  and hasn't been used yet.
  """
  def next_totp_code(secret) do
    NimbleTOTP.verification_code(secret, time: System.os_time(:second) + 30)
  end

  @doc """
  A product that accepts ESP-IDF images as well as fwup archives.

  Products only take fwup by default, so anything uploading a `.bin` needs this
  rather than `product_fixture/3`.
  """
  def esp_idf_product_fixture(user, org, params \\ %{}) do
    params
    |> Enum.into(%{allowed_update_tools: ["fwup", "esp-idf"]})
    |> then(&product_fixture(user, org, &1))
  end

  @doc """
  A product that accepts AtomVM packbeam archives.

  Products only take fwup by default, so anything uploading an `.avm` needs this
  rather than `product_fixture/3`.
  """
  def atomvm_product_fixture(user, org, params \\ %{}) do
    params
    |> Enum.into(%{
      allowed_update_tools: ["fwup", "atomvm"],
      # Signing is covered by its own tests. Everything else that uploads a
      # packbeam would otherwise have to carry a keypair to say nothing about
      # signing.
      allow_unsigned_atomvm_firmware: true
    })
    |> then(&product_fixture(user, org, &1))
  end

  def product_fixture(_user, _org, params \\ %{})

  def product_fixture(%Accounts.User{}, %Accounts.Org{} = org, params) do
    params = Enum.into(params, product_params())

    {:ok, product} = Products.create_product(org, params)
    product
  end

  def api_key_fixture(%Products.Product{} = product, %Accounts.User{} = user, params \\ %{}) do
    params = Enum.into(params, %{"name" => "api-key-#{counter()}", "role" => "manage"})
    {:ok, api_key, _token} = Products.ApiKeys.create(product, user, params)
    api_key
  end

  @spec firmware_file_fixture(OrgKey.t(), Product.t()) :: String.t()
  def firmware_file_fixture(%Accounts.OrgKey{} = org_key, %Products.Product{} = product, params \\ %{}) do
    {:ok, filepath} =
      Fwup.create_signed_firmware(
        org_key.name,
        "unsigned-#{counter()}",
        "signed-#{counter()}",
        %{product: product.name} |> Enum.into(params)
      )

    filepath
  end

  def firmware_fixture(%Accounts.OrgKey{org_id: org_id} = org_key, %Products.Product{} = product, params \\ %{}) do
    dir = Map.get(params, :dir, System.tmp_dir())
    org = Repo.get!(Org, org_id)
    filepath = firmware_file_fixture(org_key, product, Map.put(params, :dir, dir))
    {:ok, firmware} = Firmwares.create_firmware(org, filepath)
    firmware
  end

  # Like firmware_fixture/3 but accepts a pre-built .fw filepath, skipping the
  # fwup subprocess calls. Used when caching firmware generation across tests.
  def firmware_fixture_from_file(%Accounts.Org{} = org, fw_path) do
    {:ok, firmware} = Firmwares.create_firmware(org, fw_path)
    firmware
  end

  # The row a firmware leaves behind when it is deleted and the same build is
  # uploaded again: same uuid, same product, marked deleted. Only live firmware
  # is held to one row per uuid, so the two sit side by side.
  def deleted_firmware_twin_fixture(%Firmwares.Firmware{} = firmware) do
    fields = Firmwares.Firmware.__schema__(:fields) -- [:id]

    Firmwares.Firmware
    |> struct(Map.take(firmware, fields))
    |> Map.put(:deleted_at, DateTime.utc_now(:second))
    |> Repo.insert!()
  end

  def firmware_delta_fixture(
        %Firmwares.Firmware{id: source_id, uuid: source_uuid},
        %Firmwares.Firmware{id: target_id, org_id: org_id, uuid: target_uuid},
        params \\ %{}
      ) do
    delta_metadata = %{
      "size" => 5,
      "source_size" => 7,
      "target_size" => 10
    }

    {:ok, firmware_delta} =
      %{
        source_id: source_id,
        target_id: target_id,
        status: :completed,
        tool_metadata: %{"delta_fwup_version" => "1.13.0"},
        tool: "fwup",
        size: 500,
        source_size: 700,
        target_size: 1000,
        upload_metadata: Map.merge(delta_metadata, @uploader.delta_metadata(org_id, source_uuid, target_uuid))
      }
      |> Map.merge(params)
      |> Firmwares.insert_firmware_delta()

    firmware_delta
  end

  def firmware_transfer_fixture(org_id, firmware_uuid, params \\ %{}) do
    params =
      firmware_transfer_params(org_id, firmware_uuid)
      |> Map.merge(params)

    Firmwares.create_firmware_transfer(params)
  end

  def archive_file_fixture(%Accounts.OrgKey{} = org_key, %Products.Product{} = product, params \\ %{}) do
    {:ok, filepath} =
      Support.Archives.create_signed_archive(
        org_key.name,
        "unsigned-#{counter()}",
        "signed-#{counter()}",
        %{product: product.name} |> Enum.into(params)
      )

    filepath
  end

  def archive_fixture(%Accounts.OrgKey{} = org_key, %Products.Product{} = product, params \\ %{}) do
    filepath = archive_file_fixture(org_key, product, params)
    {:ok, archive} = Archives.create(product, filepath)
    archive
  end

  @doc """
  Reports `components` from `device`, as its `components` snapshot would.
  """
  def device_components_fixture(device, components) do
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

  @doc """
  Uploads a plain file as a component artifact for `model`, which some device
  in `product` must report. `params` give the `"key"` (`"firmware"` by
  default), `"version"` and `"label"`.
  """
  def component_artifact_fixture(%Product{} = product, user, model, params) do
    params = Map.merge(%{"key" => "firmware"}, params)
    path = Support.ComponentArtifactFiles.write!("artifact.bin", "#{model.model} #{params["version"]}")
    {:ok, info} = ComponentArtifacts.inspect_file(path, "artifact.bin")
    {:ok, artifact} = ComponentArtifacts.create(product, user, model, info, path, params)
    artifact
  end

  def deployment_group_fixture(%Firmwares.Firmware{} = firmware, params \\ %{}) do
    {is_active, params} = Map.pop(params, :is_active, false)
    user = Map.get_lazy(params, :user, &user_fixture/0)

    {:ok, deployment_group} =
      params
      |> Enum.into(deployment_group_params())
      |> ManagedDeployments.create_deployment_group(
        %Product{id: firmware.product_id, org_id: firmware.org_id},
        firmware,
        user
      )

    {:ok, deployment_group} =
      ManagedDeployments.update_deployment_group(
        deployment_group,
        %{is_active: is_active},
        user
      )

    deployment_group
  end

  def device_fixture(
        %Accounts.Org{} = org,
        %Products.Product{} = product,
        %Firmwares.Firmware{} = firmware,
        params \\ %{}
      ) do
    {:ok, metadata} = Firmwares.metadata_from_firmware(firmware)
    {fwup_version, params} = Map.pop(params, :fwup_version, "1.0.0")
    # The platform the device reports, when it isn't the firmware's.
    {platform, params} = Map.pop(params, :platform, metadata.platform)

    # Fixtures set state a user can't, such as the firmware a device reports or
    # its deployment group, so this goes through the general changeset rather
    # than `Devices.create_device/2`. The grant is the product's, as it would be.
    product = Repo.reload!(product)

    %{
      org_id: org.id,
      product_id: product.id,
      managed_updates_allowed: product.default_managed_updates_allowed,
      firmware_metadata: Map.merge(metadata, %{fwup_version: fwup_version, platform: platform}),
      identifier: "device-#{counter()}"
    }
    |> Map.merge(params)
    |> Enum.into(@device_params)
    |> then(&Devices.Device.changeset(%Devices.Device{}, &1))
    |> Repo.insert!()
    |> Repo.preload(:product)
  end

  @doc """
  Raise `alarms` (`%{name => description}`) on the device, as a health report
  would.

  Goes through `NervesHub.Devices.Alarms.sync/3` rather than inserting rows, so
  a fixture exercises the same diff the report path does — passing `%{}`
  resolves whatever the device had raised.
  """
  def device_alarms_fixture(%Devices.Device{} = device, alarms) do
    :ok =
      Devices.Alarms.sync(
        %DeviceInfo{
          device_id: device.id,
          product_id: device.product_id,
          org_id: device.org_id
        },
        alarms
      )

    device
  end

  def device_certificate_pem() do
    path()
    |> Path.join("ssl/device-1234-cert.pem")
    |> File.read!()
  end

  def device_certificate_authority_file() do
    path()
    |> Path.join("ssl/device-root-ca.pem")
  end

  def device_certificate_authority_key_file() do
    path()
    |> Path.join("ssl/device-root-ca-key.pem")
  end

  def generate_certificate_authority_csr(ca_file, ca_key_file, code, dir) do
    verification_cert_key = Path.expand("verification-cert.key", dir)
    verification_cert_csr = Path.expand("verification-cert.csr", dir)
    verification_cert_crt = Path.expand("verification-cert.crt", dir)
    openssl(~w(genrsa -out #{verification_cert_key} 2048), dir)

    openssl(
      ~w(req -new -key #{verification_cert_key} -out #{verification_cert_csr} -subj /CN=certificate-verification -addext subjectAltName=URI:urn:nerveshub:verify:#{code}),
      dir
    )

    openssl(
      ~w(x509 -req -in #{verification_cert_csr} -CA #{ca_file} -CAkey #{ca_key_file} -CAcreateserial -out #{verification_cert_crt} -days 500 -sha256 -copy_extensions copy),
      dir
    )

    %{
      verification_cert_key: verification_cert_key,
      verification_cert_csr: verification_cert_csr,
      verification_cert_crt: verification_cert_crt
    }
  end

  defp openssl(args, dir) do
    {_, 0} = System.cmd("openssl", args, cd: dir, stderr_to_stdout: true, env: [])
    :ok
  end

  def bad_device_certificate_authority_file() do
    path()
    |> Path.join("ssl/device-root-ca-key.pem")
  end

  def device_certificate_fixture(_, _ \\ nil)

  def device_certificate_fixture(%Devices.Device{} = device, nil) do
    cert = device_certificate_pem() |> X509.Certificate.from_pem!()
    device_certificate_fixture(device, cert)
  end

  def device_certificate_fixture(%Devices.Device{} = device, {:ECPrivateKey, _, _, _, _, _} = key) do
    csr = X509.CSR.new(key, "/O=tester/CN=#{device.identifier}")

    signer_cert_pem = File.read!(device_certificate_authority_file())
    signer_key_pem = File.read!(device_certificate_authority_key_file())
    {:ok, signer_cert} = X509.Certificate.from_pem(signer_cert_pem)
    {:ok, signer_key} = X509.PrivateKey.from_pem(signer_key_pem)

    subject_rdn = X509.CSR.subject(csr) |> X509.RDNSequence.to_string()
    public_key = X509.CSR.public_key(csr)

    now = DateTime.utc_now()

    not_before =
      now
      |> DateTime.to_unix()
      |> Kernel.-(12 * 60 * 60)
      |> DateTime.from_unix!()

    not_after = Map.put(now, :year, now.year + 30)

    cert =
      X509.Certificate.new(public_key, subject_rdn, signer_cert, signer_key,
        template:
          Template.new(%Template{
            serial: {:random, 20},
            validity: Validity.new(not_before, not_after),
            hash: :sha256,
            extensions: [
              basic_constraints: Extension.basic_constraints(false),
              key_usage: Extension.key_usage([:digitalSignature, :keyEncipherment]),
              ext_key_usage: Extension.ext_key_usage([:clientAuth]),
              subject_key_identifier: true,
              authority_key_identifier: true
            ]
          })
      )

    device_certificate_fixture(device, cert)
  end

  def device_certificate_fixture(%Devices.Device{} = device, cert) do
    serial = Certificate.get_serial_number(cert)
    {not_before, not_after} = Certificate.get_validity(cert)
    aki = Certificate.get_aki(cert)
    ski = Certificate.get_ski(cert)
    der = Certificate.to_der(cert)

    params = %{
      serial: serial,
      aki: aki,
      ski: ski,
      not_before: not_before,
      not_after: not_after,
      der: der
    }

    {:ok, device_cert} = Certificates.create_device_certificate(device, params)
    %{db_cert: device_cert, cert: cert}
  end

  @doc """
  A device certificate signed by the CA built by `ca_certificate_fixture/2`, so
  the certificate's AKI is the CA's SKI - the way the two are tied together.
  """
  def device_certificate_fixture_for_ca(%Devices.Device{} = device, %{cert: ca_cert, key: ca_key}) do
    otp_cert =
      X509.PrivateKey.new_ec(:secp256r1)
      |> X509.PublicKey.derive()
      |> X509.Certificate.new("/CN=#{device.identifier}", ca_cert, ca_key)

    device_certificate_fixture(device, otp_cert)
  end

  @doc """
  A self-signed device certificate and its key, shaped like the ones
  `nh device certificates generate --self-signed` makes: a P-256 key, the
  identifier as the common name, a client certificate that is not a CA, and an
  AKI equal to its SKI. Nothing is stored; `device_certificate_fixture/2`
  uploads it.

  Pass `validity:` (an `X509.Certificate.Validity`) to make one that has
  expired or is not yet valid.
  """
  def self_signed_device_certificate(identifier, opts \\ []) do
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.self_signed(key, "/O=tester/CN=#{identifier}",
        template: %Template{
          serial: {:random, 16},
          validity: Keyword.get_lazy(opts, :validity, fn -> Validity.days_from_now(365, 60 * 60) end),
          hash: :sha256,
          extensions: [
            basic_constraints: Extension.basic_constraints(false),
            key_usage: Extension.key_usage([:digitalSignature]),
            ext_key_usage: Extension.ext_key_usage([:clientAuth]),
            subject_key_identifier: true,
            authority_key_identifier: true
          ]
        }
      )

    %{cert: cert, key: key}
  end

  def device_certificate_fixture_without_der(%Devices.Device{} = device, cert) do
    fixture = device_certificate_fixture(device, cert)

    {:ok, db_cert} =
      fixture.db_cert
      |> Ecto.Changeset.change(%{der: nil, fingerprint: nil, public_key_fingerprint: nil})
      |> Repo.update()

    %{fixture | db_cert: db_cert}
  end

  def inflight_update(device, %Firmwares.Firmware{} = firmware) do
    DeviceUpdateAttempt.manual_requested_changeset(device.id, firmware)
    |> Repo.insert()
  end

  def inflight_update(device, %ManagedDeployments.DeploymentGroup{} = deployment_group) do
    DeviceUpdateAttempt.deployment_requested_changeset(deployment_group, device.id, false)
    |> Repo.insert()
  end

  @doc """
  An update attempt of `device`'s that ended with `outcome` at `ended_at`.

  It counts against the device's failure limits when `outcome` is in
  `DeviceUpdateAttempt.failures/0`.
  """
  def ended_update_attempt(device, outcome \\ :failed, ended_at \\ DateTime.utc_now()) do
    Repo.insert!(%DeviceUpdateAttempt{
      device_id: device.id,
      product_id: device.product_id,
      status: outcome,
      ended_at: DateTime.truncate(ended_at, :second)
    })
  end

  @doc """
  An update attempt of `device`'s that ended with `outcome`, with what the
  update history reads.

  ## Options

    * `:ended_at` - when it ended, now by default.
    * `:started_at` - when the update was sent, `:ended_at` by default, which
      leaves it without a duration.
    * `:firmware` - the firmware it was moving the device to.
    * `:deployment_group` - the deployment group that sent it.
    * `:source_firmware_uuid` - the firmware the device was running.
    * `:reason` - what the device said.
    * `:health_status_before` - the device's health status when it was sent.
  """
  def update_attempt(device, outcome, opts \\ []) do
    ended_at = opts |> Keyword.get_lazy(:ended_at, &DateTime.utc_now/0) |> DateTime.truncate(:second)
    started_at = opts |> Keyword.get(:started_at, ended_at) |> DateTime.to_naive() |> NaiveDateTime.truncate(:second)
    firmware = opts[:firmware]

    Repo.insert!(%DeviceUpdateAttempt{
      device_id: device.id,
      product_id: device.product_id,
      deployment_id: opts[:deployment_group] && opts[:deployment_group].id,
      firmware_id: firmware && firmware.id,
      firmware_uuid: firmware && firmware.uuid,
      source_firmware_uuid: opts[:source_firmware_uuid],
      reason: opts[:reason],
      health_status_before: opts[:health_status_before],
      status: outcome,
      ended_at: ended_at,
      inserted_at: started_at,
      updated_at: DateTime.to_naive(ended_at)
    })
  end

  @doc """
  `count` failed update attempts of `device`'s, all ended at `ended_at`.
  """
  def failed_update_attempts(device, count, ended_at \\ DateTime.utc_now()) do
    for _ <- 1..count//1, do: ended_update_attempt(device, :failed, ended_at)
  end

  def add_audit_logs(device_id, org_id, days_to_add) do
    now = NaiveDateTime.utc_now()

    Enum.map(0..(days_to_add - 1), fn days ->
      inserted_at = NaiveDateTime.shift(now, day: -days)

      AuditLog.build(
        %Devices.Device{id: device_id},
        %Devices.Device{id: device_id, org_id: org_id},
        "Updating"
      )
      |> AuditLog.changeset()
      |> Repo.insert!()
      |> Ecto.Changeset.change(%{inserted_at: inserted_at})
      |> Repo.update!()
    end)
  end

  def standard_fixture(dir \\ System.tmp_dir()) do
    user_name = "Jeff"
    user = user_fixture(%{name: user_name})
    org = org_fixture(user, %{name: user_name})
    product = product_fixture(user, org, %{name: "Hop"})
    org_key = org_key_fixture(org, user, dir)
    firmware = firmware_fixture(org_key, product, %{dir: dir})
    deployment_group = deployment_group_fixture(firmware, %{user: user})
    device = device_fixture(org, product, firmware)
    %{db_cert: device_certificate} = device_certificate_fixture(device)

    %{
      org: org,
      device: device,
      device_certificate: device_certificate,
      org_key: org_key,
      user: user,
      firmware: firmware,
      deployment_group: deployment_group,
      product: product
    }
  end

  def device_connection_fixture(%Devices.Device{} = device, params \\ %{}) do
    now = DateTime.utc_now()

    %DeviceConnection{}
    |> Ecto.Changeset.change(
      Map.merge(
        %{
          device_id: device.id,
          established_at: now,
          last_seen_at: now,
          status: :connected
        },
        params
      )
    )
    |> Repo.insert!()
  end

  @doc """
  Each `{device, status, at}` in the health history in ClickHouse, written
  through the analytics buffer as health evaluation writes it. Waits until
  ClickHouse returns them all, so the product's history must start empty.
  """
  def health_history_fixture([{first, _status, _at} | _rest] = rows) do
    for {device, status, at} <- rows do
      Buffer.insert(
        DeviceHealthHistory,
        DeviceHealthHistory.changeset(%{
          timestamp: at,
          org_id: device.org_id,
          product_id: device.product_id,
          device_id: device.id,
          status: status,
          status_reasons: ""
        })
      )
    end

    :ok = Buffer.flush(DeviceHealthHistory)
    query = Ecto.Query.where(DeviceHealthHistory, product_id: ^first.product_id)
    await(fn -> AnalyticsRepo.aggregate(query, :count) == length(rows) end, 40)
  end

  defp await(written?, tries) do
    cond do
      written?.() ->
        :ok

      tries > 1 ->
        Process.sleep(50)
        await(written?, tries - 1)

      true ->
        raise "the health history wasn't readable from ClickHouse in time"
    end
  end

  @doc """
  A row in the device's connection history in ClickHouse, from `established_at`
  to `disconnected_at` (nil while it's open).

  `extra` takes `:reason`, `:network_interface` and `:ip_address`.
  """
  def connection_history_fixture(%Devices.Device{} = device, established_at, disconnected_at, extra \\ []) do
    %DeviceConnection{
      id: Ecto.UUID.generate(),
      org_id: device.org_id,
      product_id: device.product_id,
      device_id: device.id,
      established_at: established_at,
      last_seen_at: disconnected_at || established_at,
      disconnected_at: disconnected_at,
      disconnected_reason: extra[:reason],
      network_interface: extra[:network_interface],
      ip_address: extra[:ip_address]
    }
    |> DeviceConnectionHistory.from_device_connection_changeset()
    |> Ecto.Changeset.apply_changes()
    |> AnalyticsRepo.insert!()
  end

  @doc """
  Connections as the device refused at each of `times`, in ClickHouse.

  `attrs` says why: `:kind` (a clock 7 minutes behind unless given), and
  `:clock_offset_seconds`, `:key` or `:key_identifier` for what it has to say.
  """
  def refused_attempts_fixture(%Devices.Device{} = device, times, attrs \\ %{}) do
    rows =
      for at <- times do
        Map.merge(
          %{
            timestamp: at,
            product_id: device.product_id,
            identifier: device.identifier,
            kind: "wrong_device_clock",
            clock_offset_seconds: if(!attrs[:kind], do: -420),
            key: "",
            key_identifier: ""
          },
          attrs
        )
      end

    {_count, nil} = AnalyticsRepo.insert_all(DeviceConnectionRefusalHistory, rows)
    :ok
  end

  @doc """
  The device's metric history in ClickHouse: one reading of each metric `n`
  hours less five minutes before `until`, for each `n` from 1 to `hours`, on
  `firmware_uuid`.

  `values` maps each metric's key to its value, or is a function of the hour
  (1 is the latest) that returns such a map.
  """
  def hourly_metrics_fixture(%Devices.Device{} = device, firmware_uuid, until, hours, values) do
    values = if is_function(values, 1), do: values, else: fn _hour -> values end

    rows =
      for hour <- 1..hours, {key, value} <- values.(hour) do
        %{
          timestamp: until |> DateTime.add(-hour, :hour) |> DateTime.add(5, :minute),
          org_id: device.org_id,
          product_id: device.product_id,
          device_id: device.id,
          key: key,
          value: value / 1,
          firmware_uuid: firmware_uuid
        }
      end

    {_count, _} = AnalyticsRepo.insert_all(DeviceMetric, rows)
    :ok
  end

  @doc """
  The device's metric history in ClickHouse, a quarter-hour at a time: one
  reading of each metric five minutes into each of the `quarters`
  quarter-hours before `until` (which should start a quarter-hour), on
  `firmware_uuid`.

  `values` maps each metric's key to its value, or is a function of the
  quarter-hour (1 is the latest) that returns such a map.
  """
  def quarter_metrics_fixture(%Devices.Device{} = device, firmware_uuid, until, quarters, values) do
    values = if is_function(values, 1), do: values, else: fn _quarter -> values end

    rows =
      for quarter <- 1..quarters, {key, value} <- values.(quarter) do
        %{
          timestamp: until |> DateTime.add(-quarter * 15 + 5, :minute) |> Map.put(:microsecond, {0, 6}),
          org_id: device.org_id,
          product_id: device.product_id,
          device_id: device.id,
          key: key,
          value: value / 1,
          firmware_uuid: firmware_uuid
        }
      end

    rows
    |> Enum.chunk_every(10_000)
    |> Enum.each(fn chunk -> {_count, _} = AnalyticsRepo.insert_all(DeviceMetric, chunk) end)

    :ok
  end

  @doc """
  A confirmed `flapping` detection on `device`, a kind `NervesHub.Anomalies` doesn't read.

  Written straight to `device_health_detections` with SQL, so it doesn't
  depend on any schema's reading of the row. With `end_reason:` (`"dismissed"`, `"recovered"`, ...) it ended a minute
  ago, a dismissed one as expected. Returns its ID.
  """
  def other_kind_detection_fixture(%Devices.Device{} = device, opts \\ []) do
    now = NaiveDateTime.utc_now(:second)
    end_reason = opts[:end_reason]
    ended_at = if end_reason, do: NaiveDateTime.add(now, -60)
    dismissed? = end_reason == "dismissed"

    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO device_health_detections
          (org_id, product_id, device_id, kind, key, direction, detector, detector_version,
           stage, started_at, detected_at, confirmed_at, usual_low, typical, usual_high,
           latest, latest_at, peak, last_outside_at, ended_at, end_reason, feedback,
           feedback_at, inserted_at, updated_at)
        VALUES
          ($1, $2, $3, 'flapping', 'connection', 'up', 'flapping', '1',
           'confirmed', $4, $4, $4, 0, 0, 0,
           5, $4, 5, $4, $5, $6, $7,
           $8, $4, $4)
        RETURNING id
        """,
        [
          device.org_id,
          device.product_id,
          device.id,
          NaiveDateTime.add(now, -3600),
          ended_at,
          end_reason,
          if(dismissed?, do: "expected"),
          if(dismissed?, do: ended_at)
        ]
      )

    id
  end

  @doc """
  Sets the device's stored health status directly, replacing whatever it
  had, without its detections: for a test that needs a status and not what
  caused it. A device's status is otherwise worked out from its detections
  (`NervesHub.HealthDetections.Status`).

  A status other than `:unknown` counts as judged, and `status_since` moves
  only when the status does. A status and reasons that agree with the
  stored ones write nothing, and answer `{:ok, :unchanged}`.
  """
  def device_health_fixture(attrs) do
    status = attrs["status"] || attrs[:status]

    attrs
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.merge(%{"status_since" => DateTime.utc_now(), "metrics_judged" => status not in [nil, :unknown, "unknown"]})
    |> DeviceHealth.save()
    |> Repo.insert(on_conflict: replace_health_when_changed(), conflict_target: [:device_id], returning: true)
  rescue
    # `ON CONFLICT DO UPDATE ... WHERE` returns no row when nothing changed,
    # which Ecto reads as a stale entry.
    Ecto.StaleEntryError -> {:ok, :unchanged}
  end

  # `IS DISTINCT FROM`, since either side can be NULL.
  defp replace_health_when_changed() do
    Ecto.Query.from(h in DeviceHealth,
      where:
        fragment("? IS DISTINCT FROM ?", h.status, fragment("EXCLUDED.status")) or
          fragment("? IS DISTINCT FROM ?", h.status_reasons, fragment("EXCLUDED.status_reasons")),
      update: [
        set: [
          status: fragment("EXCLUDED.status"),
          status_reasons: fragment("EXCLUDED.status_reasons"),
          metrics_judged: fragment("EXCLUDED.metrics_judged"),
          status_since:
            fragment(
              "CASE WHEN ? IS DISTINCT FROM EXCLUDED.status THEN EXCLUDED.status_since ELSE ? END",
              h.status,
              h.status_since
            ),
          updated_at: fragment("EXCLUDED.updated_at")
        ]
      ]
    )
  end

  @doc """
  A flapping detection on `device`, confirmed and open unless `attrs` says
  otherwise: it started two hours ago, was confirmed ten minutes ago, and
  the device has dropped five times since it started, on Wi-Fi.
  """
  def flapping_detection_fixture(%Devices.Device{} = device, attrs \\ %{}) do
    now = DateTime.utc_now(:second)
    started_at = DateTime.add(now, -7_200)
    drops = for minutes <- [120, 110, 100, 30, 5], do: now |> DateTime.add(-minutes * 60) |> DateTime.to_unix()

    %Detection{
      org_id: device.org_id,
      product_id: device.product_id,
      device_id: device.id,
      kind: :flapping,
      key: "connection",
      direction: :up,
      detector: "flapping",
      detector_version: "1",
      stage: :confirmed,
      started_at: started_at,
      detected_at: DateTime.add(started_at, 1_200),
      confirmed_at: DateTime.add(now, -600),
      usual_low: 0.0,
      typical: 1.0,
      usual_high: 1.0,
      latest: 5.0,
      latest_at: now,
      peak: 4.0,
      last_outside_at: DateTime.add(now, -300),
      metadata: %{"drops" => drops, "interface" => "wifi"}
    }
    |> struct!(attrs)
    |> Repo.insert!()
  end

  @doc """
  A failing updates detection on `device`, confirmed and open unless
  `attrs` says otherwise: four failures in a row to firmware 2.5.0, the
  first an hour ago, confirmed at the third. Written as the detector writes
  it, but without working out the device's status.
  """
  def update_failure_detection_fixture(%Devices.Device{} = device, attrs \\ %{}) do
    now = DateTime.utc_now(:second)
    started_at = DateTime.add(now, -3_600)
    failures = for minutes <- [60, 40, 20, 5], do: [now |> DateTime.add(-minutes * 60) |> DateTime.to_unix(), "failed"]

    %Detection{
      org_id: device.org_id,
      product_id: device.product_id,
      device_id: device.id,
      kind: :update_failure,
      key: "firmware_update",
      direction: :up,
      detector: "update_failure",
      detector_version: "1",
      stage: :confirmed,
      started_at: started_at,
      detected_at: started_at,
      confirmed_at: DateTime.add(now, -1_200),
      latest: 4.0,
      latest_at: DateTime.add(now, -300),
      last_outside_at: DateTime.add(now, -300),
      metadata: %{
        "failures" => Enum.reverse(failures),
        "counts" => %{"failed" => 4, "expired" => 0, "abandoned" => 0, "reverted" => 0},
        "target" => %{"uuid" => Ecto.UUID.generate(), "version" => "2.5.0"},
        "how" => "failed"
      }
    }
    |> struct!(attrs)
    |> Repo.insert!()
  end

  def network_identity_fixture(%Devices.Device{} = device, params \\ %{}) do
    %NetworkIdentity{}
    |> NetworkIdentity.changeset(
      Map.merge(
        %{
          # Identities name an organisation of their own; for a device-owned one
          # it must agree with the device, which is what Devices.move/3 keeps true.
          org_id: device.org_id,
          device_id: device.id,
          service: :iroh,
          instance: NetworkIdentity.default_instance(),
          identifier: "endpoint-#{counter()}",
          details: %{},
          source: :device_reported,
          last_reported_at: DateTime.truncate(DateTime.utc_now(), :second)
        },
        params
      )
    )
    |> Repo.insert!()
  end

  def support_script_fixture(%Products.Product{} = product, %Accounts.User{} = user, params \\ %{}) do
    Scripts.Script.create_changeset(
      product,
      user,
      Map.merge(
        %{
          name: "Script #{counter()}",
          text: "echo 'Hello, World!'"
        },
        params
      )
    )
    |> Repo.insert!()
  end

  def ueberauth_google_success_fixture() do
    %Ueberauth.Auth{
      uid: "735086597857067149793",
      provider: :google,
      strategy: Google,
      info: %Info{
        name: "Jane Person",
        first_name: "Jane",
        last_name: "Person",
        nickname: nil,
        email: "jane@person.com",
        location: nil,
        description: nil,
        image: "https://lh3.googleusercontent.com/a/thisdoesntexist=s96-c",
        phone: nil,
        birthday: nil
      },
      credentials: %Credentials{
        token: "dummytoken",
        refresh_token: nil,
        token_type: "Bearer",
        secret: nil,
        expires: true,
        expires_at: 1_745_381_095,
        scopes: [
          "https://www.googleapis.com/auth/userinfo.email",
          "https://www.googleapis.com/auth/userinfo.profile",
          "openid"
        ],
        other: %{}
      },
      extra: %Extra{
        raw_info: %{
          user: %{
            "email" => "jane@person.com",
            "email_verified" => true,
            "family_name" => "Person",
            "given_name" => "Jane",
            "hd" => "person.com",
            "name" => "Jane Person",
            "picture" => "https://lh3.googleusercontent.com/a/thisdoesntexist=s96-c",
            "sub" => "735086597857067149793"
          },
          token: %OAuth2.AccessToken{
            access_token: "dummytoken",
            refresh_token: nil,
            expires_at: 1_745_381_095,
            token_type: "Bearer",
            other_params: %{
              "id_token" => "anotherdummytoken",
              "scope" =>
                "https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/userinfo.profile openid"
            }
          }
        }
      }
    }
  end

  defp counter() do
    System.unique_integer([:positive, :monotonic])
  end

  defp counter_in_alpha() do
    counter()
    |> Integer.to_string()
    |> String.split("")
    |> Enum.filter(fn x -> x != "" end)
    |> Enum.map(fn x -> String.to_integer(x) end)
    |> Enum.map(fn x -> <<x + 97::utf8>> end)
    |> to_string()
    |> String.capitalize()
  end
end
