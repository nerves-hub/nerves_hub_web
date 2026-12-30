defmodule NervesHubWeb.Router do
  use NervesHubWeb, :router

  import NervesHubWeb.Auth
  import Oban.Web.Router
  import Phoenix.LiveDashboard.Router

  alias Live.Account.SlackLink
  alias Live.Account.TwoFactor
  alias Live.DeploymentGroups.Workflow
  alias Live.Org.CertificateAuthorities
  alias Live.Org.Delete
  alias Live.Org.Integrations
  alias Live.Org.IrohEndpoints
  alias Live.Org.Roles
  alias Live.Org.Settings
  alias Live.Org.Show
  alias Live.Org.SigningKeys
  alias Live.Org.Users
  alias Live.Orgs.Index
  alias Live.Orgs.New
  alias Live.Product.ApiKeys
  alias Live.Product.ComponentModel
  alias Live.Product.Components
  alias Live.Product.ErrorGroup
  alias Live.Product.Errors
  alias Live.Product.HealthSignals
  alias Live.Product.Insights
  alias Live.Product.Notifications
  alias Live.Status.Anomalies
  alias Live.SupportScripts.Edit
  alias NervesHub.Telemetry.LiveViewTrace
  alias NervesHubWeb.API.Plugs.Device
  alias NervesHubWeb.API.Plugs.FetchCurrentScope
  alias NervesHubWeb.API.Plugs.Product
  alias NervesHubWeb.API.Plugs.RequireAuthenticatedUser
  alias NervesHubWeb.API.Plugs.RequireAuthenticatedUserOrApiKey
  alias NervesHubWeb.API.UI
  alias NervesHubWeb.Integrations.Slack
  alias NervesHubWeb.Integrations.Slack.VerifyRequest
  alias NervesHubWeb.Mounts.CurrentPath
  alias NervesHubWeb.Mounts.EnrichSentryContext
  alias NervesHubWeb.Mounts.PendingInvites
  alias NervesHubWeb.Mounts.RequireServerRole
  alias NervesHubWeb.Mounts.SetUsersTimezone
  alias NervesHubWeb.Plugs.OpenApiSpec
  alias NervesHubWeb.Plugs.PruneDuplicateSessionCookie
  alias NervesHubWeb.Plugs.Redirector
  alias NervesHubWeb.Plugs.ServerAuth
  alias NervesHubWeb.Plugs.SetLocale
  alias NervesHubWeb.Plugs.Timezone
  alias OpenApiSpex.Plug.PutApiSpec
  alias Plug.Swoosh.MailboxPreview

  pipeline :browser do
    plug(:accepts, ["html", "json"])
    plug(PruneDuplicateSessionCookie)
    plug(:fetch_session)
    plug(Timezone)
    plug(:fetch_flash)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {NervesHubWeb.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
    plug(:fetch_current_user)
    plug(:assign_org_to_scope)
    plug(:require_org_two_factor)
    plug(:assign_product_to_scope)
    plug(SetLocale)
  end

  pipeline :api do
    plug(:accepts, ["json", "text"])
    plug(:api_scope)
  end

  # `GET .../devices/export` sends the devices CSV, so it also answers a
  # client that asks for `text/csv`. Its refusals are JSON, as everywhere in
  # the API. Every other API route refuses such a client with a 406 rather
  # than look for a CSV view it doesn't have.
  pipeline :api_csv do
    plug(:accepts, ["csv", "json", "text"])
    plug(:put_format, "json")
    plug(:api_scope)
  end

  pipeline :api_scope do
    plug(PutApiSpec, module: NervesHubWeb.ApiSpec)
    plug(FetchCurrentScope)
    plug(:assign_org_to_scope)
    plug(:require_org_two_factor, :api)
    plug(:assign_product_to_scope)
  end

  pipeline :api_require_authenticated_user do
    plug(RequireAuthenticatedUser)
  end

  pipeline :api_require_authenticated_user_or_api_key do
    plug(RequireAuthenticatedUserOrApiKey)
  end

  pipeline :api_product do
    plug(Product)
  end

  pipeline :api_device do
    plug(Device)
  end

  # Requests from Slack: signed rather than authenticated, and without a
  # session or CSRF token.
  pipeline :slack do
    plug(:accepts, ["json"])
    plug(VerifyRequest)
  end

  scope "/api" do
    pipe_through(:api)
    get("/openapi", OpenApiSpec, [])
  end

  # Ahead of the routes below, where `/devices/:identifier` would take it.
  scope("/api/orgs/:org_name/products/:product_name", NervesHubWeb.API, as: :api) do
    pipe_through([:api_csv, :api_require_authenticated_user_or_api_key, :api_product])

    get("/devices/export", DeviceController, :export)
  end

  scope("/api", NervesHubWeb.API, as: :api) do
    pipe_through(:api)

    post("/auth/cli_session", UserController, :cli_session)
    get("/auth/cli_session/:token", UserController, :check_cli_session)

    post("/users/auth", UserController, :auth)
    post("/users/login", UserController, :login)

    scope "/devices/:identifier" do
      pipe_through([:api_require_authenticated_user_or_api_key, :api_device])

      get("/", DeviceController, :show)

      post("/code", DeviceController, :code)
      post("/move", DeviceController, :move)
      post("/reboot", DeviceController, :reboot)
      post("/reconnect", DeviceController, :reconnect)
      post("/upgrade", DeviceController, :upgrade)
      get("/components", DeviceController, :components)
      post("/component_version", DeviceController, :send_component_version)
      delete("/penalty", DeviceController, :penalty)

      get("/scripts", ScriptController, :index)
      post("/scripts/:name_or_id", ScriptController, :send)

      get("/logs", DeviceLogController, :index)
      get("/metrics", DeviceMetricController, :index)
    end

    # A product API key works on these as well as a user API token does.
    # `assign_org_to_scope` and `assign_product_to_scope` keep a key to its own
    # product, and the controllers' permission plugs check its role.
    scope "/orgs/:org_name/products/:product_name" do
      pipe_through([:api_require_authenticated_user_or_api_key, :api_product])

      get("/", ProductController, :show)

      scope "/devices" do
        get("/", DeviceController, :index)
        post("/", DeviceController, :create)
        post("/import", DeviceController, :bulk_import)
        post("/auth", DeviceController, :auth)

        scope "/:identifier" do
          pipe_through([:api_device])

          get("/", DeviceController, :show)
          put("/", DeviceController, :update)
          delete("/", DeviceController, :delete)

          post("/reboot", DeviceController, :reboot)
          post("/reconnect", DeviceController, :reconnect)
          post("/code", DeviceController, :code)
          post("/upgrade", DeviceController, :upgrade)
          get("/components", DeviceController, :components)
          post("/component_version", DeviceController, :send_component_version)
          post("/move", DeviceController, :move)
          delete("/penalty", DeviceController, :penalty)

          scope "/scripts", as: :device do
            post("/:name_or_id", ScriptController, :send)
          end

          scope "/logs" do
            get("/", DeviceLogController, :index)
          end

          scope "/metrics" do
            get("/", DeviceMetricController, :index)
          end

          scope "/network_identities" do
            get("/", NetworkIdentityController, :index)
          end

          scope "/certificates" do
            get("/", DeviceCertificateController, :index)
            get("/:serial", DeviceCertificateController, :show)
            post("/", DeviceCertificateController, :create)
            delete("/:serial", DeviceCertificateController, :delete)
          end

          scope "/shared_secrets" do
            get("/", DeviceSharedSecretController, :index)
            post("/", DeviceSharedSecretController, :create)
            delete("/:key", DeviceSharedSecretController, :delete)
          end
        end
      end

      scope "/firmwares" do
        get("/", FirmwareController, :index)
        get("/:uuid", FirmwareController, :show)
        post("/", FirmwareController, :create)
        delete("/:uuid", FirmwareController, :delete)
        get("/:uuid/download", FirmwareController, :download)
      end

      scope "/errors" do
        get("/", ErrorGroupController, :index)
        get("/:id", ErrorGroupController, :show)
        get("/:id/occurrences", ErrorGroupController, :occurrences)
      end

      scope "/archives" do
        get("/", ArchiveController, :index)
        get("/:uuid", ArchiveController, :show)
        post("/", ArchiveController, :create)
        get("/:uuid/download", ArchiveController, :download)
      end

      scope "/component_artifacts" do
        get("/", ComponentArtifactController, :index)
        post("/images", ComponentArtifactController, :create_image)
      end

      scope "/deployments" do
        get("/", DeploymentGroupController, :index)
        post("/", DeploymentGroupController, :create)
        get("/:name", DeploymentGroupController, :show)
        put("/:name", DeploymentGroupController, :update)
        delete("/:name", DeploymentGroupController, :delete)

        get("/:name/releases", DeploymentReleaseController, :index)
        post("/:name/releases", DeploymentReleaseController, :create)
        get("/:name/releases/:number", DeploymentReleaseController, :show)
        patch("/:name/releases/:number", DeploymentReleaseController, :update)
      end

      scope "/scripts" do
        get("/", ScriptController, :index)
        get("/:id", ScriptController, :show)
        post("/", ScriptController, :create)
        put("/:id", ScriptController, :update)
        delete("/:id", ScriptController, :delete)
      end
    end

    # Everything else is about a user or a whole organization, or changes the
    # product itself, none of which a key reaches.
    scope "/" do
      pipe_through([:api_require_authenticated_user])

      get("/users/me", UserController, :me)

      scope "/orgs" do
        get("/", OrgController, :index)

        scope "/:org_name" do
          scope "/users" do
            get("/", OrgUserController, :index)
            post("/", OrgUserController, :add)
            post("/invite", OrgUserController, :invite)
            get("/:user_email", OrgUserController, :show)
            put("/:user_email", OrgUserController, :update)
            delete("/:user_email", OrgUserController, :remove)
          end

          scope "/keys" do
            get("/", KeyController, :index)
            post("/", KeyController, :create)
            get("/:name", KeyController, :show)
            delete("/:name", KeyController, :delete)
          end

          scope "/iroh_endpoints" do
            get("/", IrohEndpointController, :index)
            post("/", IrohEndpointController, :create)
            get("/:identifier", IrohEndpointController, :show)
            delete("/:identifier", IrohEndpointController, :delete)
          end

          scope "/webhooks" do
            get("/", WebhookController, :index)
            post("/", WebhookController, :create)
            get("/:id", WebhookController, :show)
            put("/:id", WebhookController, :update)
            patch("/:id", WebhookController, :update)
            delete("/:id", WebhookController, :delete)
            post("/:id/regenerate_secret", WebhookController, :regenerate_secret)
            post("/:id/test", WebhookController, :send_test)
          end

          scope "/ca_certificates" do
            get("/", CACertificateController, :index)
            get("/verification_token", CACertificateController, :verification_token)
            post("/", CACertificateController, :create)
            get("/:serial", CACertificateController, :show)
            delete("/:serial", CACertificateController, :delete)
          end

          scope "/products" do
            get("/", ProductController, :index)
            post("/", ProductController, :create)

            scope "/:product_name" do
              pipe_through([:api_product])

              put("/", ProductController, :update)
              patch("/", ProductController, :update)
              delete("/", ProductController, :delete)
            end
          end
        end
      end
    end
  end

  scope "/api" do
    # Use the default browser stack
    pipe_through(:browser)

    get("/docs", UI, :index)

    get("/swaggerui", Redirector, to: "/api/docs")
  end

  scope "/", NervesHubWeb do
    # Use the default browser stack
    pipe_through(:browser)

    get("/", HomeController, :index)
  end

  scope "/", NervesHubWeb do
    # Only authenticated users can use these routes
    pipe_through([:browser, :require_authenticated_user])

    get("/logout", SessionController, :delete)

    # Behind sign in so only the account that asked for the change can use it
    get("/account/confirm-email/:token", AccountController, :confirm_email)

    # Behind sign in too, so following it ties reading the address's mail to
    # holding the account
    get("/account/verify-email/:token", AccountController, :verify_email)

    # Confirming it's you before a change that needs a recent sign-in
    get("/account/confirm", ConfirmIdentityController, :new)
    post("/account/confirm", ConfirmIdentityController, :create)
    post("/account/confirm/google", ConfirmIdentityController, :google)

    get("/auth/cli", SessionController, :cli)
    post("/auth/cli", SessionController, :cli_code)
    post("/auth/cli/confirm", SessionController, :cli_confirm)
    get("/auth/cli/confirmed", SessionController, :cli_confirmed)
  end

  # Installing the Slack app in a workspace, and linking a person's Slack
  # account: both for somebody signed in.
  scope "/", Slack, as: :slack do
    pipe_through([:browser, :require_authenticated_user])

    # Where Slack sends someone back after they install the app. Slack has
    # one redirect URL for every install, so it names no organization.
    get("/integrations/slack/oauth/callback", OAuthController, :callback)
    # Sign in with Slack, which links a person's Slack account.
    post("/integrations/slack/link/start", OAuthController, :start_link)
    get("/integrations/slack/link/callback", OAuthController, :link_callback)
    post("/org/:org_name/settings/integrations/slack/install", OAuthController, :install)
  end

  # The URLs Slack calls, grouped under /integrations with those of any other
  # chat service that comes later.
  scope "/integrations/slack", Slack, as: :slack do
    pipe_through(:slack)

    post("/events", EventsController, :create)
    post("/interactivity", InteractionsController, :create)
    post("/commands", CommandsController, :create)
  end

  scope "/", NervesHubWeb do
    # Only unauthenticated users can use these routes
    pipe_through([:browser, :redirect_if_user_is_authenticated])

    get("/login", SessionController, :new)
    post("/login", SessionController, :create)
    get("/login/two-factor", SessionController, :two_factor)
    post("/login/two-factor", SessionController, :verify_two_factor)
    post("/login/two-factor/cancel", SessionController, :cancel_two_factor)

    get("/register", AccountController, :new)
    post("/register", AccountController, :create)

    get("/password-reset", PasswordResetController, :new)
    post("/password-reset", PasswordResetController, :create)
  end

  scope "/auth", NervesHubWeb do
    # Signing in with Google, and also where a signed in user goes out to
    # Google from their account page, to confirm it's them or connect it. The
    # controller sends anyone else who is signed in on, as
    # `redirect_if_user_is_authenticated` would.
    pipe_through([:browser])

    get("/:provider", OAuthController, :request)
    get("/:provider/callback", OAuthController, :callback)
  end

  scope "/", NervesHubWeb do
    # Routes driven by a mailed token, plus invites. These have to work whoever
    # holds the session: a signed in visitor may still be unconfirmed, or be
    # finishing something they started in another browser.
    pipe_through([:browser])

    get("/confirm/:token", SessionController, :confirm)

    get("/password-reset/:token", PasswordResetController, :edit)
    put("/password-reset/:token", PasswordResetController, :update)

    get("/invite/:token", AccountController, :invite)
    post("/invite/:token", AccountController, :register_from_invite)
    post("/invite/:token/accept", AccountController, :accept_invite)
    post("/invite/:token/decline", AccountController, :decline_invite)
  end

  scope "/org/:org_name/:product_name", NervesHubWeb do
    pipe_through([:browser, :require_authenticated_user])

    get("/devices/export", ProductController, :devices_export)

    scope "/devices/:identifier" do
      get("/certificate/:serial/download", DeviceController, :download_certificate)
      get("/audit_logs/download", DeviceController, :export_audit_logs)
    end

    get("/archives/:uuid/download", DownloadController, :archive)
    get("/firmware/:uuid/download", DownloadController, :firmware)

    get(
      "/deployment_groups/:name/audit_logs/download",
      DeploymentGroupController,
      :export_audit_logs
    )
  end

  scope "/", NervesHubWeb do
    pipe_through([:browser, :require_authenticated_user])

    live_session :default,
      session: {LiveViewTrace, :session, []},
      on_mount: [
        {NervesHubWeb.Auth, :mount_current_scope},
        # Before the org and product, which need a signed in user: a session
        # whose token has expired or been revoked is sent to log in.
        {NervesHubWeb.Auth, :require_authenticated},
        {NervesHubWeb.Auth, :assign_org_to_scope},
        {NervesHubWeb.Auth, :assign_product_to_scope},
        PendingInvites,
        SetUsersTimezone,
        EnrichSentryContext,
        CurrentPath
      ] do
      live("/account", Live.Account, :profile)
      live("/account/tokens", Live.Account, :tokens)
      live("/account/invitations", Live.Account, :invitations)
      live("/account/delete", Live.Account, :delete)
      live("/account/two-factor", TwoFactor)
      # Where a Slack user confirms which NervesHub account they are. Under
      # /integrations with the rest of Slack, but a page for a signed in person.
      live("/integrations/slack/link", SlackLink)

      live("/orgs", Index)
      live("/orgs/new", New)

      live("/org/:org_name", Show)
      live("/org/:org_name/new", Live.Products.New)
      live("/org/:org_name/settings", Settings)
      live("/org/:org_name/settings/keys", SigningKeys, :index)
      live("/org/:org_name/settings/keys/new", SigningKeys, :new)
      live("/org/:org_name/settings/users", Users, :index)
      live("/org/:org_name/settings/users/invite", Users, :invite)
      live("/org/:org_name/settings/users/:user_id/edit", Users, :edit)
      live("/org/:org_name/settings/roles", Roles, :index)
      live("/org/:org_name/settings/roles/new", Roles, :new)
      live("/org/:org_name/settings/roles/:role", Roles, :show)
      live("/org/:org_name/settings/roles/:role/edit", Roles, :edit)
      # Gated as well as hidden from the sidebar: a hidden link still leaves the
      # URL typeable, so the LiveView refuses to mount when the flag is off.
      live("/org/:org_name/settings/iroh-endpoints", IrohEndpoints)
      live("/org/:org_name/settings/integrations", Integrations)

      live("/org/:org_name/settings/certificates", CertificateAuthorities, :index)
      live("/org/:org_name/settings/certificates/new", CertificateAuthorities, :new)
      live("/org/:org_name/settings/certificates/:serial", CertificateAuthorities, :show)
      live("/org/:org_name/settings/delete", Delete)

      live(
        "/org/:org_name/settings/certificates/:serial/edit",
        CertificateAuthorities,
        :edit
      )

      live("/org/:org_name/:product_name/insights", Insights)
      live("/org/:org_name/:product_name/components", Components)
      live("/org/:org_name/:product_name/components/:namespace/:vendor/:model", ComponentModel)
      live("/org/:org_name/:product_name/health", HealthSignals)
      # The page was Anomalies before it held outliers too.
      live("/org/:org_name/:product_name/anomalies", HealthSignals, :redirect)
      live("/org/:org_name/:product_name/errors", Errors)
      live("/org/:org_name/:product_name/errors/:id", ErrorGroup)
      live("/org/:org_name/:product_name/devices", Live.Devices.Index)
      live("/org/:org_name/:product_name/devices/new", Live.Devices.Index, :new)
      live("/org/:org_name/:product_name/devices/import", Live.Devices.Index, :import)
      live("/org/:org_name/:product_name/devices/:device_identifier", Live.Devices.Show, :details)

      live(
        "/org/:org_name/:product_name/devices/:device_identifier/health",
        Live.Devices.Show,
        :health
      )

      live(
        "/org/:org_name/:product_name/devices/:device_identifier/firmware_history",
        Live.Devices.Show,
        :firmware_history
      )

      live(
        "/org/:org_name/:product_name/devices/:device_identifier/logs",
        Live.Devices.Show,
        :logs
      )

      live(
        "/org/:org_name/:product_name/devices/:device_identifier/errors",
        Live.Devices.Show,
        :errors
      )

      live(
        "/org/:org_name/:product_name/devices/:device_identifier/components",
        Live.Devices.Show,
        :components
      )

      live(
        "/org/:org_name/:product_name/devices/:device_identifier/data_history",
        Live.Devices.Show,
        :data_history
      )

      live(
        "/org/:org_name/:product_name/devices/:device_identifier/activity",
        Live.Devices.Show,
        :activity
      )

      live(
        "/org/:org_name/:product_name/devices/:device_identifier/console",
        Live.Devices.Show,
        :console
      )

      live(
        "/org/:org_name/:product_name/devices/:device_identifier/local_shell",
        Live.Devices.Show,
        :local_shell
      )

      live(
        "/org/:org_name/:product_name/devices/:device_identifier/settings",
        Live.Devices.Show,
        :settings
      )

      live("/org/:org_name/:product_name/firmware", Live.Firmware, :index)
      live("/org/:org_name/:product_name/firmware/:firmware_uuid", Live.Firmware, :show)

      live("/org/:org_name/:product_name/archives", Live.Archives, :index)
      live("/org/:org_name/:product_name/archives/:archive_uuid", Live.Archives, :show)

      live("/org/:org_name/:product_name/deployment_groups", Live.DeploymentGroups.Index)
      live("/org/:org_name/:product_name/deployment_groups/new", Live.DeploymentGroups.New)

      live(
        "/org/:org_name/:product_name/deployment_groups/:name",
        Live.DeploymentGroups.Show,
        :summary
      )

      live(
        "/org/:org_name/:product_name/deployment_groups/:name/releases",
        Live.DeploymentGroups.Show,
        :releases
      )

      live(
        "/org/:org_name/:product_name/deployment_groups/:name/stats",
        Live.DeploymentGroups.Show,
        :stats
      )

      live(
        "/org/:org_name/:product_name/deployment_groups/:name/activity",
        Live.DeploymentGroups.Show,
        :activity
      )

      live(
        "/org/:org_name/:product_name/deployment_groups/:name/settings",
        Live.DeploymentGroups.Show,
        :settings
      )

      live("/org/:org_name/:product_name/deployment_groups/:name/workflow", Workflow)

      live("/org/:org_name/:product_name/scripts", Live.SupportScripts.Index)
      live("/org/:org_name/:product_name/scripts/new", Live.SupportScripts.New)
      live("/org/:org_name/:product_name/scripts/:script_id/edit", Edit)

      live("/org/:org_name/:product_name/notifications", Notifications)

      live("/org/:org_name/:product_name/settings", Live.Product.Settings)
      # The old Device health address; old links land on Health signals' Thresholds.
      live("/org/:org_name/:product_name/settings/health", HealthSignals, :thresholds)
      live("/org/:org_name/:product_name/settings/api_keys", ApiKeys)
    end
  end

  # Pages for anyone with a `server_role`, which reach every organization.
  # `ServerAuth` guards the request, and `RequireServerRole` the LiveView's socket.
  scope "/", NervesHubWeb do
    pipe_through([:browser, :require_authenticated_user, ServerAuth])

    live_session :server,
      session: {LiveViewTrace, :session, []},
      on_mount: [
        {NervesHubWeb.Auth, :mount_current_scope},
        {NervesHubWeb.Auth, :require_authenticated},
        RequireServerRole,
        PendingInvites,
        SetUsersTimezone,
        EnrichSentryContext,
        CurrentPath
      ] do
      live("/status/anomalies", Anomalies)
    end
  end

  scope "/" do
    pipe_through([:browser, :require_authenticated_user, ServerAuth])
    live_dashboard("/status/dashboard", metrics: NervesHub.StatsdMetricsReporter)
    oban_dashboard("/status/oban", resolver: ServerAuth)
  end

  if Mix.env() == :dev do
    forward("/mailbox", MailboxPreview)
  end
end
