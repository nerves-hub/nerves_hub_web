defmodule NervesHub.Workers.ScriptRunnerDispatch do
  @moduledoc """
  Paces one run, so concurrent runs share the `script_runners` queue instead of
  queueing behind each other.

  One of these exists per active run. Each pass claims up to the run's share,
  minus what it already has in flight. The ceiling is split evenly between
  products with active runs, then between each product's runs, so one product
  starting many runs can't crowd out another. The pass records offline devices as
  `:offline` directly, queues a job for each connected one, and snoozes. So queued device jobs are bounded by the
  ceiling, not by run size. Shares are recomputed every pass; devices already out
  are left to finish.
  """

  use Oban.Worker,
    queue: :script_runner_dispatch,
    # Safe to retry: a pass sends nothing to devices.
    max_attempts: 5,
    # One dispatcher per run; two would double its share.
    unique: [
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable],
      keys: [:script_runner_id],
      fields: [:worker, :args]
    ]

  alias NervesHub.Repo
  alias NervesHub.ScriptRunners
  alias NervesHub.ScriptRunners.ScriptRunner
  alias NervesHub.Workers.ScriptRunnerDevice

  @queue :script_runners

  # Only if the queue is missing from config.
  @default_ceiling 500

  # Short next to a device's 30s timeout, so freed slots refill quickly.
  @snooze_seconds 5

  @doc """
  The cluster-wide cap on device scripts in flight across all runs.

  Read from the `#{inspect(@queue)}` queue's limit so the two can't drift apart.
  Oban applies that limit per node, so extra nodes only add headroom.
  """
  @spec ceiling() :: pos_integer()
  def ceiling(), do: ceiling(Application.get_env(:nerves_hub, Oban, []))

  @doc """
  The ceiling a given Oban config implies. Takes the config so tests needn't
  change the global application env.
  """
  @spec ceiling(keyword()) :: pos_integer()
  def ceiling(oban_config) do
    oban_config
    |> Keyword.get(:queues, [])
    |> Keyword.get(@queue)
    |> queue_limit()
  end

  # Bare limit, or a keyword list with `:limit`.
  defp queue_limit(limit) when is_integer(limit) and limit > 0, do: limit
  defp queue_limit(opts) when is_list(opts), do: Keyword.get(opts, :limit, @default_ceiling)
  defp queue_limit(_missing), do: @default_ceiling

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"script_runner_id" => runner_id}}) do
    Logger.metadata(script_runner_id: runner_id)

    case Repo.get(ScriptRunner, runner_id) do
      nil -> {:cancel, "script runner #{runner_id} no longer exists"}
      %ScriptRunner{status: :completed} -> :ok
      runner -> dispatch(runner)
    end
  end

  defp dispatch(runner) do
    # Otherwise a device whose job died would stay `:running` and the run would
    # never finish.
    %{abandoned: abandoned} = ScriptRunners.release_stale_devices(runner.id)

    if abandoned > 0 do
      # One event per device: the StatsD metric is a `counter` of events.
      for _device <- 1..abandoned//1 do
        :telemetry.execute([:nerves_hub, :script_runners, :device], %{count: 1}, %{status: :abandoned})
      end

      # One broadcast for the batch; the run page just recounts.
      :ok = ScriptRunners.broadcast_progress(runner.id, :device_finished, %{status: :abandoned})
    end

    case ScriptRunners.unfinished_device_counts(runner.id) do
      %{pending: 0, running: 0} -> finish(runner)
      %{running: running} -> dispatch_share(runner, running)
    end
  end

  # `in_flight` is the run's `:running` rows, counted cluster-wide.
  defp dispatch_share(runner, in_flight) do
    runner = ensure_running(runner)

    %{products: products, product_runs: product_runs} = ScriptRunners.active_run_counts(runner.product_id)
    share = max(1, ceiling() |> div(products) |> div(product_runs))

    claimed = ScriptRunners.claim_pending_devices(runner.id, share - in_flight)
    connected = MapSet.new(ScriptRunners.sendable_device_ids(runner.id, claimed))
    {online, offline} = Enum.split_with(claimed, &MapSet.member?(connected, &1))

    :ok = record_offline(runner, offline)
    :ok = insert_device_jobs(online, runner)

    {:snooze, @snooze_seconds}
  end

  # A job per offline device would send nothing yet cost ~4 queries, and a pass
  # can hold hundreds, enough to stall the web node's small pool. The device job
  # still checks again, for devices that drop off while queued.
  defp record_offline(_runner, []), do: :ok

  defp record_offline(runner, device_ids) do
    recorded = ScriptRunners.record_offline_devices(runner.id, device_ids)

    # One event per device: the StatsD metric is a `counter` of events.
    for _device <- 1..recorded//1 do
      :telemetry.execute([:nerves_hub, :script_runners, :device], %{count: 1}, %{status: :offline})
    end

    # One broadcast for the batch; the run page just recounts.
    :ok = ScriptRunners.broadcast_progress(runner.id, :device_finished, %{status: :offline})
  end

  defp insert_device_jobs([], _runner), do: :ok

  defp insert_device_jobs(device_ids, runner) do
    jobs =
      Enum.map(device_ids, fn device_id ->
        # No script in args: see `ScriptRunners.script_text/1`.
        ScriptRunnerDevice.new(%{script_runner_id: runner.id, device_id: device_id})
      end)

    _ = Oban.insert_all(jobs)

    :ok
  end

  defp ensure_running(%ScriptRunner{status: :pending} = runner) do
    {:ok, runner} = ScriptRunners.mark_running(runner)
    :ok = ScriptRunners.broadcast_progress(runner.id, :started)

    runner
  end

  defp ensure_running(runner), do: runner

  defp finish(runner) do
    {:ok, _runner} = ScriptRunners.mark_finished(runner)

    :ok = ScriptRunners.broadcast_progress(runner.id, :finished)

    :ok
  end
end
