import Config

alias NervesHub.DeviceLink.PeerVerification
alias NervesHub.Devices.DeviceMessages
alias NervesHub.Devices.HealthEvaluation.Queue
alias NervesHub.DeviceTLS.Cluster
alias NervesHub.DeviceTLS.Reloader
alias NervesHub.Firmwares.Upload
alias NervesHub.Firmwares.Upload.S3
alias NervesHub.Integrations.Slack
alias NervesHub.Repo
alias NervesHub.Telemetry.FilteredSampler
alias NervesHub.Telemetry.SentrySampler
alias NervesHub.Telemetry.TracesSampler
alias NervesHub.Types.Encrypted
alias NervesHub.Workers.SentryFilter
alias Sentry.OpenTelemetry.SpanProcessor
alias Swoosh.Adapters.SMTP
alias Ueberauth.Strategy.Google.OAuth

nerves_hub_app = System.get_env("NERVES_HUB_APP", "all")

if !Enum.member?(["all", "web", "device"], nerves_hub_app) do
  raise """
  unknown value \"#{nerves_hub_app}\" for NERVES_HUB_APP
  supported values are \"all\", \"web\", and \"device\"
  """
end

# MAINTENANCE_MODE=true starts only NervesHubWeb.MaintenanceEndpoint, in place of
# everything else NervesHub.Application would start. It listens where load
# balancers and health checks already expect this role to answer. The device
# endpoint stays closed: its TLS handshake looks devices up in the database.
maintenance_mode = System.get_env("MAINTENANCE_MODE", "false") == "true"

if maintenance_mode do
  maintenance_port =
    if nerves_hub_app == "device" do
      System.get_env("DEVICE_HOST_STATUS_PORT", "4040")
    else
      System.get_env("HTTP_PORT") || System.get_env("PORT") || "4000"
    end

  config :nerves_hub, NervesHubWeb.MaintenanceEndpoint,
    adapter: Bandit.PhoenixAdapter,
    http: [port: String.to_integer(maintenance_port)],
    server: true
end

status_page_url = System.get_env("STATUS_PAGE_URL")

if status_page_url not in [nil, ""] and not String.starts_with?(status_page_url, ["https://", "http://"]) do
  raise """
  STATUS_PAGE_URL was set to #{inspect(status_page_url)}, and it has to start with
  "https://" or "http://". Without one, the maintenance page's link would be read
  as a path on this host, and lead straight back to the maintenance page.
  """
end

config :nerves_hub,
  maintenance_mode: maintenance_mode,
  status_page_url: if(status_page_url != "", do: status_page_url)

# Shared-session SSO, read at BOOT so it works in dev without
# recompiling. SESSION_COOKIE_DOMAIN scopes the session cookie to a parent domain
# (e.g. ".example.ngrok.io") so apps on a sibling subdomain can read it;
# LOGIN_RETURN_URLS_ALLOWED_LIST lists the urls that login may return to.
if domain = System.get_env("SESSION_COOKIE_DOMAIN") do
  config :nerves_hub, session_cookie_domain: domain
end

# The session cookie's name. Set it when this instance shares a parent domain
# with another NervesHub that scopes its cookie to that parent: otherwise both
# cookies share a name, and whichever the browser sends first wins.
if key = System.get_env("SESSION_COOKIE_KEY") do
  config :nerves_hub, session_cookie_key: key
end

# Self-hosted instances often deliver webhooks to receivers on their own
# network. Left unset, the compile-time default stands: off, except in dev.
if allow_private = System.get_env("WEBHOOKS_ALLOW_PRIVATE_DESTINATIONS") do
  config :nerves_hub, NervesHub.Webhooks, allow_private_destinations: allow_private == "true"
end

# A Slack app for this instance (docs/slack.md). The integration stays hidden
# unless the client id and secret are set, with a signing secret for Slack's
# requests, an app token for Socket Mode, or both.
if System.get_env("SLACK_CLIENT_ID") do
  config :nerves_hub, Slack,
    client_id: System.get_env("SLACK_CLIENT_ID"),
    client_secret: System.get_env("SLACK_CLIENT_SECRET"),
    signing_secret: System.get_env("SLACK_SIGNING_SECRET"),
    app_token: System.get_env("SLACK_APP_TOKEN")
end

# Encrypts the secrets NervesHub holds on others' behalf, such as Slack bot
# tokens (`NervesHub.Types.Encrypted`).
if encoded_key = System.get_env("SECRETS_ENCRYPTION_KEY") do
  case Base.decode64(encoded_key) do
    {:ok, <<_::binary-32>> = key} ->
      config :nerves_hub, Encrypted, key: key

    _ ->
      raise "SECRETS_ENCRYPTION_KEY must be 32 bytes, base64 encoded, such as the output of `openssl rand -base64 32`"
  end
else
  if System.get_env("SLACK_CLIENT_ID") && config_env() == :prod do
    raise "SLACK_CLIENT_ID is set, so SECRETS_ENCRYPTION_KEY must be too: Slack bot tokens are encrypted with it"
  end
end

basic_anomaly_detector =
  case System.get_env("ANOMALIES_BASIC_DETECTOR", "true") do
    "true" -> true
    "false" -> false
    other -> raise "ANOMALIES_BASIC_DETECTOR must be true or false, not #{inspect(other)}"
  end

# How many alarm detections a device's alarms can open
# (`NervesHub.HealthDetections.AlarmDetector`). Each must be a whole number, 1
# or more: 0 would keep every alarm from opening one.
alarm_detections_limit = fn var, default ->
  value = System.get_env(var, default)

  case Integer.parse(value) do
    {limit, ""} when limit >= 1 -> limit
    _other -> raise "#{var} must be a whole number, 1 or more, not #{inspect(value)}"
  end
end

