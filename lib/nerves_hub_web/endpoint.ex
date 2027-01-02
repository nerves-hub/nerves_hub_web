defmodule NervesHubWeb.Endpoint do
  use Sentry.PlugCapture
  use Phoenix.Endpoint, otp_app: :nerves_hub

  alias NervesHub.Helpers.WebsocketConnectionError
  alias NervesHubWeb.Channels.DeviceJSONSerializer
  alias NervesHubWeb.Channels.DeviceMsgPackSerializer
  alias NervesHubWeb.Plugs.CacheRawBody
  alias NervesHubWeb.Plugs.ConfigureUploads
  alias NervesHubWeb.Plugs.ImAlive
  alias NervesHubWeb.Plugs.SignedUploads
  alias Phoenix.LiveDashboard.RequestLogger
  alias Phoenix.LiveView.Socket

  def fetch_signing_salt() do
    Application.get_env(:nerves_hub, __MODULE__)[:live_view][:signing_salt]
  end

  @default_session_cookie_key "_nerves_hub_key"

  # The session cookie's name, from SESSION_COOKIE_KEY. Two NervesHub instances
  # on hosts under a shared parent domain need different names: a browser holding
  # both cookies sends both, the server reads the first, and the one it cannot
  # decrypt leaves the request with no session.
  def session_cookie_key() do
    Application.get_env(:nerves_hub, :session_cookie_key, @default_session_cookie_key)
  end

  # Set SESSION_COOKIE_DOMAIN (e.g. ".example.com") to scope the session cookie
  # to a parent domain so it is shared with nerves_hub_mcp running on a sibling
  # subdomain (SSO). Read per request by runtime_session/2, so this and
  # SESSION_COOKIE_KEY both take effect at boot without recompiling.
  def session_options() do
    [
      store: :cookie,
      key: session_cookie_key(),
      signing_salt: {__MODULE__, :fetch_signing_salt, []}
    ] ++
      case Application.get_env(:nerves_hub, :session_cookie_domain) do
        nil -> []
        domain -> [domain: domain, secure: true]
      end
  end

  defp runtime_session(conn, _opts) do
    config = Plug.Session.init(session_options())
    Plug.Session.call(conn, config)
  end

  plug(ImAlive)

  if Application.compile_env(:nerves_hub, :env) == :prod do
    plug(Plug.SSL, rewrite_on: [:x_forwarded_proto], exclude: ["localhost"])
  end

  socket("/live", Socket, websocket: [connect_info: [session: {__MODULE__, :session_options, []}]])

  socket("/socket", NervesHubWeb.UserSocket, websocket: [connect_info: [session: {__MODULE__, :session_options, []}]])

  socket("/api/socket", NervesHubWeb.APISocket, websocket: true)

  socket("/events-socket", NervesHubWeb.EventStreamSocket, websocket: true)

  socket(
    "/device-socket",
    NervesHubWeb.DeviceSocket,
    websocket: [
      connect_info: [:peer_data, :x_headers, :user_agent],
      compress: true,
      timeout: 180_000,
      fullsweep_after: 0,
      error_handler: {WebsocketConnectionError, :handle_error, []},
      serializer: [{DeviceMsgPackSerializer, "~> 3.0.0"}, {DeviceJSONSerializer, "~> 2.0.0"}]
    ]
  )

  # Serve at "/" the static files from "priv/static" directory.
  #
  # `phx.digest` writes a gzipped copy of each text asset beside it, served to
  # browsers that accept gzip. Not with the code reloader, since a copy left
  # from an earlier digest would shadow the assets the watchers rebuild.
  plug(
    Plug.Static,
    at: "/",
    from: :nerves_hub,
    gzip: not code_reloading?,
    only: ~w(assets css fonts images js favicon.ico robots.txt geo)
  )

  # Ahead of `Plug.Parsers`: a file's body goes to disk, never into memory.
  plug(SignedUploads)
  plug(ConfigureUploads)

  if Mix.env() == :dev do
    plug(Tidewave)
  end

  # Code reloading can be explicitly enabled under the
  # :code_reloader configuration of your endpoint.
  if code_reloading? do
    socket(
      "/phoenix/live_reload/socket",
      Phoenix.LiveReloader.Socket,
      websocket: true
    )

    plug(Phoenix.LiveReloader)
    plug(Phoenix.CodeReloader)
  end

  plug(RequestLogger,
    param_key: "request_logger",
    cookie_key: "request_logger"
  )

  plug(Plug.RequestId)
  plug(Plug.Telemetry, event_prefix: [:phoenix, :endpoint])

  plug(
    Plug.Parsers,
    parsers: [:urlencoded, NervesHubWeb.DynamicConfigMultipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library(),
    # Keeps the raw body of requests to /integrations/, whose signatures cover it.
    body_reader: {CacheRawBody, :read_body, []}
  )

  plug(Sentry.PlugContext)

  plug(Plug.MethodOverride)
  plug(Plug.Head)

  # The session will be stored in the cookie and signed,
  # this means its contents can be read but not tampered with.
  # Set :encryption_salt if you would also like to encrypt it.
  plug(:runtime_session)

  plug(NervesHubWeb.Router)
end
