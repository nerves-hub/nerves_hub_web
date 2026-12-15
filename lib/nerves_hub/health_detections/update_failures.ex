defmodule NervesHub.HealthDetections.UpdateFailures do
  @moduledoc """
  A product's failing updates detections as a person sees them
  (`NervesHub.HealthDetections.UpdateFailureDetector` keeps them).

  Every read takes the person's scope and goes through
  `NervesHub.Devices.Visibility.where_visible/2`, so a member who sees only
  some devices sees only theirs.
  """

  import Ecto.Query

  alias NervesHub.Accounts.Scope
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.Visibility
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.UpdateFailureDetector
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  # The most open detections the page lists at once.
  @open_limit 500

  @doc """
  How many failing updates detections are open in `product` on devices
  `scope` sees, for the sidebar and the page's tab.
  """
  @spec open_count(Scope.t(), Product.t()) :: non_neg_integer()
  def open_count(%Scope{} = scope, %Product{} = product) do
    scope
    |> product_query(product)
    |> where([_d, f], is_nil(f.ended_at))
    |> Repo.aggregate(:count)
  end

  @doc """
  The devices with a failing updates detection open in `product` that
  `scope` sees.
  """
  @spec open_device_ids(Scope.t(), Product.t()) :: MapSet.t(pos_integer())
  def open_device_ids(%Scope{} = scope, %Product{} = product) do
    scope
    |> product_query(product)
    |> where([_d, f], is_nil(f.ended_at))
    |> select([d], d.id)
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  The open failing updates detection of each of `device_ids` in `product`
  that `scope` sees, by device, for the devices list and its peek.
  """
  @spec open_for_devices(Scope.t(), Product.t(), [pos_integer()]) :: %{pos_integer() => Detection.t()}
  def open_for_devices(_scope, _product, []), do: %{}

  def open_for_devices(%Scope{} = scope, %Product{} = product, device_ids) when is_list(device_ids) do
    scope
    |> product_query(product)
    |> where([d, f], d.id in ^device_ids and is_nil(f.ended_at))
    |> select([d, f], {d.id, f})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  The firmware the open failing updates detections of `product` that `scope`
  sees were last sent, with how many are failing to reach each, most first:
  `{%{uuid, version}, count}`.
  """
  @spec open_targets(Scope.t(), Product.t()) :: [{%{uuid: String.t(), version: String.t() | nil}, pos_integer()}]
  def open_targets(%Scope{} = scope, %Product{} = product) do
    scope
    |> product_query(product)
    |> where([_d, f], is_nil(f.ended_at))
    |> where([_d, f], not is_nil(fragment("?->'target'->>'uuid'", f.metadata)))
    |> group_by([_d, f], [fragment("?->'target'->>'uuid'", f.metadata), fragment("?->'target'->>'version'", f.metadata)])
    |> select(
      [_d, f],
      {fragment("?->'target'->>'uuid'", f.metadata), fragment("?->'target'->>'version'", f.metadata), count(f.id)}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.map(fn {uuid, rows} ->
      version = rows |> Enum.map(&elem(&1, 1)) |> Enum.find(&is_binary/1)
      {%{uuid: uuid, version: version}, rows |> Enum.map(&elem(&1, 2)) |> Enum.sum()}
    end)
    |> Enum.sort_by(fn {target, count} -> {-count, target.version || target.uuid} end)
  end

  @doc """
  The failing updates detections of `product` that `scope` sees, counted for
  the page's header: open ones confirmed and suspected, and how many ended
  in the day and in the 30 days before `now`, for `target` alone (a
  firmware UUID) where one is given.
  """
  @spec counts(Scope.t(), Product.t(), String.t() | nil, DateTime.t()) :: %{
          confirmed: non_neg_integer(),
          suspected: non_neg_integer(),
          ended_day: non_neg_integer(),
          ended_month: non_neg_integer()
        }
  def counts(%Scope{} = scope, %Product{} = product, target, %DateTime{} = now) do
    day = DateTime.add(now, -1, :day)
    month = DateTime.add(now, -30, :day)

    scope
    |> product_query(product)
    |> where_target(target)
    |> where([_d, f], is_nil(f.ended_at) or f.ended_at >= ^month)
    |> select([_d, f], %{
      confirmed: filter(count(f.id), is_nil(f.ended_at) and f.stage == :confirmed),
      suspected: filter(count(f.id), is_nil(f.ended_at) and f.stage == :suspected),
      ended_day: filter(count(f.id), f.ended_at >= ^day),
      ended_month: filter(count(f.id), f.ended_at >= ^month)
    })
    |> Repo.one()
  end

  @doc """
  The open failing updates detections of `product` that `scope` sees, for
  `target` alone where one is given, each with its device: the confirmed
  first, the most failures in a row at the top, then the suspected, the
  most failures at the top. At most #{@open_limit}.
  """
  @spec list_open(Scope.t(), Product.t(), String.t() | nil) :: [Detection.t()]
  def list_open(%Scope{} = scope, %Product{} = product, target) do
    scope
    |> product_query(product)
    |> where_target(target)
    |> where([_d, f], is_nil(f.ended_at))
    |> order_by([_d, f], asc: f.stage, desc: f.latest, asc: f.started_at, asc: f.id)
    |> limit(@open_limit)
    |> select([d, f], {f, d})
    |> Repo.all()
    |> with_device()
  end

  @doc """
  A page of the failing updates detections of `product` that `scope` sees
  that ended since `since`, newest first, each with its device and who
  dismissed it. `counts/4` gives how many there are.
  """
  @spec list_ended(Scope.t(), Product.t(), String.t() | nil, DateTime.t(), pos_integer(), pos_integer()) ::
          [Detection.t()]
  def list_ended(%Scope{} = scope, %Product{} = product, target, %DateTime{} = since, page_number, page_size) do
    scope
    |> product_query(product)
    |> where_target(target)
    |> where([_d, f], f.ended_at >= ^since)
    |> join(:left, [_d, f], u in assoc(f, :feedback_by))
    |> order_by([_d, f], desc: f.ended_at, desc: f.id)
    |> offset(^((page_number - 1) * page_size))
    |> limit(^page_size)
    |> select([d, f, u], {f, d, u})
    |> Repo.all()
    |> Enum.map(fn {detection, device, user} -> %{detection | device: device, feedback_by: user} end)
  end

  @doc """
  The deployment groups `detections` name (`metadata`'s `"deployment_id"`)
  that are still `product`'s, by ID.
  """
  @spec deployment_groups(Product.t(), [Detection.t()]) :: %{pos_integer() => DeploymentGroup.t()}
  def deployment_groups(%Product{id: product_id}, detections) do
    ids = detections |> Enum.map(&Detection.update_failure(&1).deployment_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    DeploymentGroup
    |> where([g], g.product_id == ^product_id and g.id in ^ids)
    |> Repo.all()
    |> Map.new(&{&1.id, &1})
  end

  @typedoc """
  How a firmware has gone in a deployment group since it was first
  released there: the release that sends it now (its `number`) and when the
  first was made, how many attempts to send it ended, how many of those
  failed, and how many devices took it.
  """
  @type release_stats :: %{
          number: pos_integer(),
          released_at: DateTime.t(),
          attempts: non_neg_integer(),
          failed: non_neg_integer(),
          took: non_neg_integer()
        }

  @doc """
  How each firmware the failing updates detections are updating to has gone
  in the deployment group that sends it, by `{firmware_uuid, deployment_id}`,
  for the Failing updates tab grouped by firmware. A pair whose group has no
  release of the firmware is left out. Counted from `device_update_attempts`
  over every device, so it's only for a member who sees every one.
  """
  @spec release_stats(Product.t(), [{String.t(), pos_integer()}]) :: %{
          {String.t(), pos_integer()} => release_stats()
        }
  def release_stats(_product, []), do: %{}

  def release_stats(%Product{id: product_id}, pairs) when is_list(pairs) do
    pairs = Enum.uniq(pairs)
    group_ids = pairs |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    uuids = pairs |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    DeploymentRelease
    |> join(:inner, [r], g in assoc(r, :deployment_group))
    |> join(:inner, [r], f in assoc(r, :firmware))
    |> where([r, g, f], g.product_id == ^product_id and r.deployment_group_id in ^group_ids and f.uuid in ^uuids)
    |> group_by([r, _g, f], [f.uuid, r.deployment_group_id])
    |> select([r, _g, f], {f.uuid, r.deployment_group_id, max(r.number), min(r.inserted_at)})
    |> Repo.all()
    |> Enum.filter(fn {uuid, group_id, _number, _at} -> {uuid, group_id} in pairs end)
    |> Map.new(fn {uuid, group_id, number, inserted_at} ->
      released_at = DateTime.from_naive!(inserted_at, "Etc/UTC")

      {{uuid, group_id},
       Map.merge(%{number: number, released_at: released_at}, attempts(product_id, uuid, group_id, released_at))}
    end)
  end

  # The attempts to send `uuid` from the group since `since` that ended,
  # counted for `release_stats/2`. An unanswered one still waiting for its
  # device to report is left out, as a declined or put-off one is.
  defp attempts(product_id, uuid, group_id, since) do
    DeviceUpdateAttempt
    |> where([a], a.product_id == ^product_id and a.deployment_id == ^group_id and a.firmware_uuid == ^uuid)
    |> where([a], a.ended_at >= ^since and is_nil(a.pause_ends_at))
    |> where([a], a.status in [:succeeded, :failed, :expired, :abandoned])
    |> select([a], %{
      attempts: count(a.id),
      failed: filter(count(a.id), a.status != :succeeded),
      took: fragment("count(DISTINCT ?) FILTER (WHERE ? = 'succeeded')", a.device_id, a.status)
    })
    |> Repo.one()
  end

  @doc """
  Each device of `product` that failed an update in the `days` before
  `now`, as `{peak, last}`: the most failures it had in a row, and how
  many in a row it has failed since its last success. Read from
  `device_update_attempts` for the Settings tab, which works out from it
  what a number would have suspected and confirmed (`replay/2`). Drawn from
  every device, so it's only for a member who sees every one.
  """
  @spec runs(Product.t(), DateTime.t(), pos_integer()) :: [{pos_integer(), non_neg_integer()}]
  def runs(%Product{id: product_id}, %DateTime{} = now, days \\ 30) do
    since = DateTime.add(now, -days, :day)

    %{rows: rows} =
      Repo.query!(
        """
        WITH attempts AS (
          SELECT
            a.device_id,
            a.status,
            count(*) FILTER (WHERE a.status = 'succeeded')
              OVER (PARTITION BY a.device_id ORDER BY a.ended_at, a.id) AS run
          FROM device_update_attempts AS a
          JOIN devices AS d ON d.id = a.device_id AND d.product_id = a.product_id AND d.deleted_at IS NULL
          WHERE a.product_id = $1
            AND a.ended_at >= $2 AND a.ended_at <= $3
            AND a.pause_ends_at IS NULL
            AND a.status IN ('succeeded', 'failed', 'expired', 'abandoned')
        ),
        runs AS (
          SELECT device_id, run, count(*) FILTER (WHERE status <> 'succeeded') AS failures
          FROM attempts
          GROUP BY device_id, run
        )
        SELECT max(failures), (array_agg(failures ORDER BY run DESC))[1]
        FROM runs
        GROUP BY device_id
        HAVING max(failures) > 0
        """,
        [product_id, since, now]
      )

    Enum.map(rows, fn [peak, last] -> {peak, last} end)
  end

  @doc """
  What `confirm_after` would have made of `runs/3`: how many devices it
  would have only suspected, how many it would have confirmed, and how many
  of those would still be confirmed now.
  """
  @spec replay([{pos_integer(), non_neg_integer()}], pos_integer()) :: %{
          suspected: non_neg_integer(),
          confirmed: non_neg_integer(),
          open: non_neg_integer()
        }
  def replay(runs, confirm_after) do
    Enum.reduce(runs, %{suspected: 0, confirmed: 0, open: 0}, fn {peak, last}, counts ->
      counts
      |> Map.update!(if(peak >= confirm_after, do: :confirmed, else: :suspected), &(&1 + 1))
      |> Map.update!(:open, &if(last >= confirm_after, do: &1 + 1, else: &1))
    end)
  end

  @doc """
  The confirmed failing updates detection each of `runs` is about, by the
  run's key, for the device's Firmware History tab, where each sits under
  the run it's about. `runs` are `NervesHub.Devices.FirmwareHistory` runs,
  newest first.

  A detection is about a run of the firmware it was failing to take that
  it was open during, the newest where there's more than one, and each run
  is about one detection at most. A run that never got as far as being
  confirmed, or that ended before failing updates were kept, has none.
  """
  @spec for_runs(Scope.t(), Device.t(), [
          %{key: String.t(), first_at: DateTime.t(), at: DateTime.t(), target: map() | nil}
        ]) ::
          %{String.t() => Detection.t()}
  def for_runs(_scope, _device, []), do: %{}

  def for_runs(%Scope{} = scope, %Device{} = device, runs) when is_list(runs) do
    from = runs |> Enum.map(& &1.first_at) |> Enum.min(DateTime)
    to = runs |> Enum.map(& &1.at) |> Enum.max(DateTime)

    scope
    |> device_query()
    |> where([d, f], d.id == ^device.id and not is_nil(f.confirmed_at))
    |> where([_d, f], f.started_at <= ^to and (is_nil(f.ended_at) or f.ended_at >= ^from))
    |> join(:left, [_d, f], u in assoc(f, :feedback_by))
    |> order_by([_d, f], desc: f.started_at, desc: f.id)
    |> limit(^length(runs))
    |> select([_d, f, u], {f, u})
    |> Repo.all()
    |> Enum.reduce(%{}, fn {detection, user}, by_run ->
      detection = %{detection | feedback_by: user}

      case Enum.find(runs, &(not is_map_key(by_run, &1.key) and about?(detection, &1))) do
        nil -> by_run
        run -> Map.put(by_run, run.key, detection)
      end
    end)
  end

  defp about?(%Detection{} = detection, %{target: %{uuid: uuid}, first_at: first_at, at: at}) do
    DateTime.compare(detection.started_at, at) != :gt and
      (is_nil(detection.ended_at) or DateTime.compare(detection.ended_at, first_at) != :lt) and
      uuid in targets(detection)
  end

  defp about?(_detection, _run), do: false

  # Every firmware it has counted failures to, the latest included.
  defp targets(%Detection{metadata: metadata}) do
    latest = get_in(metadata, ["target", "uuid"])
    earlier = for %{"uuid" => uuid} <- List.wrap(metadata["targets"]), do: uuid

    Enum.reject([latest | earlier], &is_nil/1)
  end

  # The failing updates detections on devices `scope` sees in `product`,
  # raised in the device's organization. `where_visible/2` needs the device
  # as the first binding.
  defp product_query(scope, %Product{id: product_id}) do
    scope
    |> device_query()
    |> where([_d, f], f.product_id == ^product_id)
  end

  defp device_query(scope) do
    Device
    |> where([d], is_nil(d.deleted_at))
    |> Visibility.where_visible(scope)
    |> join(:inner, [d], f in Detection,
      on:
        f.device_id == d.id and f.org_id == d.org_id and f.kind == :update_failure and
          f.detector == ^UpdateFailureDetector.detector()
    )
  end

  defp where_target(query, nil), do: query
  defp where_target(query, target), do: where(query, [_d, f], fragment("?->'target'->>'uuid'", f.metadata) == ^target)

  defp with_device(rows), do: Enum.map(rows, fn {detection, device} -> %{detection | device: device} end)
end
