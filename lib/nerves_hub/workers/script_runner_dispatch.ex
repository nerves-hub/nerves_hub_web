defmodule NervesHub.Workers.ScriptRunnerDispatch do
  @moduledoc """
  Paces one script runner, so concurrent runs share the fleet rather than queue
  behind each other.

  The `script_runners` queue's own limit caps how many scripts a node runs at
  once, but a queue limit knows nothing about which run a job belongs to: with one
  queue, the run that got there first holds every slot until it is done, and a
  ten-device run queued behind a fifty-thousand-device one waits for all fifty
  thousand. This worker is what makes the share per run.

  One of these exists per active run. Each pass works out the run's share —
  the ceiling divided by the number of runs in flight — inserts jobs for that many
  of its devices, and snoozes. So the number of `script_runners` jobs queued at
  any moment is bounded by the ceiling rather than by the size of the run, which
  is what keeps `oban_jobs` small when a run targets a whole fleet.

  Devices in a pass that are not connected get no job at all: the pass records
  them `:offline` itself, in one statement, since a job would send them nothing.

  Shares are recomputed every pass, so a run starting alongside three others picks
  up its quarter on the next tick without anything being cancelled: devices
  already dispatched are left to finish, since the device is going to answer
  either way and dropping the answer would only lose the output.
  """

  use Oban.Worker,
    queue: :script_runner_dispatch,
    # A pass that fails is worth retrying: unlike the device jobs, nothing has
    # been sent to a device, so retrying only re-reads the queue.
    max_attempts: 5,
    # One dispatcher per run. Without this a retry landing next to a snooze would
    # give a run two pacers, and two pacers means twice the share.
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

  # Used only if the queue is missing from the config, which would mean nothing
  # could run anyway -- the value just keeps the arithmetic sane rather than
  # dividing by a nil.
  @default_ceiling 500

  # Long enough that a pass is cheap next to the 30s a device script can take,
  # short enough that slots freed by finished devices are refilled promptly.
  @snooze_seconds 5

  @doc """
  How many scripts may be in flight on one node.

  Read from the `#{inspect(@queue)}` queue's own configured limit rather than
  kept alongside it: this decides how many jobs are queued and the limit decides
  how many of them run, so two copies of the number could drift into either
  starving the queue or piling up jobs it cannot start.
  """
  @spec ceiling() :: pos_integer()
  def ceiling(), do: ceiling(Application.get_env(:nerves_hub, Oban, []))

  @doc """
  The ceiling a given Oban config implies.

  Takes the config rather than only reading it, so how a queue's limit is
  interpreted can be checked without writing to the application environment.
  `Application.put_env/3` is global while the suite runs tests concurrently, so a
  test that retuned the real config would change the share another test was
  measuring mid-flight.
  """
  @spec ceiling(keyword()) :: pos_integer()
  def ceiling(oban_config) do
    oban_config
    |> Keyword.get(:queues, [])
    |> Keyword.get(@queue)
    |> queue_limit()
  end

  # A queue is configured as either a bare limit or a keyword list carrying one.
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
    # A device left at `:running` by a job that ended without an answer would
    # otherwise hold its place forever, and the run would never finish.
    %{abandoned: abandoned} = ScriptRunners.release_stale_devices(runner.id)

    if abandoned > 0 do
      # One event per device, like the device worker's own: the StatsD metric is a
      # `counter`, which counts events rather than summing `count`.
      for _device <- 1..abandoned//1 do
        :telemetry.execute([:nerves_hub, :script_runners, :device], %{count: 1}, %{status: :abandoned})
      end

      # One event for the lot: a watching page reloads its counts on any of them,
      # rather than reading the payload.
      :ok = ScriptRunners.broadcast_progress(runner.id, :device_finished, %{status: :abandoned})
    end

    case ScriptRunners.unfinished_device_count(runner.id) do
      0 -> finish(runner)
      _unfinished -> dispatch_share(runner)
    end
  end

  defp dispatch_share(runner) do
    runner = ensure_running(runner)

    share = max(1, div(ceiling(), ScriptRunners.active_run_count()))

    # Only the devices this run has out count against its share. Devices being
    # worked on by another node count too, since the share is about the run rather
    # than about this node -- the per-node ceiling is the queue's own business.
    in_flight = ScriptRunners.unfinished_device_count(runner.id) - ScriptRunners.pending_device_count(runner.id)

    claimed = ScriptRunners.claim_pending_devices(runner.id, share - in_flight)
    connected = MapSet.new(ScriptRunners.connected_device_ids(claimed))
    {online, offline} = Enum.split_with(claimed, &MapSet.member?(connected, &1))

    :ok = record_offline(runner, offline)
    :ok = insert_device_jobs(online, runner)

    {:snooze, @snooze_seconds}
  end

  # Settled here, in one statement, rather than given a job each. A job for an
  # offline device sends nothing and only records the outcome, but it still costs
  # four round trips to the database, and a pass is up to a whole share of them
  # at once: on a run of mostly offline devices that burst held the web node's
  # small pool for over a second every pass. The device job keeps its own check,
  # for a device that drops off while its job waits in the queue.
  defp record_offline(_runner, []), do: :ok

  defp record_offline(runner, device_ids) do
    recorded = ScriptRunners.record_offline_devices(runner.id, device_ids)

    # One event per device, like the device worker's own: the StatsD metric is a
    # `counter`, which counts events rather than summing `count`.
    for _device <- 1..recorded//1 do
      :telemetry.execute([:nerves_hub, :script_runners, :device], %{count: 1}, %{status: :offline})
    end

    # One event for the lot: a watching page reloads its counts on any of them,
    # rather than reading the payload.
    :ok = ScriptRunners.broadcast_progress(runner.id, :device_finished, %{status: :offline})
  end

  defp insert_device_jobs([], _runner), do: :ok

  defp insert_device_jobs(device_ids, runner) do
    jobs =
      Enum.map(device_ids, fn device_id ->
        # The script is not carried on the job: `oban_jobs` has a unique btree
        # index over `args`, which caps them at 2704 bytes, and a script of a few
        # KB would make the insert fail. The device worker reads it off the run.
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