# Health evaluations a device's reports queue, rather than run in the call that
# delivered them. See `NervesHub.Devices.HealthEvaluation.Queue`. Unset, the
# concurrency is half the analytics pool, and at most 10.
config :nerves_hub, Queue,
  max_age: to_timeout(second: String.to_integer(System.get_env("HEALTH_EVALUATION_MAX_AGE_SECONDS", "60")))

config :nerves_hub, :device_socket_drainer,
  batch_size: String.to_integer(System.get_env("DEVICE_SOCKET_DRAINER_BATCH_SIZE", "1000")),
  batch_interval: String.to_integer(System.get_env("DEVICE_SOCKET_DRAINER_BATCH_INTERVAL", "4000")),
  shutdown: String.to_integer(System.get_env("DEVICE_SOCKET_DRAINER_SHUTDOWN", "30000"))

# Allow login to return to other urls
# See NervesHubWeb.Auth.return_to_target/1.
config :nerves_hub,
       :external_login_return_urls,
       System.get_env("LOGIN_RETURN_URLS_ALLOWED_LIST", "") |> String.split(",", trim: true)

config :nerves_hub,
  app: nerves_hub_app,
  deploy_env: System.get_env("DEPLOY_ENV", to_string(config_env())),
  log_include_mfa: System.get_env("LOG_INCLUDE_MFA", "false") == "true",
  web_title_suffix: System.get_env("WEB_TITLE_SUFFIX", "NervesHub"),
  friendly_platform_name: System.get_env("FRIENDLY_PLATFORM_NAME", "NervesHub"),
  esp_idf_firmware_enabled: System.get_env("ESP_IDF_FIRMWARE_ENABLED", "false") == "true",
  atomvm_firmware_enabled: System.get_env("ATOMVM_FIRMWARE_ENABLED", "false") == "true",
  rauc_firmware_enabled: System.get_env("RAUC_FIRMWARE_ENABLED", "false") == "true",
  # Devices compared with their peers (`NervesHub.Insights.Outliers`). On
  # unless switched off here, and each product can switch it off for itself.
  outliers_enabled: System.get_env("OUTLIERS_ENABLED", "true") == "true",
  # Whether the instance has anomalies (`NervesHub.Anomalies.enabled?/0`),
  # which each product then switches on for itself, and whether the basic
  # detector raises them (`NervesHub.Anomalies.BasicDetector.raises_in?/1`).
  # An instance with another detector in the cluster can turn the basic one
  # off and keep anomalies on. While anomalies are on, it finishes the ones it
  # has open either way.
  anomalies_enabled: System.get_env("ANOMALIES_ENABLED", "true") == "true",
  basic_anomaly_detector: basic_anomaly_detector,
  from_email: System.get_env("FROM_EMAIL", "no-reply@nerves-hub.org"),
  email_sender: System.get_env("EMAIL_SENDER", "NervesHub"),
  support_email_platform_name: System.get_env("SUPPORT_EMAIL_PLATFORM_NAME", "NervesHub"),
  support_email_address: System.get_env("SUPPORT_EMAIL_ADDRESS"),
  support_email_signoff: System.get_env("SUPPORT_EMAIL_SIGNOFF"),
  device_endpoint_redirect: System.get_env("DEVICE_ENDPOINT_REDIRECT", "https://docs.nerves-hub.org/"),
  device_health_days_to_retain: String.to_integer(System.get_env("HEALTH_CHECK_DAYS_TO_RETAIN", "7")),
  device_health_delete_limit: String.to_integer(System.get_env("DEVICE_HEALTH_DELETE_LIMIT", "100000")),
  update_attempts_days_to_keep: String.to_integer(System.get_env("UPDATE_ATTEMPTS_DAYS_TO_KEEP", "365")),
  device_last_seen_update_interval_minutes:
    String.to_integer(System.get_env("DEVICE_LAST_SEEN_UPDATE_INTERVAL_MINUTES", "15")),
  device_last_seen_update_interval_jitter_seconds:
    String.to_integer(System.get_env("DEVICE_LAST_SEEN_UPDATE_INTERVAL_JITTER_SECONDS", "300")),
  device_connection_update_limit: String.to_integer(System.get_env("DEVICE_CONNECTION_UPDATE_LIMIT", "100000")),
  device_metrics: [
    max_keys_per_report: String.to_integer(System.get_env("DEVICE_METRICS_MAX_KEYS_PER_REPORT", "20")),
    max_keys_per_product: String.to_integer(System.get_env("DEVICE_METRICS_MAX_KEYS_PER_PRODUCT", "50"))
  ],
  alarm_detections: [
    max_names_per_device: alarm_detections_limit.("ALARM_DETECTIONS_MAX_NAMES_PER_DEVICE", "10"),
    max_episodes_per_day: alarm_detections_limit.("ALARM_DETECTIONS_MAX_EPISODES_PER_DAY", "48")
  ],
  mapbox_access_token: System.get_env("MAPBOX_ACCESS_TOKEN"),
  extension_config: [
    geo: [
      # No interval, fetch geo on device connection by default
      interval_minutes: System.get_env("FEATURES_GEO_INTERVAL_MINUTES", "0") |> String.to_integer()
    ],
    health: [
      interval_minutes: System.get_env("FEATURES_HEALTH_INTERVAL_MINUTES", "60") |> String.to_integer(),
      ui_polling_seconds: System.get_env("FEATURES_HEALTH_UI_POLLING_SECONDS", "60") |> String.to_integer(),
      first_check_window_seconds:
        System.get_env("FEATURES_HEALTH_FIRST_CHECK_WINDOW_SECONDS", "60") |> String.to_integer()
    ],
    metrics: [
      interval_minutes: System.get_env("FEATURES_METRICS_INTERVAL_MINUTES", "15") |> String.to_integer(),
      ui_polling_seconds: System.get_env("FEATURES_METRICS_UI_POLLING_SECONDS", "60") |> String.to_integer(),
      first_check_window_seconds:
        System.get_env("FEATURES_METRICS_FIRST_CHECK_WINDOW_SECONDS", "60") |> String.to_integer()
    ],
    logging: [
      days_to_keep: String.to_integer(System.get_env("EXTENSIONS_LOGGING_DAYS_TO_KEEP", "3"))
    ]
  ],
  logger_exclusions: System.get_env("LOGGER_EXCLUSIONS", "") |> String.split(","),
  devices_websocket_url:
    System.get_env("DEVICES_WEBSOCKET_HOST") || System.get_env("DEVICE_HOST") || System.get_env("WEB_HOST") ||
      System.get_env("HOST"),
  # Some devices connect to the management host instead of the device host. When
  # enabled, the management endpoint answers those connections with a redirect to
  # `:devices_websocket_url` instead of serving them.
  redirect_to_devices_websocket_url: System.get_env("REDIRECT_TO_DEVICES_WEBSOCKET_URL", "false") == "true",
  clean_up_soft_deleted_devices: System.get_env("CLEAN_UP_SOFT_DELETED_DEVICES", "false") == "true",
  default_lifo_deployment_queue: System.get_env("DEFAULT_LIFO_DEPLOYMENT_QUEUE", "false") == "true",
  featurebase_app_id: System.get_env("FEATUREBASE_APP_ID"),
  featurebase_signing_token: System.get_env("FEATUREBASE_SIGNING_TOKEN"),
  logo_url: System.get_env("LOGO_URL"),
  logo_url_light: System.get_env("LOGO_URL_LIGHT"),
  logo_url_dark: System.get_env("LOGO_URL_DARK")

