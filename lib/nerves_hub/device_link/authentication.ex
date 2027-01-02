defmodule NervesHub.DeviceLink.Authentication do
  @moduledoc """
  Authenticates a connecting device and resolves it to a `DeviceInfo`.

  Reached through `NervesHub.DeviceLink`. Devices present either a client
  certificate or an HMAC shared secret; both paths end with the device being
  marked provisioned if this is its first connection, and its allowed extensions
  resolved from the product and device settings.

  The HMAC check cannot be split from this module: verifying the signature needs
  the shared secret itself, which only the platform holds. So a caller that has
  no database — a proxy holding the socket, say — has to hand the headers over
  whole rather than pre-checking anything.

  The device is told nothing about why it was refused. Where the cause is a
  shared secret of a known product, `NervesHub.Devices.ConnectionRefusals` tells
  the product's members if the device keeps being refused.
  """

  alias NervesHub.Accounts
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.DeviceLink.SharedSecretToken
  alias NervesHub.Devices
  alias NervesHub.Devices.Certificates
  alias NervesHub.Devices.ConnectionRefusals
  alias NervesHub.Devices.Device
  alias NervesHub.ProductNotifications
  alias NervesHub.Products

  # Default 90 seconds max age for the signature
  @default_max_hmac_age 90

  # Default 1 hour a device's clock may be ahead of ours. A device with an RTC
  # and no NTP drifts, and one running fast has no way back: it can't be sent
  # an update until it connects. `Plug.Crypto` before 2.2 had no limit.
  @default_max_hmac_ahead 3600

  # The most PBKDF2 work a connecting device may ask for. See
  # `check_key_derivation/2`.
  @max_key_iterations 10_000
  @max_key_length 64

  # How much of a shared secret's key a notification shows: enough to find it
  # by in the web UI, where it's listed whole.
  @shown_key_length 12

  # The digests `:crypto.pbkdf2_hmac/5` takes, as `x-nh-alg` names them.
  @key_digests %{"sha" => :sha, "sha224" => :sha224, "sha256" => :sha256, "sha384" => :sha384, "sha512" => :sha512}

  # This config key predates the move out of NervesHubWeb.DeviceSocket. It is a
  # deployment contract (DEVICE_SHARED_SECRETS_ENABLED maps onto it in
  # runtime.exs), so it stays put rather than being renamed to match this module.
  @config_key NervesHubWeb.DeviceSocket

  @type credentials() :: {:ssl_cert, binary()} | {:shared_secret, headers :: map()}

  @doc """
  Identify the device behind a set of credentials.

  Failures are deliberately flattened to `:invalid_auth` — the detail is
  recorded as telemetry here, where it is known, rather than being handed back
  to the caller.

  A device that has been deleted is refused, and so is one whose product has
  been, on its own or along with its org. So is a device in another org's
  product, which would be offered that org's firmware.

  `server_name` is the hostname the device asked for in its TLS handshake, if it
  asked for one. A device is refused on a hostname that only other orgs have claimed.
  That comes before the device is marked provisioned, as it hasn't connected.
  """
  @spec authenticate(credentials(), server_name :: String.t() | nil) ::
          {:ok, DeviceInfo.t()} | {:error, :invalid_auth}
  def authenticate(credentials, server_name \\ nil) do
    with {:ok, device} <- identify(credentials),
         :ok <- check_not_deleted(device),
         :ok <- check_product_in_org(device),
         :ok <- check_hostname(device, server_name) do
      {:ok, device_info(device)}
    end
  end

  defp identify({:ssl_cert, ssl_cert}) do
    X509.Certificate.from_der!(ssl_cert)
    |> Certificates.get_device_by_x509()
    |> case do
      {:ok, device} ->
        {:ok, device}

      error ->
        :telemetry.execute([:nerves_hub, :devices, :invalid_auth], %{count: 1}, %{
          auth: :cert,
          reason: error
        })

        {:error, :invalid_auth}
    end
  end

  defp identify({:shared_secret, headers}) do
    with :ok <- check_shared_secret_enabled(),
         {:ok, key, salt, signature, verification_opts} <- decode_from_headers(headers),
         {:ok, auth} <- get_shared_secret_auth(key, &SharedSecretToken.verify(&1, salt, signature, verification_opts)),
         {:ok, identifier} <- verify_signature(auth, salt, signature, verification_opts),
         {:ok, device} <- get_or_maybe_create_device(auth, identifier) do
      _ = mark_last_used(auth)
      {:ok, device}
    else
      {:error,
       %Ecto.Changeset{
         changes: %{identifier: identifier, org_id: org_id, product_id: product_id},
         errors: [
           identifier: {_msg, [constraint: :unique, constraint_name: "devices_identifier_index"]}
         ]
       }} ->
        _ =
          ProductNotifications.create_duplicate_device_identifier_notification!(
            product_id,
            identifier,
            :shared_secret
          )

        refuse_shared_secret(headers, :duplicate_device_identifier, %{
          org_id: org_id,
          product_id: product_id,
          identifier: identifier
        })

      {:error, {:expired, details}} ->
        refuse_shared_secret(headers, :signature_expired, details)

      {:error, {reason, details}} when is_map(details) ->
        refuse_shared_secret(headers, reason, details)

      {:error, reason} ->
        refuse_shared_secret(headers, reason)
    end
  rescue
    e in ArgumentError -> refuse_shared_secret(headers, e)
  end

  # Why a shared secret was refused is only ever recorded here. The device is
  # told no more than that it was, since it may be somebody guessing.
  defp refuse_shared_secret(headers, reason, details \\ %{}) do
    metadata =
      Map.merge(details, %{
        auth: :shared_secrets,
        reason: reason,
        shared_key: Map.get(headers, "x-nh-key", "*empty*")
      })

    :telemetry.execute([:nerves_hub, :devices, :invalid_auth], %{count: 1}, metadata)

    {:error, :invalid_auth}
  end

  @doc "Whether devices may authenticate with an HMAC shared secret."
  @spec shared_secrets_enabled?() :: boolean()
  def shared_secrets_enabled?() do
    Application.get_env(:nerves_hub, @config_key, [])
    |> Keyword.get(:shared_secrets, [])
    |> Keyword.get(:enabled, false)
  end

  # ---------------------------------------------------------------- internals

  # Deleting an org deletes its products, so the product covers both. A product
  # key stops working with its product, but a certificate or a device's own key
  # belongs to the device, which deleting its product or org leaves in place.
  defp check_not_deleted(%Device{deleted_at: nil, product: %{deleted_at: nil}}), do: :ok

  defp check_not_deleted(device) do
    :telemetry.execute([:nerves_hub, :devices, :invalid_auth], %{count: 1}, %{
      reason: :deleted,
      org_id: device.org_id,
      product_id: device.product_id,
      identifier: device.identifier
    })

    {:error, :invalid_auth}
  end

  # Nothing makes a device whose org doesn't own its product: creating or moving
  # one sets both from the product. Request params could once set either on its
  # own, though, and deployment groups are matched by product alone, so such a
  # device would be offered the other org's firmware.
  defp check_product_in_org(%Device{org_id: org_id, product: %{org_id: org_id}}), do: :ok

  defp check_product_in_org(device) do
    :telemetry.execute([:nerves_hub, :devices, :invalid_auth], %{count: 1}, %{
      reason: :product_in_other_org,
      org_id: device.org_id,
      product_id: device.product_id,
      identifier: device.identifier
    })

    {:error, :invalid_auth}
  end

  defp check_hostname(_device, nil), do: :ok

  defp check_hostname(device, server_name) do
    if Accounts.device_hostname_allowed?(device.org_id, server_name) do
      :ok
    else
      :telemetry.execute([:nerves_hub, :devices, :invalid_auth], %{count: 1}, %{
        reason: :wrong_hostname,
        server_name: server_name,
        org_id: device.org_id,
        product_id: device.product_id,
        identifier: device.identifier
      })

      {:error, :invalid_auth}
    end
  end

  defp device_info(device) do
    if device.status == :registered do
      Devices.set_as_provisioned!(device)
    end

    %DeviceInfo{
      org_id: device.org_id,
      product_id: device.product_id,
      device_id: device.id,
      device_identifier: device.identifier,
      deployment_id: device.deployment_id,
      firmware_metadata: device.firmware_metadata,
      device_update_mode: device.update_mode,
      managed_updates_allowed: device.managed_updates_allowed,
      device_updates_enabled: Device.updates_enabled?(device),
      device_updates_blocked_until: device.updates_blocked_until,
      allowed_extensions: calculate_allowed_extensions(device)
    }
  end

  defp calculate_allowed_extensions(device) do
    for {extension, true} <- Map.from_struct(device.product.extensions),
        {^extension, device_enabled?} <- Map.from_struct(device.extensions),
        device_enabled? != false,
        do: extension
  end

  defp check_shared_secret_enabled() do
    if shared_secrets_enabled?() do
      :ok
    else
      {:error, :shared_secrets_not_enabled}
    end
  end

  defp decode_from_headers(headers) do
    with {:ok, alg} <- fetch_header(headers, "x-nh-alg"),
         {:ok, key} <- fetch_header(headers, "x-nh-key"),
         {:ok, time} <- fetch_header(headers, "x-nh-time"),
         {:ok, signature} <- fetch_header(headers, "x-nh-signature"),
         {:ok, digest, iterations, key_length} <- parse_algorithm(alg),
         :ok <- check_key_derivation(iterations, key_length),
         {:ok, signed_at} <- parse_time(time) do
      expected_salt = """
      NH1:device-socket:shared-secret:connect

      x-nh-alg=#{alg}
      x-nh-key=#{key}
      x-nh-time=#{signed_at}
      """

      opts = [
        key_length: key_length,
        key_iterations: iterations,
        key_digest: digest,
        signed_at: signed_at,
        max_age: max_hmac_age(),
        max_ahead: max_hmac_ahead()
      ]

      {:ok, key, expected_salt, signature, opts}
    end
  end

  defp fetch_header(headers, name) do
    case headers do
      %{^name => value} when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, {:missing_header, name}}
    end
  end

  defp parse_algorithm(alg) do
    with "NH1-HMAC-" <> rest <- alg,
         [digest, iterations, key_length] <- String.split(rest, "-"),
         {:ok, digest} <- Map.fetch(@key_digests, String.downcase(digest)),
         {iterations, ""} <- Integer.parse(iterations),
         {key_length, ""} <- Integer.parse(key_length) do
      {:ok, digest, iterations, key_length}
    else
      _ -> {:error, :unsupported_algorithm}
    end
  end

  defp parse_time(time) do
    case Integer.parse(time) do
      {signed_at, ""} -> {:ok, signed_at}
      _ -> {:error, :invalid_time_header}
    end
  end

  # The device names its own key derivation in `x-nh-alg`, and the key is
  # derived before the signature can be checked, so a request naming a real key
  # gets whatever work it asks for, secret or no secret. Unbounded, one request
  # could hold a dirty CPU scheduler for minutes, or ask for a key gigabytes
  # long.
  #
  # NervesHubLink, nerves-hub-link-agent and nerves-hub-link-esp32 all send
  # 1,000 iterations and a 32 byte key. NervesHubLink lets an app change both,
  # so the limits leave room above that while keeping a derivation to around a
  # millisecond. A device asking for more is logged as
  # `:key_derivation_out_of_range` and refused. Raising a limit here lets it
  # back in, with no change on the device.
  defp check_key_derivation(iterations, key_length)
       when iterations in 1..@max_key_iterations//1 and key_length in 1..@max_key_length//1, do: :ok

  defp check_key_derivation(_iterations, _key_length), do: {:error, :key_derivation_out_of_range}

  # A key that was never issued, one that was deactivated, and one whose product
  # or device is deleted all look the same to the device.
  defp get_shared_secret_auth(key, verify) do
    with {:error, :not_found} <- fetch_shared_secret_auth(key) do
      :ok = report_if_deactivated(key, verify)
      {:error, :key_not_found}
    end
  end

  defp fetch_shared_secret_auth("nhp_" <> _ = key), do: Products.get_shared_secret_auth(key)
  defp fetch_shared_secret_auth(key), do: Devices.get_shared_secret_auth(key)

  defp fetch_deactivated_shared_secret_auth("nhp_" <> _ = key), do: Products.get_deactivated_shared_secret_auth(key)
  defp fetch_deactivated_shared_secret_auth(key), do: Devices.get_deactivated_shared_secret_auth(key)

  # The signature is still checked, since it's what says which device this is.
  # However old it is, whoever signed it holds the secret.
  defp report_if_deactivated(key, verify) do
    with {:ok, auth} <- fetch_deactivated_shared_secret_auth(key),
         {:ok, identifier} <- signed_by(verify.(auth.secret)) do
      report_refusal(auth, {:deactivated, %{identifier: identifier}})
    else
      {:error, _not_found_or_not_signed} -> :ok
    end
  end

  defp signed_by({:error, {_reason, %{identifier: identifier}}}), do: {:ok, identifier}
  defp signed_by(result), do: result

  defp verify_signature(auth, salt, signature, verification_opts) do
    with {:error, reason} <- SharedSecretToken.verify(auth.secret, salt, signature, verification_opts) do
      :ok = report_refusal(auth, reason)
      {:error, reason}
    end
  end

  # Tells the product's members about a device that keeps being refused for
  # something they can put right. Other reasons come from a client that builds
  # its requests wrong, which is only logged.
  #
  # A device's own key outlives its product, which leaves nobody to tell.
  defp report_refusal(%{device: %{product: %{deleted_at: deleted_at}}}, _reason) when not is_nil(deleted_at), do: :ok

  # A secret is often deactivated because it leaked, and whoever has it can
  # sign for any identifier, a device's own key included. So only a device the
  # product has is named, in a notification of its own, and the rest share the
  # key's, which names none of them.
  defp report_refusal(auth, {:deactivated, %{identifier: identifier}}) do
    if Devices.registered?(product_id(auth), identifier) do
      metadata = %{identifier: identifier, key: shown_key(auth)}
      report(auth, :deactivated_shared_secret, identifier, identifier, metadata)
    else
      metadata = Map.merge(%{key: shown_key(auth)}, key_owner(auth))
      report(auth, :deactivated_secret_unregistered_device, auth.key, nil, metadata)
    end
  end

  # Used by another device, which matters more than when it was signed: the
  # device needs a key of its own either way. Counted by the key's own device,
  # as the other identifier is whatever the holder of the secret cares to sign.
  defp report_refusal(%{device: %{identifier: owner}} = auth, {_reason, %{identifier: identifier}})
       when identifier != owner do
    report(auth, :device_key_reused, owner, identifier, %{identifier: identifier, key_identifier: owner})
  end

  defp report_refusal(auth, {reason, %{identifier: identifier, clock_offset_seconds: offset}})
       when reason in [:expired, :signed_in_future] do
    report(auth, :wrong_device_clock, identifier, identifier, %{identifier: identifier, clock_offset_seconds: offset})
  end

  # The identifier it sent can't be believed, so only a device's own key says
  # which device this is.
  defp report_refusal(%{device: %{identifier: owner}} = auth, :signature_mismatch) do
    report(auth, :wrong_shared_secret, auth.key, owner, %{identifier: owner, key: shown_key(auth)})
  end

  defp report_refusal(auth, :signature_mismatch) do
    report(auth, :wrong_shared_secret, auth.key, nil, %{key: shown_key(auth)})
  end

  defp report_refusal(_auth, _reason), do: :ok

  defp report(auth, kind, subject, identifier, metadata) do
    ConnectionRefusals.report(%{
      product_id: product_id(auth),
      kind: kind,
      subject: subject,
      identifier: identifier,
      metadata: metadata
    })
  end

  defp product_id(%Products.SharedSecretAuth{product_id: product_id}), do: product_id
  defp product_id(%Devices.SharedSecretAuth{device: %{product_id: product_id}}), do: product_id

  # The device a key belongs to, when it's a device's own.
  defp key_owner(%{device: %{identifier: owner}}), do: %{key_identifier: owner}
  defp key_owner(_product_auth), do: %{}

  defp shown_key(%{key: key}), do: String.slice(key, 0, @shown_key_length) <> "…"

  defp mark_last_used(%Devices.SharedSecretAuth{} = auth), do: Devices.mark_last_used(auth)
  defp mark_last_used(_product_auth), do: :ok

  defp get_or_maybe_create_device(%Products.SharedSecretAuth{} = auth, identifier) do
    # TODO: Support JITP profile here to decide if enabled or what tags to use
    Devices.get_or_create_device(auth, identifier)
  end

  defp get_or_maybe_create_device(%{device: %{identifier: identifier} = device}, identifier), do: {:ok, device}

  # A device's own key, used by another device.
  defp get_or_maybe_create_device(auth, identifier) do
    reason = {:bad_identifier, %{identifier: identifier}}
    :ok = report_refusal(auth, reason)
    {:error, reason}
  end

  defp max_hmac_age() do
    Application.get_env(:nerves_hub, @config_key, [])
    |> Keyword.get(:max_age, @default_max_hmac_age)
  end

  defp max_hmac_ahead() do
    Application.get_env(:nerves_hub, @config_key, [])
    |> Keyword.get(:max_ahead, @default_max_hmac_ahead)
  end
end
