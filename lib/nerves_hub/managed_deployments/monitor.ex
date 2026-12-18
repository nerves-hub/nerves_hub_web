defmodule NervesHub.ManagedDeployments.Monitor do
  @moduledoc """
  What a workflow's `monitor` step sees: the devices earlier steps updated,
  and whether each has got worse since.

  A monitor step updates nothing. It starts once the steps before it are
  done, watches for its `duration_minutes`, and completes when that's over,
  unless `failure_tolerance` of the devices it watches get worse first, which
  fails it and stops the workflow (`NervesHub.ManagedDeployments.Orchestrator.WorkflowCoordinator`).

  ## Which devices it watches

  The devices the release's earlier `update_devices` steps claimed, or with
  `watch: :previous_step` only the last one's, that are still in the group.
  A step that finished had every device it claimed on the release's
  firmware, and a skipped one gave its claims up, so each of these took the
  update. A device with a required release to take first is left out, as the
  steps leave it out (`Workflows.exclude_devices_needing_required_release/2`).

  ## Getting worse

  Each device is one of these, checked in this order:

    * `:worse` - it went back to other firmware (reverted), it dropped off
      after its update and hasn't been back for an hour (gone quiet), or its
      health status is at the step's `level` or worse. With
      `compare_to_before`, the status counts only when it's worse than the
      device's status when the update was sent (`health_status_before` on its
      update attempt), so a device that was Unhealthy before and still is
      doesn't count. Reverting and going quiet count either way. A device
      asleep isn't quiet until an hour after it said it would wake.
    * `:better` - its status is better than before its update.
    * `:not_counted` - it's Warning or Unhealthy, but that doesn't count.
    * `:same` - none of these.

  The status is the device's current one (`device_health`), so dismissing
  the detection behind it takes the device off the count, and so does it
  recovering. A device whose status from before isn't known (its update was
  sent before this was kept) is compared as if it was Healthy.

  Everything here is read from Postgres in one query, however many devices
  the step watches.
  """

  import Ecto.Query

  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.DisconnectReason
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Status
  alias NervesHub.ManagedDeployments
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentWorkflowStep
  alias NervesHub.ManagedDeployments.Workflows
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  @join_table "deployment_workflow_steps_devices"

  # How long a device that dropped off after its update has to be gone to
  # count. A reboot onto new firmware drops the connection too, and a device
  # that's back within the hour was only restarting.
  @quiet_after_minutes 60

  @verdicts %{"worse" => :worse, "better" => :better, "not_counted" => :not_counted, "same" => :same}

  @typedoc "Where a watched device stands; see the moduledoc."
  @type verdict() :: :worse | :better | :not_counted | :same

  @typedoc "Why a device that got worse counts."
  @type reason() :: :reverted | :quiet | :unhealthy | :warning

  @typedoc """
  How many devices a monitor step watches, and how many are in each verdict.
  `reasons` breaks `worse` down by why each counts.
  """
  @type summary() :: %{
          watched: non_neg_integer(),
          worse: non_neg_integer(),
          better: non_neg_integer(),
          not_counted: non_neg_integer(),
          same: non_neg_integer(),
          reasons: %{reason() => non_neg_integer()}
        }

  @typedoc "A watched device, as `devices/5` reads it."
  @type row() :: %{
          device_id: pos_integer(),
          identifier: String.t(),
          firmware_version: String.t() | nil,
          verdict: verdict(),
          reason: reason() | nil,
          before: atom(),
          status: atom(),
          health: map() | nil,
          updated_at: DateTime.t() | nil,
          changed_at: DateTime.t() | nil,
          disconnected_at: DateTime.t() | nil
        }

  @doc """
  Whether anything in `product` can make a device's health status reach
  `level`: a kind of detection the product has on that counts as `level` or
  worse (`NervesHub.HealthDetections.Status.counting/1`). When nothing can, a
  monitor step at that level only catches devices that revert or go quiet.
  """
  @spec anything_counts?(Product.t(), :unhealthy | :warning) :: boolean()
  def anything_counts?(%Product{} = product, level) do
    counting = Status.counting(product)
    reaches = if level == :warning, do: [:warning, :unhealthy], else: [:unhealthy]

    product
    |> counted_levels(counting)
    |> Enum.any?(&(&1 in reaches))
  end

  # What each kind of detection the product has on counts as.
  defp counted_levels(product, counting) do
    alarms = counting.alarms

    Enum.concat([
      if(product.extensions.health, do: [counting.threshold_alert, counting.threshold_warning], else: []),
      if(HealthDetections.available?() and product.flapping.enabled, do: [counting.flapping], else: []),
      if(HealthDetections.update_failures(product).enabled, do: [counting.update_failure], else: []),
      [counting.anomaly, counting.outlier],
      if(product.extensions.alarms,
        do: [alarms.default | for(rule <- alarms.rules, !rule.ignore, do: rule.counts_as)],
        else: []
      )
    ])
  end

  @doc """
  The update steps a monitor step watches the devices of, in order: every
  `update_devices` step before it, or with `watch: :previous_step` the last
  of them.
  """
  @spec watched_steps(DeploymentWorkflowStep.t(), [DeploymentWorkflowStep.t()]) :: [DeploymentWorkflowStep.t()]
  def watched_steps(%DeploymentWorkflowStep{type: :monitor} = step, steps) do
    earlier =
      steps
      |> Enum.filter(&(&1.number < step.number and &1.type == :update_devices))
      |> Enum.sort_by(& &1.number)

    case step.monitor do
      %{watch: :previous_step} -> earlier |> List.last() |> List.wrap()
      _all_updated -> earlier
    end
  end

  @doc """
  When a started monitor step's watch began and when it ends, or nil for
  one not started. A retried step starts a new watch.
  """
  @spec window(DeploymentWorkflowStep.t()) :: {DateTime.t(), DateTime.t()} | nil
  def window(%DeploymentWorkflowStep{type: :monitor, started_at: %NaiveDateTime{} = started_at, monitor: monitor}) do
    started_at = DateTime.from_naive!(started_at, "Etc/UTC")
    {started_at, DateTime.add(started_at, monitor.duration_minutes, :minute)}
  end

  def window(%DeploymentWorkflowStep{}), do: nil

  @doc "Whether a started monitor step has watched for as long as it means to."
  @spec over?(DeploymentWorkflowStep.t(), DateTime.t()) :: boolean()
  def over?(step, now \\ DateTime.utc_now()) do
    case window(step) do
      {_started_at, ends_at} -> DateTime.compare(now, ends_at) != :lt
      nil -> false
    end
  end

  @doc """
  Whether `summary` has as many devices worse as the step's
  `failure_tolerance` allows, which stops it.
  """
  @spec stops?(DeploymentWorkflowStep.t(), summary()) :: boolean()
  def stops?(%DeploymentWorkflowStep{type: :monitor} = step, summary) do
    limit = Workflows.failure_limit(step, summary.watched)
    limit != :never and summary.watched > 0 and summary.worse >= limit
  end

  @doc """
  How many of the devices a stopped step watches are worse now, when that's
  still enough to stop it, or nil.

  Watching again (`Workflows.retry_step/4`) judges the same devices on their
  status now, so while this is a number the step would stop again on the
  orchestrator's next pass. A device comes off the count when it recovers,
  comes back online, runs the release's firmware again, or has what's behind
  its status dismissed.
  """
  @spec still_stopped(DeploymentGroup.t(), DeploymentWorkflowStep.t()) :: pos_integer() | nil
  def still_stopped(%DeploymentGroup{} = deployment_group, %DeploymentWorkflowStep{type: :monitor} = step) do
    deployment_group = ManagedDeployments.load_current_release(deployment_group)
    summary = summary(deployment_group, step, Workflows.release_steps(step.deployment_release_id))

    if stops?(step, summary), do: summary.worse
  end

  @doc """
  How many devices the step watches and how many are in each verdict, in
  one query. `deployment_group` comes with its current release's firmware.
  """
  @spec summary(DeploymentGroup.t(), DeploymentWorkflowStep.t(), [DeploymentWorkflowStep.t()], DateTime.t()) ::
          summary()
  def summary(deployment_group, step, steps, now \\ DateTime.utc_now()) do
    empty = %{watched: 0, worse: 0, better: 0, not_counted: 0, same: 0, reasons: %{}}

    case verdicts_query(deployment_group, step, steps, now) do
      nil ->
        empty

      query ->
        from(v in subquery(query), group_by: [v.verdict, v.reason], select: {v.verdict, v.reason, count()})
        |> Repo.all()
        |> Enum.reduce(empty, &add_to_summary/2)
    end
  end

  defp add_to_summary({verdict, reason, count}, acc) do
    verdict = Map.fetch!(@verdicts, verdict)
    acc = %{acc | :watched => acc.watched + count, verdict => Map.fetch!(acc, verdict) + count}

    if verdict == :worse,
      do: update_in(acc.reasons, &Map.update(&1, reason(reason), count, fn n -> n + count end)),
      else: acc
  end

  @doc """
  The watched devices in `verdicts` (every one by default), those that got
  worse first, then better, then the rest, each by identifier, up to
  `limit`.

  Each comes with its status before its update and now, and its health row
  as `NervesHubWeb.Components.DeviceHealth.StatusBadge` reads one, to name
  what drives it. `changed_at` is when it got to where it is: when its
  status began, when it came back on other firmware, or when it dropped off.
  """
  @spec devices(DeploymentGroup.t(), DeploymentWorkflowStep.t(), [DeploymentWorkflowStep.t()], keyword()) :: [row()]
  def devices(deployment_group, step, steps, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    verdicts = opts |> Keyword.get(:verdicts, Map.values(@verdicts)) |> Enum.map(&Atom.to_string/1)
    limit = Keyword.get(opts, :limit, 2_000)

    case verdicts_query(deployment_group, step, steps, now) do
      nil ->
        []

      query ->
        from(v in subquery(query),
          where: v.verdict in ^verdicts,
          order_by: [
            fragment("CASE ? WHEN 'worse' THEN 0 WHEN 'better' THEN 1 WHEN 'not_counted' THEN 2 ELSE 3 END", v.verdict),
            asc: v.identifier
          ],
          limit: ^limit
        )
        |> Repo.all()
        |> Enum.map(&to_row/1)
    end
  end

  defp to_row(row) do
    verdict = Map.fetch!(@verdicts, row.verdict)

    %{
      device_id: row.device_id,
      identifier: row.identifier,
      firmware_version: row.firmware_version,
      verdict: verdict,
      reason: if(verdict == :worse, do: reason(row.reason)),
      before: row.before || :unknown,
      status: row.status || :unknown,
      health: row.status && %{status: row.status, causes: row.causes || [], status_reasons: row.status_reasons},
      updated_at: utc(row.updated_at),
      changed_at: changed_at(row),
      disconnected_at: utc(row.disconnected_at)
    }
  end

  defp changed_at(%{reverted: true} = row), do: utc(row.established_at)
  defp changed_at(%{quiet: true} = row), do: utc(row.disconnected_at)
  defp changed_at(row), do: utc(row.status_since)

  defp utc(nil), do: nil
  defp utc(%DateTime{} = at), do: at
  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  defp reason("reverted"), do: :reverted
  defp reason("quiet"), do: :quiet
  defp reason("unhealthy"), do: :unhealthy
  defp reason("warning"), do: :warning
  # A device counted for a status below the step's level can't be: the
  # verdict needs one at the level or worse.
  defp reason(_other), do: :unhealthy

  # Each watched device with its verdict and why, or nil when the step
  # watches no step's devices.
  defp verdicts_query(deployment_group, step, steps, now) do
    step
    |> watched_steps(steps)
    |> Enum.map(& &1.id)
    |> case do
      [] ->
        nil

      step_ids ->
        level_rank = if step.monitor.level == :warning, do: 1, else: 2

        from(r in subquery(rows_query(deployment_group, step_ids, now)),
          select_merge: %{
            verdict:
              fragment(
                """
                CASE
                  WHEN ? OR ? OR (? >= ? AND (NOT ? OR ? > ?)) THEN 'worse'
                  WHEN ? < ? THEN 'better'
                  WHEN ? >= 1 THEN 'not_counted'
                  ELSE 'same'
                END
                """,
                r.reverted,
                r.quiet,
                r.rank_now,
                ^level_rank,
                ^step.monitor.compare_to_before,
                r.rank_now,
                r.rank_before,
                r.rank_now,
                r.rank_before,
                r.rank_now
              ),
            reason:
              fragment(
                "CASE WHEN ? THEN 'reverted' WHEN ? THEN 'quiet' ELSE coalesce(?, 'unknown') END",
                r.reverted,
                r.quiet,
                r.status
              )
          }
        )
    end
  end

  defp rows_query(deployment_group, step_ids, now) do
    firmware_uuid = deployment_group.current_release.firmware.uuid
    quiet_before = DateTime.add(now, -@quiet_after_minutes, :minute)
    asleep = Enum.map(DisconnectReason.sleep_values(), &Atom.to_string/1)

    # The update each device took, for what it was before and when it took it.
    updates =
      DeviceUpdateAttempt
      |> where([a], a.deployment_id == ^deployment_group.id)
      |> where([a], a.firmware_uuid == ^firmware_uuid and a.status == :succeeded)
      |> distinct([a], a.device_id)
      |> order_by([a], asc: a.device_id, desc: a.ended_at)
      |> select([a], %{device_id: a.device_id, before: a.health_status_before, updated_at: a.ended_at})

    Device
    |> from(as: :device)
    |> join(:inner, [device: d], sd in ^@join_table,
      on: sd.device_id == d.id and sd.deployment_workflow_step_id in ^step_ids,
      as: :step_device
    )
    |> Repo.exclude_deleted()
    |> where([device: d], d.deployment_id == ^deployment_group.id)
    |> Workflows.exclude_devices_needing_required_release(deployment_group)
    |> join(:left, [device: d], h in DeviceHealth, on: h.device_id == d.id, as: :health)
    |> join(:left, [device: d], c in DeviceConnection, on: c.device_id == d.id, as: :connection)
    |> join(:left, [device: d], u in subquery(updates), on: u.device_id == d.id, as: :update)
    |> select([device: d, health: h, connection: c, update: u], %{
      device_id: d.id,
      identifier: d.identifier,
      firmware_version: fragment("? ->> 'version'", d.firmware_metadata),
      status: h.status,
      status_since: h.status_since,
      causes: h.causes,
      status_reasons: h.status_reasons,
      before: u.before,
      updated_at: u.updated_at,
      established_at: c.established_at,
      disconnected_at: c.disconnected_at,
      reverted: fragment("coalesce(? ->> 'uuid', '') <> ?", d.firmware_metadata, ^firmware_uuid),
      quiet:
        fragment(
          """
          coalesce(
            ? = 'disconnected'
            AND ? < ?
            AND (? IS NULL OR ? > ?)
            AND NOT (coalesce(? = ANY(?), false) AND (? IS NULL OR ? > ?)),
            false
          )
          """,
          c.status,
          c.disconnected_at,
          type(^quiet_before, :utc_datetime_usec),
          u.updated_at,
          c.disconnected_at,
          u.updated_at,
          c.disconnected_reason,
          type(^asleep, {:array, :string}),
          c.expected_wake_at,
          c.expected_wake_at,
          type(^quiet_before, :utc_datetime_usec)
        ),
      rank_now: fragment("CASE ? WHEN 'unhealthy' THEN 2 WHEN 'warning' THEN 1 ELSE 0 END", h.status),
      rank_before: fragment("CASE ? WHEN 'unhealthy' THEN 2 WHEN 'warning' THEN 1 ELSE 0 END", u.before)
    })
  end
end