if concurrency = System.get_env("HEALTH_EVALUATION_CONCURRENCY") do
  config :nerves_hub, Queue, concurrency: String.to_integer(concurrency)
end

# only set this in :prod as not to override the :dev config
if config_env() == :prod do
  # The ways anyone can create an account. Someone with a pending invite can
  # always create one.
  google_configured? = !is_nil(System.get_env("GOOGLE_CLIENT_ID"))

  sign_up_methods =
    case System.get_env("SIGN_UP_METHODS") do
      nil ->
        # `OPEN_FOR_REGISTRATIONS=true` is the older way of opening sign up, and
        # opened it to Google sign-in too.
        if System.get_env("OPEN_FOR_REGISTRATIONS", "false") == "true" do
          if google_configured?, do: [:password, :google], else: [:password]
        else
          if google_configured? do
            IO.warn(
              """
              Google sign-in can no longer create accounts unless SIGN_UP_METHODS \
              includes `google`. Set SIGN_UP_METHODS=google to let anyone with a \
              Google account sign up, or SIGN_UP_METHODS=none to keep sign up to \
              invites and stop this warning.
              """,
              []
            )
          end

          []
        end

      value ->
        value
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.flat_map(fn
          "none" ->
            []

          "password" ->
            [:password]

          "google" ->
            if !google_configured? do
              raise "SIGN_UP_METHODS includes `google`, which needs GOOGLE_CLIENT_ID to be set"
            end

            [:google]

          other ->
            raise """
            unknown value "#{other}" in SIGN_UP_METHODS
            supported values are "password", "google" and "none"
            """
        end)
        |> Enum.uniq()
    end

  config :logfmt_ex, :opts,
    message_key: "msg",
    timestamp_key: "ts",
    timestamp_format: :iso8601

  # Configures Elixir's Logger
  config :logger, :default_formatter,
    format: {NervesHub.Logger, :format},
    metadata: :all

  config :nerves_hub, sign_up_methods: sign_up_methods
end

if level = System.get_env("LOG_LEVEL") do
  config :logger, level: String.to_atom(level)
end

