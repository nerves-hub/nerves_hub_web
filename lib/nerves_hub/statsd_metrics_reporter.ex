defmodule NervesHub.StatsdMetricsReporter do
  import Telemetry.Metrics

  def config() do
    statsd_config = Application.get_env(:nerves_hub, :statsd, [])

    if statsd_config[:host] do
      [
        {TelemetryMetricsStatsd,
         host: statsd_config[:host],
         port: statsd_config[:port],
         formatter: :datadog,
         metrics: metrics(),
         global_tags: [
           env: Application.get_env(:nerves_hub, :deploy_env),
           dyno: Application.get_env(:nerves_hub, :app),
           service: "nerves_hub"
         ]}
      ]
    else
      []
    end
  end

  def metrics() do
    [
      # NervesHub
      counter("nerves_hub.devices.connect.count", tags: [:env, :service]),
      counter("nerves_hub.devices.disconnect.count", tags: [:env, :service]),
      counter("nerves_hub.devices.duplicate_connection", tags: [:env, :service]),
      counter("nerves_hub.devices.stale_connections", tags: [:env, :service]),
      counter("nerves_hub.devices.update.manual.count", tags: [:env, :service]),
      counter("nerves_hub.devices.update.automatic.count", tags: [:env, :service]),
      counter("nerves_hub.devices.update.reopened.count",
        tags: [:env, :service, :within_pause, :lib],
        tag_values: &__MODULE__.client_library_tag/1
      ),
      distribution("nerves_hub.devices.update.reopened.seconds_since_ended", tags: [:env, :service, :within_pause]),
      counter("nerves_hub.devices.update.report_ignored.count",
        tags: [:env, :service, :another_in_progress, :lib],
        tag_values: &__MODULE__.client_library_tag/1
      ),
      counter("nerves_hub.devices.deployment.penalty_box.check.count",
        tags: [:env, :service]
      ),
      counter("nerves_hub.deployments.trigger_update.count", tags: [:env, :service]),
      counter("nerves_hub.deployments.trigger_update.device.count", tags: [:env, :service]),
      counter("nerves_hub.devices.jitp.created.count", tags: [:env, :service]),
      counter("nerves_hub.device_certificates.created.count", tags: [:env, :service]),
      last_value("nerves_hub.devices.online.count", tags: [:env, :service, :node]),
      # Tagged by status, so offline/timed_out/unsupported devices are visible
      # separately from the scripts that actually ran.
      counter("nerves_hub.script_runners.device.count", tags: [:env, :service, :status]),
      counter("nerves_hub.rate_limit.accepted.count", tags: [:env, :service]),
      counter("nerves_hub.rate_limit.pruned.count", tags: [:env, :service]),
      counter("nerves_hub.rate_limit.rejected.count", tags: [:env, :service]),
      counter("nerves_hub.ssl.fail.count", tags: [:env, :service]),
      counter("nerves_hub.ssl.success.count", tags: [:env, :service]),
      counter("nerves_hub.tracker.exception.count", tags: [:env, :service]),
      # General
      counter("phoenix.endpoint.start.count", tags: [:env, :service]),
      summary("phoenix.endpoint.stop.duration",
        tags: [:env, :service],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.stop.duration",
        tags: [:route, :env, :service],
        unit: {:native, :millisecond}
      ),
      counter("nerves_hub.health_evaluation.evaluated.count", tags: [:env, :service, :result]),
      distribution("nerves_hub.health_evaluation.evaluated.wait_time",
        tags: [:env, :service],
        unit: {:native, :millisecond}
      ),
      distribution("nerves_hub.health_evaluation.evaluated.duration",
        tags: [:env, :service],
        unit: {:native, :millisecond}
      ),
      counter("nerves_hub.health_evaluation.dropped.count", tags: [:env, :service]),
      counter("nerves_hub.repo.query.count", tags: [:env, :service]),
      distribution("nerves_hub.repo.query.idle_time",
        tags: [:env, :service],
        unit: {:native, :millisecond}
      ),
      distribution("nerves_hub.repo.query.queue_time",
        tags: [:env, :service],
        unit: {:native, :millisecond}
      ),
      distribution("nerves_hub.repo.query.query_time",
        tags: [:env, :service],
        unit: {:native, :millisecond}
      ),
      distribution("nerves_hub.repo.query.decode_time",
        tags: [:env, :service],
        unit: {:native, :millisecond}
      ),
      distribution("nerves_hub.repo.query.total_time",
        tags: [:env, :service],
        unit: {:native, :millisecond}
      ),
      summary("vm.memory.total", tags: [:env, :service], unit: {:byte, :kilobyte}),
      summary("vm.total_run_queue_lengths.total", tags: [:env, :service]),
      summary("vm.total_run_queue_lengths.cpu", tags: [:env, :service]),
      summary("vm.total_run_queue_lengths.io", tags: [:env, :service])
    ]
  end

  @doc """
  The metadata of an event tagged with the client library a device connected
  with, `"unknown"` when there was none on record.

  A `custom#` name is whatever the device chose, so they share one tag value.
  The log line keeps the full name.
  """
  @spec client_library_tag(map()) :: map()
  def client_library_tag(metadata) do
    Map.update(metadata, :lib, "unknown", fn
      nil -> "unknown"
      "custom#" <> _name -> "custom"
      lib -> lib
    end)
  end
end
