defmodule NervesHub.Application do
  use Application

  alias NervesHub.Analytics.Buffer
  alias NervesHub.DeviceLink.Handlers
  alias NervesHub.Devices.DeviceAlarmHistory
  alias NervesHub.Devices.DeviceComponentHistory
  alias NervesHub.Devices.DeviceComponentReading
  alias NervesHub.Devices.DeviceConnectionHistory
  alias NervesHub.Devices.DeviceConnectionRefusalHistory
  alias NervesHub.Devices.DeviceHealthHistory
  alias NervesHub.Devices.DeviceLocationHistory
  alias NervesHub.Devices.DeviceMessage
  alias NervesHub.Devices.DeviceMetric
  alias NervesHub.Devices.DeviceUpdateHistory
  alias NervesHub.Devices.HealthEvaluation.Queue, as: HealthEvaluationQueue
  alias NervesHub.Devices.LogLine
  alias NervesHub.Devices.MetricKeys.Cache, as: MetricKeysCache
  alias NervesHub.DeviceTLS.Reloader
  alias NervesHub.ErrorReports.ErrorReport
  alias NervesHub.ErrorReports.GroupBuffer
  alias NervesHub.ManagedDeployments.OrchestratorRegistration
  alias NervesHub.PlugAttack.Storage, as: PlugAttackStorage
  alias NervesHub.Products.HealthProfiles.Cache
  alias NervesHub.ProxyProtocol.Peers
  alias NervesHub.RateLimit.Alarms, as: AlarmsLimit
  alias NervesHub.RateLimit.Components, as: ComponentsLimit
  alias NervesHub.RateLimit.ConnectionRefusals, as: ConnectionRefusalsLimit
  alias NervesHub.RateLimit.DeviceMetadata, as: DeviceMetadataLimit
  alias NervesHub.RateLimit.ErrorReports, as: ErrorReportLimit
  alias NervesHub.RateLimit.LogLines
  alias NervesHub.RateLimit.Metrics, as: MetricsLimit
  alias NervesHub.RateLimit.UpdateReports, as: UpdateReportsLimit
  alias NervesHub.Telemetry.ComponentTrace
  alias NervesHub.Telemetry.Customizations
  alias NervesHub.Telemetry.LiveViewTrace
  alias NervesHubWeb.Integrations.Slack.Socket
  alias OpenTelemetry.SemConv.Incubating.DBAttributes
  alias PlugAttack.Storage.Ets, as: PlugAttackEts

  require Logger

  def start(_type, _args) do
    if Application.get_env(:nerves_hub, :maintenance_mode) do
      start_maintenance_mode()
    else
      start_platform()
    end
  end

  # The whole platform is down on purpose, usually because what it depends on is
  # being worked on. So nothing here may reach for Postgres, ClickHouse or the rest
  # of the cluster, or a node would crash at boot instead of showing the page.
  defp start_maintenance_mode() do
    _ = setup_logging()

    Logger.warning("MAINTENANCE_MODE is set: serving only the maintenance page")

    Supervisor.start_link([NervesHubWeb.MaintenanceEndpoint], strategy: :one_for_one, name: NervesHub.Supervisor)
  end

  defp start_platform() do
    case System.cmd("fwup", ["--version"], env: []) do
      {_, 0} ->
        Logger.debug("fwup was found")

      _ ->
        raise "fwup could not be found in the $PATH. This is a requirement of NervesHubWeb and cannot start otherwise"
    end

    setup_open_telemetry()
    _ = setup_logging()

    children =
      [{Finch, name: Swoosh.Finch}] ++
        ecto_migrations() ++
        NervesHub.StatsdMetricsReporter.config() ++
        [
          NervesHub.MetricsPoller.child_spec(),
          NervesHub.RateLimit,
          # Holds the address each PROXY header gave until its connection
          # closes. Must be running before the device endpoint accepts anything
          # behind a balancer.
          Peers
        ] ++
        ecto_repos() ++
        [
          {Phoenix.PubSub, name: NervesHub.PubSub},
          # Reads the profile every metric report needs; see the module for why
          # this cache is not the state health evaluation does without.
          Cache,
          # The metric names each product holds, read on every metric report
          # that carries a name outside the default set.
          MetricKeysCache,
          # Answers "does anyone want this event?" on every device event.
          NervesHub.Integrations.Cache,
          # Where `NervesHubWeb.Plugs.Attack` keeps its counts.
          {PlugAttackEts, name: PlugAttackStorage, clean_period: 60_000},
          NervesHub.GroupSupervisor,
          {Cluster.Supervisor, [NervesHub.Clustering.topologies()]},
          {Task.Supervisor, name: NervesHub.TaskSupervisor},
          # Runs its evaluations under the task supervisor above, and has to
          # be up before `device_link_handlers()` lets this node take device
          # reports, which queue evaluations here.
          HealthEvaluationQueue,
          {Oban, oban_opts()},
          NervesHubWeb.Presence,
          {LogLines, [clean_period: to_timeout(minute: 5), key_older_than: to_timeout(hour: 1)]},
          {ErrorReportLimit, [clean_period: to_timeout(minute: 5), key_older_than: to_timeout(hour: 1)]},
          {MetricsLimit, [clean_period: to_timeout(minute: 5), key_older_than: to_timeout(hour: 1)]},
          {AlarmsLimit, [clean_period: to_timeout(minute: 5), key_older_than: to_timeout(hour: 1)]},
          {ComponentsLimit, [clean_period: to_timeout(minute: 5), key_older_than: to_timeout(hour: 1)]},
          {UpdateReportsLimit, [clean_period: to_timeout(minute: 5), key_older_than: to_timeout(hour: 1)]},
          {DeviceMetadataLimit, [clean_period: to_timeout(minute: 5), key_older_than: to_timeout(hour: 1)]},
          {ConnectionRefusalsLimit, [clean_period: to_timeout(minute: 5), key_older_than: to_timeout(hour: 1)]}
        ] ++
        analytics_buffers() ++
        device_link_handlers() ++
        deployments_orchestrator(deploy_env()) ++
        slack_sockets(deploy_env()) ++
        device_tls_children() ++
        endpoints(deploy_env())

    opts = [strategy: :one_for_one, name: NervesHub.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp setup_logging() do
    # Sentry attaches its own :sentry_log_handler when it starts with `:logs`
    # set, before ours exists for its duplicate check to find, so remove it here.
    _ = :logger.remove_handler(:sentry_log_handler)

    :ok =
      :logger.add_handler(:sentry_handler, Sentry.LoggerHandler, %{
        config: %{metadata: [:file, :line]}
      })

    :ok =
      :logger.add_primary_filter(:filter_ssl_handshake, {&NervesHub.Logger.ssl_log_filter/2, []})

    NervesHub.Logger.attach()
  end

  # Every node needs the scope so it can read who the handlers are; only nodes
  # carrying the platform stack join as one. Device nodes hold connections and
  # dispatch locally today, so joining would be harmless — but saying so here
  # keeps the handler pool an explicit decision rather than an accident.
  defp device_link_handlers() do
    scope = [Handlers.scope_spec()]

    case Application.get_env(:nerves_hub, :app) do
      "device" -> scope
      _ -> scope ++ [Handlers]
    end
  end

  defp setup_open_telemetry() do
    if System.get_env("ECTO_IPV6") do
      :ok = :httpc.set_option(:ipfamily, :inet6fb4)
    end

    :ok = Customizations.setup()

    # Before `OpentelemetryPhoenix`: its mount span has to find the page's
    # trace already in place, and each LiveView callback's span has to still be
    # current when `ComponentTrace` keeps it for the render that follows.
    :ok = LiveViewTrace.setup()
    :ok = ComponentTrace.setup()

    :ok = OpentelemetryBandit.setup()
    :ok = OpentelemetryPhoenix.setup(adapter: :bandit)
    :ok = OpentelemetryOban.setup(trace: [:jobs])

    :ok =
      NervesHub.Repo.config()
      |> Keyword.fetch!(:telemetry_prefix)
      |> OpentelemetryEcto.setup(db_statement: :enabled)

    # `opentelemetry_ecto` doesn't recognise the ClickHouse adapter, so it would
    # leave `db.system` off, and Sentry only shows a span as a query with it.
    :ok =
      NervesHub.AnalyticsRepo.config()
      |> Keyword.fetch!(:telemetry_prefix)
      |> OpentelemetryEcto.setup(
        db_statement: :enabled,
        additional_attributes: %{DBAttributes.db_system() => DBAttributes.db_system_values().clickhouse}
      )

    :ok
  end

  def config_change(changed, _new, removed) do
    NervesHubWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp oban_opts() do
    config = Application.fetch_env!(:nerves_hub, Oban)

    case Application.get_env(:nerves_hub, :app) do
      "device" ->
        config
        |> Keyword.put(:queues, [])
        |> Keyword.put(:peer, false)

      _ ->
        config
    end
  end

  defp ecto_migrations() do
    [
      Supervisor.child_spec(
        {Ecto.Migrator,
         repos: [NervesHub.Repo], skip: Application.get_env(:nerves_hub, :database_auto_migrator) != true},
        id: :repo_migrator
      ),
      Supervisor.child_spec(
        {Ecto.Migrator,
         repos: [NervesHub.AnalyticsRepo], skip: Application.get_env(:nerves_hub, :analytics_auto_migrator) != true},
        id: :analytics_repo_migrator
      )
    ]
  end

  # Batches the fleet-scale analytics write paths. Only started where there
  # is a ClickHouse to write to - callers no-op on the same `:analytics_enabled`
  # flag.
  defp analytics_buffers() do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      opts = Application.get_env(:nerves_hub, :analytics_buffer, [])

      [
        Buffer.child_spec([schema: DeviceConnectionHistory] ++ opts),
        Buffer.child_spec([schema: DeviceConnectionRefusalHistory] ++ opts),
        Buffer.child_spec([schema: DeviceMessage] ++ opts),
        Buffer.child_spec([schema: LogLine] ++ opts),
        Buffer.child_spec([schema: ErrorReport] ++ opts),
        Buffer.child_spec([schema: DeviceMetric] ++ opts),
        Buffer.child_spec([schema: DeviceAlarmHistory] ++ opts),
        Buffer.child_spec([schema: DeviceComponentHistory] ++ opts),
        Buffer.child_spec([schema: DeviceComponentReading] ++ opts),
        Buffer.child_spec([schema: DeviceHealthHistory] ++ opts),
        Buffer.child_spec([schema: DeviceLocationHistory] ++ opts),
        Buffer.child_spec([schema: DeviceUpdateHistory] ++ opts),
        # Writes PostgreSQL, not ClickHouse, and is here anyway: it is the other
        # half of the same write path, and the extension that feeds it is gated
        # on the same flag. Started without a ClickHouse to pair with, it would
        # only ever count occurrences nothing recorded.
        GroupBuffer.child_spec([])
      ]
    else
      []
    end
  end

  defp ecto_repos() do
    [NervesHub.Repo] ++
      if Application.get_env(:nerves_hub, :analytics_enabled) do
        [NervesHub.AnalyticsRepo]
      else
        []
      end
  end

  defp deployments_orchestrator("test"), do: []

  # Only run the `ProcessHub` supervisor on the `web` or `all` nodes only.
  defp deployments_orchestrator(_) do
    case Application.get_env(:nerves_hub, :app) do
      "device" ->
        []

      _ ->
        [
          ProcessHub.child_spec(%ProcessHub{hub_id: :deployment_orchestrators}),
          OrchestratorRegistration
        ]
    end
  end

  # Socket Mode connections to Slack, for an instance Slack cannot reach. On
  # web nodes, which run what Slack's events, clicks and commands lead to.
  defp slack_sockets("test"), do: []

  defp slack_sockets(_) do
    case Application.get_env(:nerves_hub, :app) do
      "device" -> []
      _ -> Socket.child_specs()
    end
  end

  # Only when the device endpoint's keypair comes from a TLS provider in the
  # cluster. Ahead of the endpoint, which cannot listen until the reloader has
  # one in place.
  defp device_tls_children() do
    case Application.get_env(:nerves_hub, Reloader) do
      nil ->
        []

      opts ->
        [
          NervesHub.DeviceTLS.Cluster,
          {Reloader, opts}
        ]
    end
  end

  defp endpoints("test") do
    [
      NervesHubWeb.DeviceEndpoint,
      NervesHubWeb.Endpoint
    ]
  end

  defp endpoints(_) do
    case Application.get_env(:nerves_hub, :app) do
      "all" ->
        [
          NervesHubWeb.DeviceEndpoint,
          NervesHubWeb.Endpoint
        ]

      "device" ->
        [
          NervesHubWeb.DeviceEndpoint,
          NervesHubWeb.HealthCheckEndpoint
        ]

      "web" ->
        [NervesHubWeb.Endpoint]
    end
  end

  defp deploy_env(), do: Application.get_env(:nerves_hub, :deploy_env)
end