##
# Web and Device endpoints
#
if config_env() == :prod do
  # Devices reach both endpoints, so both listeners take the same websocket
  # compression settings.
  #
  # The sockets set `compress: true`, but that is only half the switch: Bandit
  # negotiates per-message deflate when the socket asks for it *and* the
  # listener allows it, so `DEVICE_WEBSOCKET_COMPRESSION=false` turns it off
  # fleet-wide on a restart rather than on a rebuild.
  #
  # That is worth being able to do, because compression is not free. Bandit
  # builds a zlib deflate and inflate context per connection and holds both for
  # as long as the device stays connected. At zlib's mem_level of 8 the deflate
  # hash table alone is 128KB, and measured end to end that is 271KB per device
  # -- around 375MB of `:erlang.memory(:system)` on a node holding 1400 devices.
  #
  # Device frames are small and repetitive, so that hash table buys little: over
  # a representative mix of heartbeats, progress and health reports, mem_level 4
  # emits byte-identical output to mem_level 8 and costs 121KB less per
  # connection, which is why it is the default here rather than zlib's.
  #
  # All of this has to live in Bandit's server-wide `websocket_options`. Bandit
  # reads `deflate_options` from there, not from the per-socket `websocket:`
  # list in the endpoint, which accepts the key and then ignores it.
  deflate_option = fn var, default, range ->
    value = String.to_integer(System.get_env(var, default))

    if value not in range do
      raise """
      #{var} was set to #{value}, and zlib only accepts #{inspect(range)}.

      A value outside that range is not rejected until a device upgrades to a
      websocket, so leaving it in place would fail every device connection
      rather than fail the boot.
      """
    end

    value
  end

  device_websocket_options = [
    compress: System.get_env("DEVICE_WEBSOCKET_COMPRESSION", "true") == "true",
    deflate_options: [
      # 6 is what zlib's `:default` resolves to, so leaving these unset keeps
      # the level Bandit would have picked on its own.
      level: deflate_option.("DEVICE_WEBSOCKET_DEFLATE_LEVEL", "6", 0..9),
      mem_level: deflate_option.("DEVICE_WEBSOCKET_DEFLATE_MEM_LEVEL", "4", 1..9)
    ]
  ]

  if nerves_hub_app in ["all", "web"] do
    host =
      System.get_env("WEB_HOST") || System.get_env("HOST") ||
        raise """
        environment variable WEB_HOST or HOST must be set.
        For example: mynerveshub.com
        """

    port = System.get_env("HTTP_PORT") || System.get_env("PORT") || "4000"

    # Devices can reach us here as well as on the device endpoint, and here TLS is
    # terminated by whatever is in front of us -- so the socket's peer is that
    # balancer, and the device's own address arrives in a header. `x-forwarded-for`
    # is near enough universal among balancers to be the default, and a deployment
    # with nothing in front of it should set this to "none": the header is then
    # only ever whatever the device chose to send, and believing it would let a
    # device write its own address into its connection record.
    forwarded_ip_header =
      System.get_env("WEB_FORWARDED_IP_HEADER", "x-forwarded-for")
      |> String.downcase()
      |> case do
        disabled when disabled in ["", "none"] ->
          nil

        header ->
          if not String.starts_with?(header, "x-") do
            raise """
            WEB_FORWARDED_IP_HEADER was set to #{inspect(header)}, and it has to start with "x-"
            (or be "none", to trust no header at all).

            Phoenix passes a socket only the request headers with that prefix, so any other
            header never reaches the code that would read it and the setting would quietly do
            nothing. Behind Fly.io keep "x-forwarded-for", which "fly-client-ip" cannot
            replace for that reason, and set WEB_FORWARDED_IP_TRAILING_HOPS=1 so the app's
            own anycast address at the end of it is skipped.
            """
          end

          header
      end

    # How many entries at the end of that header were added by infrastructure
    # rather than by the device. The address is counted from the right, so this
    # decides which entry is read. Fly.io appends two -- the address it observed
    # and then the app's own anycast address -- so it needs 1, while a proxy that
    # appends only its own observation needs 0. Confirm it against a real request:
    # the wrong count reads a plausible looking address off the wrong machine.
    forwarded_ip_trailing_hops = String.to_integer(System.get_env("WEB_FORWARDED_IP_TRAILING_HOPS", "0"))

    # Whether the API rate limiter buckets by that header rather than by the
    # socket's peer. Separate from naming the header because the two carry
    # different risk: a forged address that is only recorded is bad data, while
    # one the limiter believes lets a caller pick its own bucket and evade the
    # limit entirely.
    rate_limit_by_forwarded_ip = System.get_env("WEB_RATE_LIMIT_BY_FORWARDED_IP", "false") == "true"

    if rate_limit_by_forwarded_ip and is_nil(forwarded_ip_header) do
      raise """
      WEB_RATE_LIMIT_BY_FORWARDED_IP is set, but WEB_FORWARDED_IP_HEADER is "none", so there is
      no header to rate limit by. Name the header whatever is in front overwrites, or leave
      both unset.
      """
    end

    config :nerves_hub, NervesHubWeb.Endpoint,
      forwarded_ip_header: forwarded_ip_header,
      forwarded_ip_trailing_hops: forwarded_ip_trailing_hops,
      rate_limit_by_forwarded_ip: rate_limit_by_forwarded_ip,
      url: [
        host: host,
        scheme: System.get_env("WEB_SCHEME", "https"),
        port: String.to_integer(System.get_env("WEB_PORT", "443"))
      ],
      http: [
        port: String.to_integer(port),
        websocket_options: device_websocket_options
      ],
      secret_key_base: System.fetch_env!("SECRET_KEY_BASE"),
      live_view: [
        signing_salt: System.fetch_env!("LIVE_VIEW_SIGNING_SALT")
      ],
      server: true
  end

  if nerves_hub_app in ["all", "device"] do
    host =
      System.get_env("DEVICE_HOST") || System.get_env("WEB_HOST") || System.get_env("HOST") ||
        raise """
        environment variable DEVICE_HOST, WEB_HOST, or HOST must be set.
        For example: device.mynerveshub.com
        """

    https_port = String.to_integer(System.get_env("DEVICE_PORT", "443"))

    # Each of these is nil when it is not given, so that a TLS provider can
    # stand in for both.
    keyfile =
      if System.get_env("DEVICE_SSL_KEY") do
        ssl_key = System.fetch_env!("DEVICE_SSL_KEY") |> Base.decode64!()
        File.mkdir_p!("/app/tmp")
        File.write!("/app/tmp/ssl_key.crt", ssl_key)
        "/app/tmp/ssl_key.crt"
      else
        ssl_keyfile = System.get_env("DEVICE_SSL_KEYFILE", "/etc/ssl/#{host}-key.pem")
        if File.exists?(ssl_keyfile), do: ssl_keyfile
      end

    certfile =
      if encoded_cert = System.get_env("DEVICE_SSL_CERT") do
        ssl_cert = Base.decode64!(encoded_cert)
        File.mkdir_p!("/app/tmp")
        File.write!("/app/tmp/ssl_cert.crt", ssl_cert)
        "/app/tmp/ssl_cert.crt"
      else
        ssl_certfile = System.get_env("DEVICE_SSL_CERTFILE", "/etc/ssl/#{host}.pem")
        if File.exists?(ssl_certfile), do: ssl_certfile
      end

    # DEVICE_TLS_FROM_CLUSTER=true takes the keypair from a TLS provider in the
    # cluster, and NervesHub.DeviceTLS.Reloader installs each renewal into the
    # running listener -- a renewal never needs a restart, which would drop
    # every device on the node. See NervesHub.DeviceTLS.Cluster for what a
    # provider has to answer.
    #
    # The listener then reads key and chain from one file, which the reloader
    # replaces whole. DEVICE_SSL_KEY and DEVICE_SSL_CERT become optional: given,
    # they seed that file so the listener can start without waiting for a
    # provider; without them, it waits for one before it starts listening.
    tls_files =
      cond do
        System.get_env("DEVICE_TLS_FROM_CLUSTER", "false") == "true" ->
          pemfile = System.get_env("DEVICE_TLS_PEMFILE", "/app/tmp/device_tls.pem")

          if keyfile && certfile && not File.exists?(pemfile) do
            File.mkdir_p!(Path.dirname(pemfile))
            File.write!(pemfile, [File.read!(keyfile), "\n", File.read!(certfile)])
            File.chmod!(pemfile, 0o600)
          end

          config :nerves_hub, Reloader,
            source: {Cluster, []},
            certfile: pemfile,
            host: host,
            interval: to_timeout(second: String.to_integer(System.get_env("DEVICE_TLS_POLL_INTERVAL", "300"))),
            boot_timeout: to_timeout(second: String.to_integer(System.get_env("DEVICE_TLS_BOOT_TIMEOUT", "120")))

          # The same file as both: :ssl takes the key from the one and the chain
          # from the other. Plug.SSL, which Bandit checks these with, refuses to
          # start without a keyfile, even though :ssl would manage without.
          [keyfile: pemfile, certfile: pemfile]

        is_nil(keyfile) ->
          raise "Could not find keyfile"

        is_nil(certfile) ->
          raise "Could not find certfile"

        true ->
          [keyfile: keyfile, certfile: certfile]
      end

    cacertfile =
      if cacertfile = System.get_env("DEVICE_SSL_CACERTFILE") do
        if File.exists?(cacertfile) do
          cacertfile
        else
          raise "Could not find certfile"
        end
      else
        CAStore.file_path()
      end

    transport_options =
      [
        verify: :verify_peer,
        verify_fun: {&PeerVerification.verify_fun/3, nil},
        fail_if_no_peer_cert: false,
        cacertfile: cacertfile,
        hibernate_after: 15_000
      ] ++ tls_files

    # TLS 1.3 session tickets, so a reconnecting device can resume rather than
    # repeat the full handshake. A resumed handshake never reaches verify_fun, so
    # a check that lives only there is skipped for that device. What keeps a
    # deleted device or certificate out is DeviceSocket's authenticate, which
    # runs on every connection and needs the certificate to do it. Only the
    # _with_cert modes carry it over: without, a resumed socket has no peer
    # certificate and the device is refused.
    #
    # Stateless: the ticket is the session itself, encrypted, with the device's
    # certificate inside. Nothing is kept on the node, and a ticket can be
    # presented more than once while it lasts. Each node makes its own key
    # unless DEVICE_TLS_SESSION_TICKET_SEED gives them one in common, so by
    # default a device only resumes on the node that issued its ticket, and not
    # once that node restarts.
    #
    # With the seed, any node resumes any node's tickets, across deploys -- so a
    # device that keeps reconnecting may not do a full handshake again until the
    # seed changes. And whoever holds the seed can mint a ticket for any device's
    # certificate and connect as that device without its key; certificates are
    # not secret. Keep it with the most sensitive secrets. Changing it voids
    # every ticket, and devices fall back to a full handshake.
    #
    # anti_replay and early_data are left unset on purpose. Anti-replay only
    # matters for early data, which stays off, and a shared seed defeats it
    # across nodes anyway.
    session_ticket_options = fn ->
      case System.get_env("DEVICE_TLS_SESSION_TICKET_SEED", "") do
        "" ->
          [session_tickets: :stateless_with_cert]

        seed when byte_size(seed) < 64 ->
          raise """
          DEVICE_TLS_SESSION_TICKET_SEED is #{byte_size(seed)} bytes long, and it has to be at least 64.

          Every node holding it can decrypt, and mint, session tickets, so it has
          to be impossible to guess. Generate one with `mix phx.gen.secret`, or
          unset it for each node to make its own.
          """

        seed ->
          [session_tickets: :stateless_with_cert, stateless_tickets_seed: seed]
      end
    end

    # Older versions of OTP 25 may break using using devices
    # that support TLS 1.3 or 1.2 negotiation. To mitigate that
    # potential error, by default we enforce TLS 1.2.
    # If you're using OTP >= 25.1 on all devices, then it is safe to
    # allow TLS 1.3 and setting `certificate_authorities: false` since we
    # don't expect devices to send full chains to the server
    # See https://github.com/erlang/otp/issues/6492#issuecomment-1323874205
    transport_options =
      if System.get_env("DEVICE_ENABLE_TLS_13", "false") == "true" do
        transport_options ++ [certificate_authorities: false] ++ session_ticket_options.()
      else
        transport_options ++ [versions: [:"tlsv1.2"]]
      end

    # When a load balancer passes TLS through to us it hides the device behind
    # its own address, and can't add a forwarding header because it never sees
    # inside the stream. The PROXY protocol is how it tells us who connected.
    # Only v2 is supported; see `NervesHub.DeviceSSLTransport`.
    proxy_protocol =
      case System.get_env("DEVICE_PROXY_PROTOCOL") do
        nil ->
          nil

        "" ->
          nil

        "v2" ->
          :v2

        other ->
          raise """
          DEVICE_PROXY_PROTOCOL was set to #{inspect(other)}, and the only supported value is "v2".

          Version 1 of the PROXY protocol can't be read without risking a read into the TLS
          handshake that follows it, so configure the load balancer to send v2 instead. On
          Fly.io that is `proxy_proto_options = { version = "v2" }`.
          """
      end

    config :nerves_hub, NervesHub.DeviceSSLTransport, proxy_protocol: proxy_protocol

    config :nerves_hub, NervesHubWeb.DeviceEndpoint,
      url: [host: host],
      https: [
        port: https_port,
        otp_app: :nerves_hub,
        http_options: [
          log_protocol_errors: false
        ],
        websocket_options: device_websocket_options,
        thousand_island_options: [
          transport_module: NervesHub.DeviceSSLTransport,
          transport_options: transport_options
        ]
      ]
  end

  if nerves_hub_app == "device" do
    host = System.get_env("DEVICE_HOST") || System.get_env("WEB_HOST") || System.get_env("HOST")
    port = String.to_integer(System.get_env("DEVICE_HOST_STATUS_PORT", "4040"))

    config :nerves_hub, NervesHubWeb.HealthCheckEndpoint,
      url: [host: host],
      http: [port: port],
      adapter: Bandit.PhoenixAdapter,
      server: true
  end

  config :nerves_hub, NervesHubWeb.DeviceSocket,
    shared_secrets: [
      enabled: System.get_env("DEVICE_SHARED_SECRETS_ENABLED", "false") == "true"
    ]
end

##
# Database connection settings, which Postgres clustering connects with too
#

database_ssl_opts =
  if System.get_env("DATABASE_SSL", "true") == "true" do
    if System.get_env("DATABASE_PEM") do
      db_hostname_charlist =
        ~r/.*@(?<hostname>[^:\/]+)(?::\d+)?\/.*/
        |> Regex.named_captures(System.fetch_env!("DATABASE_URL"))
        |> Map.get("hostname")
        |> to_charlist()

      cacerts =
        System.fetch_env!("DATABASE_PEM")
        |> Base.decode64!()
        |> :public_key.pem_decode()
        |> Enum.map(fn {_, der, _} -> der end)

      verify =
        if System.get_env("DATABASE_CERT_SELF_SIGNED", "false") == "true" do
          [verify: :verify_none, verify_fun: {&Repo.verify_fun/3, {:der_bin, List.first(cacerts)}}]
        else
          [verify: :verify_peer]
        end

      [
        cacerts: cacerts,
        server_name_indication: db_hostname_charlist
      ] ++ verify
    else
      [cacerts: :public_key.cacerts_get()]
    end
  else
    false
  end

if config_env() == :prod do
  database_socket_options = if System.get_env("DATABASE_INET6") == "true", do: [:inet6], else: []

  config :nerves_hub, NervesHub.Repo,
    url: System.fetch_env!("DATABASE_URL"),
    ssl: database_ssl_opts,
    pool_size: String.to_integer(System.get_env("DATABASE_POOL_SIZE", "20")),
    pool_count: String.to_integer(System.get_env("DATABASE_POOL_COUNT", "1")),
    socket_options: database_socket_options,
    queue_target: 5_000

  config :nerves_hub,
    database_auto_migrator: System.get_env("DATABASE_AUTO_MIGRATOR", "true") == "true"
end

##
# Clustering
#
# How nodes find each other. NervesHub.Clustering turns this into libcluster
# topologies; "Clustering" in docs/runtime_configuration.md covers the choice.
# Read in every environment, so dev can try DNS discovery too.
#

cluster_strategies =
  "CLUSTER_STRATEGY"
  |> System.get_env("")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))
  |> Enum.uniq()
  |> case do
    [] -> ["postgres"]
    strategies -> strategies
  end

if cluster_strategies -- ["postgres", "dns"] != [] do
  raise """
  CLUSTER_STRATEGY was set to #{inspect(System.get_env("CLUSTER_STRATEGY"))}, and the
  supported values are "postgres", "dns", or "postgres,dns" to run both at once.
  """
end

# Comma separated. Each entry is a name to look up, which connects to nodes with
# this node's basename, or basename@name for nodes with another basename.
dns_cluster_queries =
  "DNS_CLUSTER_QUERY"
  |> System.get_env("")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))
  |> Enum.map(fn entry ->
    case String.split(entry, "@") do
      [hostname] ->
        {nil, hostname}

      [basename, hostname] when basename != "" and hostname != "" ->
        {basename, hostname}

      _ ->
        raise """
        DNS_CLUSTER_QUERY has the entry #{inspect(entry)}, which should be a name to
        look up, such as "nerves-hub.internal", or basename@name for nodes whose
        basename differs from this one's, such as "nerves-hub-device@nerves-hub-device.internal".
        """
    end
  end)

if "dns" in cluster_strategies and dns_cluster_queries == [] do
  raise """
  CLUSTER_STRATEGY includes "dns", so DNS_CLUSTER_QUERY has to say which names to
  look up for the other nodes.
  """
end

if "dns" not in cluster_strategies and dns_cluster_queries != [] do
  raise """
  DNS_CLUSTER_QUERY is set, but CLUSTER_STRATEGY doesn't include "dns", so it would
  be ignored. Set CLUSTER_STRATEGY=dns, or postgres,dns to run both at once.
  """
end

config :nerves_hub, NervesHub.Clustering,
  strategies: Enum.map(cluster_strategies, &String.to_atom/1),
  dns_queries: dns_cluster_queries

if config_env() == :prod do
  if clickhouse_url = System.get_env("CLICKHOUSE_URL") do
    # Required for Clickhouse Cloud (https://github.com/plausible/analytics/discussions/3497)
    # (using a default order will cause issues for the migration table)
    config :ecto_ch, default_table_engine: "MergeTree"

    # Batch sizing lives in `:analytics_buffer` below, shared with the other
    # analytics write paths. This is only the cap on how much of a single
    # message body is kept.
    config :nerves_hub, DeviceMessages,
      max_payload_bytes: String.to_integer(System.get_env("DEVICE_MESSAGES_MAX_PAYLOAD_BYTES", "8192"))

    config :nerves_hub, NervesHub.AnalyticsRepo,
      url: clickhouse_url,
      pool_size: String.to_integer(System.get_env("ANALYTICS_POOL_SIZE", "10")),
      pool_count: String.to_integer(System.get_env("ANALYTICS_POOL_COUNT", "1")),
      queue_target: 3_000

    # Without this, TLS verifies ClickHouse against the system CA store, which is
    # right for ClickHouse Cloud. A managed ClickHouse behind a private CA fails
    # that with "Unknown CA" -- Scaleway's Data Warehouse signs each deployment
    # with its own, and exposes no plain-HTTP port to fall back to. So the CA can
    # be supplied, the way DATABASE_PEM supplies Postgres's.
    #
    # It replaces the system store for these connections rather than adding to
    # it. Mint only falls back to the system store when no :cacerts are given,
    # and keeps verify_peer and the hostname check either way, so this narrows
    # trust to exactly the supplied CA. The second `config` for the same key
    # merges into the one above.
    if clickhouse_ca_pem = System.get_env("CLICKHOUSE_CA_PEM") do
      clickhouse_cacerts =
        clickhouse_ca_pem
        |> Base.decode64!()
        |> :public_key.pem_decode()
        |> Enum.map(fn {_, der, _} -> der end)

      config :nerves_hub, NervesHub.AnalyticsRepo, transport_opts: [cacerts: clickhouse_cacerts]
    end

    config :nerves_hub, :analytics_buffer,
      max_batch_size: String.to_integer(System.get_env("ANALYTICS_BUFFER_MAX_BATCH_SIZE", "1000")),
      max_delay: to_timeout(millisecond: String.to_integer(System.get_env("ANALYTICS_BUFFER_MAX_DELAY_MS", "500"))),
      max_buffer_size: String.to_integer(System.get_env("ANALYTICS_BUFFER_MAX_SIZE", "50000"))

    config :nerves_hub,
      analytics_auto_migrator: System.get_env("ANALYTICS_AUTO_MIGRATOR", "true") == "true"

    config :nerves_hub, analytics_enabled: true
  else
    config :nerves_hub, analytics_enabled: false
  end
end

# The organisation's Iroh Endpoints page. Read in every environment so it can be
# switched on locally the same way it is in a deployment.
config :nerves_hub,
  org_iroh_endpoints_ui_enabled: System.get_env("ORG_IROH_ENDPOINTS_UI_ENABLED", "false") == "true",
  # Where a deployment sends people who want to know about its own relays —
  # a hosted offering, or an internal runbook for a self-hosted one. The page
  # links to the iroh project either way; this is the deployment's own page,
  # so it is a setting rather than a URL in the source.
  org_iroh_endpoints_info_url: System.get_env("ORG_IROH_ENDPOINTS_INFO_URL"),
  # What to call that link. Falls back to the host of the URL above, which is a
  # fair name for a link and one less thing to set.
  org_iroh_endpoints_info_label: System.get_env("ORG_IROH_ENDPOINTS_INFO_LABEL")

##
# Firmware upload backend.
#
if config_env() == :prod do
  firmware_upload = System.get_env("FIRMWARE_UPLOAD_BACKEND", "local")

  case firmware_upload do
    "S3" ->
      config :nerves_hub, NervesHub.Uploads, backend: NervesHub.Uploads.S3
      config :nerves_hub, NervesHub.Uploads.S3, bucket: System.fetch_env!("S3_BUCKET_NAME")
      config :nerves_hub, S3, bucket: System.fetch_env!("S3_BUCKET_NAME")
      config :nerves_hub, firmware_upload: S3

      if System.get_env("S3_ACCESS_KEY_ID") do
        config :ex_aws, :s3,
          access_key_id: System.fetch_env!("S3_ACCESS_KEY_ID"),
          secret_access_key: System.fetch_env!("S3_SECRET_ACCESS_KEY")
      end

      if System.get_env("S3_BUCKET_AS_HOST", "false") == "true" do
        config :nerves_hub, S3,
          presigned_url_opts: [
            virtual_host: true,
            bucket_as_host: true
          ]
      else
        config :nerves_hub, S3, presigned_url_opts: []
      end

      # Hand out download URLs on a hostname of our own, for a CDN or proxy in
      # front of the bucket. Such a proxy forwards the presigned query string
      # but addresses the bucket itself, so the URL is signed for the bucket and
      # only then rewritten. See `NervesHub.Uploads.DownloadHost`.
      if download_host = System.get_env("S3_DOWNLOAD_HOST") do
        if System.get_env("S3_BUCKET_AS_HOST", "false") == "true" do
          raise """
          S3_DOWNLOAD_HOST and S3_BUCKET_AS_HOST cannot both be set.

          S3_BUCKET_AS_HOST signs for the bucket name as the hostname, which is
          not what a proxy in front of the bucket sends upstream, so every
          download would fail with SignatureDoesNotMatch. Use one or the other.
          """
        end

        config :nerves_hub, :s3_download_host, download_host
      end

      config :ex_aws, :s3, bucket: System.fetch_env!("S3_BUCKET_NAME")

      if region = System.get_env("S3_REGION") do
        config :ex_aws, :s3, region: region
      end

      if s3_host = System.get_env("S3_HOST") do
        config :ex_aws, :s3, host: s3_host
      end

      # hackney negotiates HTTP/2 with any endpoint that offers it, and its
      # HTTP/2 client is still new, so S3 requests stay on HTTP/1.1 unless a
      # deployment opts in. Setting :hackney_opts replaces ExAws's defaults,
      # which is why its 30 second receive timeout is repeated here.
      s3_http_protocols =
        if System.get_env("S3_HTTP2_ENABLED", "false") == "true" do
          [:http2, :http1]
        else
          [:http1]
        end

      config :ex_aws, :hackney_opts,
        recv_timeout: to_timeout(second: 30),
        protocols: s3_http_protocols

      config :ex_aws,
        json_codec: Jason

    "local" ->
      local_path = System.get_env("FIRMWARE_UPLOAD_PATH")

      config :nerves_hub, NervesHub.Firmwares.Upload.File,
        enabled: true,
        public_path: "/firmware",
        local_path: local_path

      config :nerves_hub, NervesHub.Uploads, backend: NervesHub.Uploads.File

      config :nerves_hub, NervesHub.Uploads.File,
        enabled: true,
        local_path: local_path,
        public_path: "/uploads"

      config :nerves_hub, firmware_upload: NervesHub.Firmwares.Upload.File

    other ->
      raise """
      unsupported firmware backend \"#{other}\"
      only \"local\" and \"S3\" available for selection
      """
  end
end

# Set a default max archive upload size of 200MB for all environments
config :nerves_hub, NervesHub.Uploads,
  max_size: System.get_env("ARCHIVE_UPLOAD_MAX_SIZE", "200000000") |> String.to_integer()

# Set a default max firmware upload size of 200MB for all environments
config :nerves_hub, Upload, max_size: System.get_env("FIRMWARE_UPLOAD_MAX_SIZE", "200000000") |> String.to_integer()

# Whether devices can send files to this instance. Off until it's set, since the
# size, the checksum and a file being written once are enforced by storage, and
# not every S3-compatible service does. `NervesHub.Uploads.check_signed_uploads/0`
# tests the one that's configured.
config :nerves_hub, device_files_enabled: System.get_env("DEVICE_FILES_ENABLED", "false") == "true"

##
# SMTP settings.
#
if config_env() == :prod do
  config :swoosh, local: false

  if System.get_env("SMTP_SERVER") do
    tls_versions =
      System.get_env("SMTP_TLS_VERSIONS", "")
      |> String.split(",")
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&String.to_atom/1)

    tls_opts = if Enum.any?(tls_versions), do: [versions: tls_versions], else: []

    config :nerves_hub, NervesHub.SwooshMailer,
      adapter: SMTP,
      relay: System.fetch_env!("SMTP_SERVER"),
      port: System.fetch_env!("SMTP_PORT") |> String.to_integer(),
      username: System.fetch_env!("SMTP_USERNAME"),
      password: System.fetch_env!("SMTP_PASSWORD"),
      auth: :always,
      ssl: System.get_env("SMTP_SSL", "false") == "true",
      tls: :always,
      tls_options:
        [
          verify: :verify_peer,
          cacerts: :public_key.cacerts_get(),
          depth: 99,
          server_name_indication: String.to_charlist(System.get_env("SMTP_SERVER")),
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ] ++ tls_opts,
      retries: 1
  end
end

config :opentelemetry, :resource, service: %{name: nerves_hub_app}

config :sentry,
  dsn: System.get_env("SENTRY_DSN_URL"),
  environment_name: System.get_env("DEPLOY_ENV", to_string(config_env())),
  before_send: {NervesHubWeb.SentryEventFilter, :filter_non_500},
  release: "nerves_hub@#{Application.spec(:nerves_hub, :vsn)}",
  before_send_log: fn log_event ->
    updated_attributes = Map.put(log_event.attributes, :nerves_hub_app, nerves_hub_app)
    %{log_event | attributes: updated_attributes}
  end,
  logs: [
    # Structured logs are sent only when a level is set; nil leaves them off.
    level: if(System.get_env("SENTRY_ENABLE_LOGGING", "false") == "true", do: :info),
    metadata: :all
  ],
  tags: %{
    app: nerves_hub_app
  },
  integrations: [
    oban: [
      # Capture errors:
      capture_errors: true,
      # Report some workers' errors on their final attempt only
      should_report_error_callback: &SentryFilter.report_error?/2,
      # Monitor cron jobs:
      cron: [enabled: true]
    ]
  ]

cond do
  System.get_env("SENTRY_ENABLE_TRACING", "false") == "true" ->
    tracing_rate = fn name, default ->
      value = System.get_env(name, default)

      case Float.parse(value) do
        {rate, ""} when rate >= 0.0 and rate <= 1.0 -> rate
        _ -> raise "#{name} must be a number from 0 to 1, got #{inspect(value)}"
      end
    end

    config :nerves_hub, TracesSampler,
      requests: tracing_rate.("SENTRY_REQUEST_TRACING_RATE", "1.0"),
      jobs: tracing_rate.("SENTRY_JOB_TRACING_RATE", "1.0"),
      default: tracing_rate.("SENTRY_TRACING_RATE", "0.05")

    config :opentelemetry, sampler: {SentrySampler, []}
    config :opentelemetry, span_processor: {SpanProcessor, []}

    config :sentry, traces_sampler: &TracesSampler.sample_rate/1

  otlp_endpoint = System.get_env("OTLP_ENDPOINT") ->
    otlp_sampler_ratio =
      if ratio = System.get_env("OTLP_SAMPLER_RATIO") do
        String.to_float(ratio)
      end

    otlp_headers =
      if auth_header = System.get_env("OTLP_AUTH_HEADER") do
        [{auth_header, System.get_env("OTLP_AUTH_HEADER_VALUE")}]
      else
        []
      end

    config :opentelemetry,
      sampler: {:parent_based, %{root: {FilteredSampler, otlp_sampler_ratio}}}

    config :opentelemetry_exporter,
      otlp_protocol: :http_protobuf,
      otlp_endpoint: otlp_endpoint,
      otlp_headers: otlp_headers

  true ->
    config :opentelemetry, traces_exporter: :none
end

if host = System.get_env("STATSD_HOST") do
  config :nerves_hub, :statsd,
    host: System.get_env("STATSD_HOST"),
    port: String.to_integer(System.get_env("STATSD_PORT", "8125"))
end

config :nerves_hub, NervesHub.RateLimit,
  limit: System.get_env("DEVICE_CONNECT_RATE_LIMIT", "100") |> String.to_integer()

config :nerves_hub, :audit_logs,
  enabled: System.get_env("TRUNCATE_AUDIT_LOGS_ENABLED", "false") == "true",
  default_days_kept: String.to_integer(System.get_env("TRUNCATE_AUDIT_LOGS_DEFAULT_DAYS_KEPT", "30"))

config :nerves_hub,
  enable_google_auth: !is_nil(System.get_env("GOOGLE_CLIENT_ID"))

if System.get_env("GOOGLE_CLIENT_ID") do
  config :ueberauth, OAuth,
    client_id: System.get_env("GOOGLE_CLIENT_ID"),
    client_secret: System.get_env("GOOGLE_CLIENT_SECRET")
end
