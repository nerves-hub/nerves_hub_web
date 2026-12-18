defmodule NervesHub.HealthDetections.Status do
  @moduledoc """
  A device's health status, worked out from its detections.

  The status is the worst level among the device's detections that count,
  by what its product says each kind counts as (`HealthStatusSettings`): a
  threshold as soon as it opens, a flapping connection, an anomaly or an
  outlier once confirmed. Anomalies and outliers count only where the
  product's anomalies are on, and outliers only where they're on too. An
  alarm counts once confirmed, as its name's rule says (`AlarmSettings`). With
  nothing counting, the device is Healthy if its last evaluation judged any
  metric and Unknown if not.

  It's kept in `device_health`, with the detections that count (`causes`,
  the one that has counted longest first) and when the status began
  (`status_since`). Whatever changes a detection works the status out again
  in the same transaction, under a lock on the device's health row taken
  before its detections are read: health evaluation as each report arrives
  (`NervesHub.Devices.HealthEvaluation`), and the other detectors and
  dismissals through `update/1`. So whichever writes last has read every
  change before it. Changes to a whole product, such as what counts in it,
  go through `Workers.RefreshHealthStatus`.

  A change is announced once its transaction commits (`announce/1`):
  recorded in the device's health history, sent to the product's
  integrations as `device.health_status_changed` when the status itself
  moved, and broadcast to an open device page. A change saved where the
  caller can't tell when the transaction commits, such as a firmware
  update's outcome, is announced by a job queued in it
  (`announce_after_commit/1`).
  """

  import Ecto.Query

  alias NervesHub.Analytics.Buffer
  alias NervesHub.Anomalies
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceHealth
  alias NervesHub.Devices.DeviceHealthHistory
  alias NervesHub.Extensions.PubSub, as: ExtensionsPubSub
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.HealthStatusSettings
  alias NervesHub.HealthDetections.Names
  alias NervesHub.Insights.Outliers
  alias NervesHub.Integrations
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.Webhooks.Payloads
  alias NervesHub.Workers.AnnounceHealthStatus

  @type status() :: :unknown | :healthy | :warning | :unhealthy

  @typedoc """
  The device whose status is worked out: a device, or a map with its
  `device_id`, `product_id` and `org_id`, such as a connection's
  `NervesHub.DeviceLink.DeviceInfo`.
  """
  @type subject() ::
          Device.t()
          | %{
              required(:device_id) => pos_integer(),
              required(:product_id) => pos_integer(),
              required(:org_id) => pos_integer(),
              optional(atom()) => any()
            }

  @typedoc """
  The device's row as it stood before a change, or `nil` for a device with
  none yet.
  """
  @type previous() ::
          %{status: status(), status_reasons: map() | nil, causes: [map()], metrics_judged: boolean()} | nil

  @typedoc """
  What an evaluation found over the device's thresholds: its reasons, as
  `device_health.status_reasons` keeps them, and whether it judged any
  metric. Anything else keeps what the last evaluation found (`:keep`).
  """
  @type verdict() :: %{status_reasons: map() | nil, metrics_judged: boolean()} | :keep

  @typedoc """
  What each kind counts as in a product, with the kinds its switches leave
  out as `:none`, and its alarm rules in `alarms`.
  """
  @type counting() :: HealthStatusSettings.t()

  @typedoc """
  A change to announce once its transaction commits: the device, the row
  saved, and the status before it.
  """
  @type change() :: {subject(), DeviceHealth.t(), status() | nil}

  @fields [:status, :status_reasons, :causes, :metrics_judged]

  # What a save writes of each row: every field but those the database or
  # the insert fills in.
  @insert_fields DeviceHealth.__schema__(:fields) -- [:id, :inserted_at, :updated_at]

  # Rows per INSERT in `update/2`, each taking one parameter per field, well
  # under PostgreSQL's 65,535.
  @rows_per_write 1_000

  ## Reading

  @doc "The device's health row, read without a lock, or `nil` for a device with none yet."
  @spec current(pos_integer()) :: previous()
  def current(device_id) do
    DeviceHealth
    |> where([h], h.device_id == ^device_id)
    |> select([h], map(h, ^@fields))
    |> Repo.one()
  end

  # The class of the advisory lock that stands in for a device's health row
  # while it has none (`lock_missing/1`). Postgres keeps two-key advisory
  # locks apart from single-key ones, such as `Workers.PerProduct`'s.
  @lock_class 41_660_001

  @doc """
  Locks the device's health row for the rest of the transaction and reads
  it, or `nil` for a device with none yet.

  A device with no row is locked by its id instead (an advisory lock), so
  two writers can't both find no row and each write a status the other
  didn't see. It then holds no row lock while it waits on that one, which
  is what keeps the order `lock_all/1` relies on.
  """
  @spec lock(pos_integer()) :: previous()
  def lock(device_id) do
    case lock_rows([device_id]) do
      [{_device_id, row}] ->
        row

      [] ->
        :ok = lock_missing([device_id])
        [device_id] |> lock_rows() |> Map.new() |> Map.get(device_id)
    end
  end

  @doc """
  Locks the health rows of `device_ids`, in order, for the rest of the
  transaction, and the ids of any without one, as `lock/1` does.

  Whatever changes a detection and then works out status (`update/1`)
  takes these before the detection's own row, as health evaluation does,
  so two of them can't each hold a lock the other waits for. The ids
  without a row are locked before any row is, so no one waits on one of
  those while holding a row another is waiting for.
  """
  @spec lock_all([pos_integer()]) :: :ok
  def lock_all([]), do: :ok

  def lock_all(device_ids) when is_list(device_ids) do
    _previous = device_ids |> Enum.uniq() |> Enum.sort() |> lock_and_read()
    :ok
  end

  # The health rows of `ids` (sorted), locked, by device id. Those with none
  # are locked by id first, then every row is, including one a writer that
  # held such a lock added meanwhile.
  defp lock_and_read(ids) do
    existing = DeviceHealth |> where([h], h.device_id in ^ids) |> select([h], h.device_id) |> Repo.all()
    :ok = lock_missing(ids -- existing)
    ids |> lock_rows() |> Map.new()
  end

  defp lock_rows(device_ids) do
    DeviceHealth
    |> where([h], h.device_id in ^device_ids)
    |> order_by([h], h.device_id)
    |> lock("FOR UPDATE")
    |> select([h], {h.device_id, map(h, ^@fields)})
    |> Repo.all()
  end

  # One lock per device, keyed by the low 32 bits of its id and taken in
  # key order: two devices that share a key only wait on each other. One
  # query takes them all, in the order of the array it's given.
  defp lock_missing([]), do: :ok

  defp lock_missing(device_ids) do
    keys =
      device_ids
      |> Enum.map(fn device_id ->
        <<key::signed-32>> = <<device_id::32>>
        key
      end)
      |> Enum.uniq()
      |> Enum.sort()

    %{num_rows: _locked} =
      Repo.query!("SELECT pg_advisory_xact_lock($1, key) FROM unnest($2::int4[]) AS key", [@lock_class, keys])

    :ok
  end

  @doc """
  The device's detections that can still matter: every open one, and the
  dismissed thresholds whose metric hasn't been back within its warning
  threshold since.
  """
  @spec detections(pos_integer()) :: [Detection.t()]
  def detections(device_id) do
    [device_id] |> detections_query() |> Repo.all()
  end

  defp detections_query(device_ids) do
    Detection
    |> where([f], f.device_id in ^device_ids)
    |> where(
      [f],
      is_nil(f.ended_at) or (f.kind == :threshold and f.end_reason == :dismissed and is_nil(f.cleared_at))
    )
    |> order_by([f], f.id)
  end

  ## Saving

  @doc """
  Whether saving would change nothing: what `detections` and `verdict` give
  the device is what `previous` holds. Reads the product only when a
  detection is open.
  """
  @spec unchanged?(subject(), previous(), [Detection.t()], verdict()) :: boolean()
  def unchanged?(subject, previous, detections, verdict) do
    {_device_id, product_id, _org_id} = ids(subject)
    next(previous, detections, verdict, counting_for(product_id, detections)) == :unchanged
  end

  @doc """
  Works the device's status out from `detections` and saves it, with what
  `verdict` found over its thresholds, unless nothing changed. Runs in the
  transaction that `lock/1` read `previous` in, after its detections were
  written. Returns the change to `announce/1` once it commits, or `nil`.
  """
  @spec save(subject(), previous(), [Detection.t()], verdict()) :: {:ok, change() | nil} | {:error, Ecto.Changeset.t()}
  def save(subject, previous, detections, verdict) do
    {_device_id, product_id, _org_id} = ids(subject)
    write(subject, previous, next(previous, detections, verdict, counting_for(product_id, detections)))
  end

  @doc """
  Works out again the status of each of `device_ids` from its detections,
  after something changed them, in the transaction that changed them.

  Locks their health rows in order (`lock_all/1`), then reads their
  detections, so it waits out an evaluation under way. Returns the changes
  to `announce/1` once the transaction commits. A deleted device is left
  out. Every device whose status changed is saved in one INSERT per 1,000.
  A write that fails raises, rolling the transaction back.

  Each keeps what its last evaluation found over its thresholds, unless
  `verdict` says otherwise: a device that moved to another product starts
  again with nothing judged.
  """
  @spec update([pos_integer()], verdict()) :: [change()]
  def update(device_ids, verdict \\ :keep)

  def update([], _verdict), do: []

  def update(device_ids, verdict) when is_list(device_ids) do
    ids = device_ids |> Enum.uniq() |> Enum.sort()
    previous = lock_and_read(ids)

    devices = Device |> where([d], d.id in ^ids and is_nil(d.deleted_at)) |> Repo.all()
    detections = ids |> detections_query() |> Repo.all() |> Enum.group_by(& &1.device_id)
    counting = products_counting(devices)

    {:ok, changes} =
      devices
      |> Enum.flat_map(fn device ->
        was = previous[device.id]

        case next(was, Map.get(detections, device.id, []), verdict, counting[device.product_id]) do
          :unchanged -> []
          row -> [{device, was, row}]
        end
      end)
      |> write_all()

    changes
  end

  @doc """
  Works out again the status of each of `device_ids`, in a transaction of
  its own, and announces what changed. For a change that has committed.
  """
  @spec refresh([pos_integer()]) :: :ok
  def refresh(device_ids) when is_list(device_ids) do
    {:ok, changes} = Repo.transact(fn -> {:ok, update(device_ids)} end)
    announce(changes)
  end

  @doc """
  The devices of `product_id` whose status could change when what counts
  in it changes: those with a detection open, or one counting toward their
  status.
  """
  @spec product_device_ids(pos_integer()) :: [pos_integer()]
  def product_device_ids(product_id) do
    open =
      from(f in Detection,
        where: f.product_id == ^product_id and is_nil(f.ended_at),
        select: f.device_id
      )

    counting =
      from(h in DeviceHealth,
        join: d in Device,
        on: d.id == h.device_id,
        where: d.product_id == ^product_id and fragment("jsonb_array_length(?) > 0", h.causes),
        select: h.device_id
      )

    open |> union(^counting) |> Repo.all()
  end

  # What saving would write, or `:unchanged`. A device with no row and
  # nothing to say about it gets none.
  defp next(previous, detections, verdict, counting) do
    {status_reasons, metrics_judged} = verdict(verdict, previous)

    {status, causes} =
      detections
      |> Enum.filter(&is_nil(&1.ended_at))
      |> work_out(counting, metrics_judged)

    row = %{status: status, status_reasons: status_reasons, causes: causes, metrics_judged: metrics_judged}

    cond do
      previous == row -> :unchanged
      is_nil(previous) and row == %{row | status: :unknown, status_reasons: nil, causes: []} -> :unchanged
      true -> row
    end
  end

  defp verdict(%{status_reasons: reasons, metrics_judged: judged}, _previous), do: {as_stored(reasons), judged}
  defp verdict(:keep, nil), do: {nil, false}
  defp verdict(:keep, previous), do: {previous.status_reasons, judged?(previous)}

  # Whether the last evaluation judged any metric. A node on an earlier
  # release doesn't set `metrics_judged`, but writes a status other than
  # Unknown only from judged metrics, and no causes. A node on this one writes
  # Healthy only when it judged some, and Warning or Unhealthy with causes.
  defp judged?(%{metrics_judged: true}), do: true
  defp judged?(%{status: :healthy}), do: true
  defp judged?(%{status: status, causes: []}) when status in [:warning, :unhealthy], do: true
  defp judged?(_previous), do: false

  # As the row reads it back, so a verdict that hasn't moved compares equal.
  defp as_stored(nil), do: nil
  defp as_stored(reasons), do: reasons |> Jason.encode!() |> Jason.decode!()

  defp write(_subject, _previous, :unchanged), do: {:ok, nil}

  defp write(subject, previous, row) do
    with {:ok, [change]} <- write_all([{subject, previous, row}]), do: {:ok, change}
  end

  # Saves each `{subject, previous, row}`, in one INSERT per
  # `@rows_per_write`, and returns the changes in the same order, or the
  # first changeset that refused its row, writing none.
  defp write_all([]), do: {:ok, []}

  defp write_all(rows) do
    now = DateTime.utc_now()

    changesets =
      Enum.map(rows, fn {subject, _previous, row} ->
        {device_id, _product_id, _org_id} = ids(subject)
        row |> Map.merge(%{device_id: device_id, status_since: now}) |> DeviceHealth.save()
      end)

    case Enum.find(changesets, &(not &1.valid?)) do
      %Ecto.Changeset{} = refused ->
        {:error, refused}

      nil ->
        saved =
          changesets
          |> Enum.map(fn changeset ->
            changeset
            |> Ecto.Changeset.apply_changes()
            |> Map.take(@insert_fields)
            |> Map.merge(%{inserted_at: now, updated_at: now})
          end)
          |> Enum.chunk_every(@rows_per_write)
          |> Enum.flat_map(fn chunk ->
            {_count, saved} =
              Repo.insert_all(DeviceHealth, chunk,
                on_conflict: replace(),
                conflict_target: [:device_id],
                returning: true
              )

            saved
          end)
          |> Map.new(&{&1.device_id, &1})

        {:ok,
         Enum.map(rows, fn {subject, previous, _row} ->
           {device_id, _product_id, _org_id} = ids(subject)
           {subject, Map.fetch!(saved, device_id), previous && previous.status}
         end)}
    end
  end

  # A status that hasn't moved keeps when it began.
  defp replace() do
    from(h in DeviceHealth,
      update: [
        set: [
          status: fragment("EXCLUDED.status"),
          status_reasons: fragment("EXCLUDED.status_reasons"),
          causes: fragment("EXCLUDED.causes"),
          metrics_judged: fragment("EXCLUDED.metrics_judged"),
          status_since:
            fragment(
              "CASE WHEN ? IS DISTINCT FROM EXCLUDED.status THEN EXCLUDED.status_since ELSE ? END",
              h.status,
              h.status_since
            ),
          updated_at: fragment("EXCLUDED.updated_at")
        ]
      ]
    )
  end

  ## Working it out

  @doc """
  The status `open` detections give a device, and the ones that count, as
  `device_health.causes` keeps them: the one that has counted longest
  first.
  """
  @spec work_out([Detection.t()], counting(), boolean()) :: {status(), [map()]}
  def work_out(open, counting, metrics_judged) do
    causes =
      for detection <- open, level = counts_as(detection, counting), level != :none do
        {counted_since(detection), detection.id, cause(detection, level)}
      end
      |> Enum.sort_by(fn {since, id, _cause} -> {DateTime.to_unix(since), id} end)
      |> Enum.map(fn {_since, _id, cause} -> cause end)

    status =
      cond do
        Enum.any?(causes, &(&1["level"] == "unhealthy")) -> :unhealthy
        causes != [] -> :warning
        metrics_judged -> :healthy
        true -> :unknown
      end

    {status, causes}
  end

  @doc """
  What each kind counts as in `product`: its settings, with anomalies and
  outliers as `:none` where the product's switches leave them out, and its
  alarm rules (`HealthDetections.alarm_settings/1`).
  """
  @spec counting(Product.t()) :: counting()
  def counting(%Product{} = product) do
    settings = HealthDetections.health_status(product)
    anomalies? = Anomalies.enabled?() and product.anomalies == :on

    %{
      settings
      | anomaly: if(anomalies?, do: settings.anomaly, else: :none),
        outlier: if(anomalies? and Outliers.enabled?(product), do: settings.outlier, else: :none),
        alarms: HealthDetections.alarm_settings(product)
    }
  end

  @doc "What `detection` counts as by `counting`, or `:none`."
  @spec counts_as(Detection.t(), counting()) :: :warning | :unhealthy | :none
  def counts_as(%Detection{kind: :threshold, level: :warning}, counting), do: counting.threshold_warning
  def counts_as(%Detection{kind: :threshold, level: :unhealthy}, counting), do: counting.threshold_alert
  def counts_as(%Detection{kind: :flapping, stage: :confirmed}, counting), do: counting.flapping
  def counts_as(%Detection{kind: :update_failure, stage: :confirmed}, counting), do: counting.update_failure
  def counts_as(%Detection{kind: :anomaly, stage: :confirmed}, counting), do: counting.anomaly
  def counts_as(%Detection{kind: :outlier, stage: :confirmed}, counting), do: counting.outlier

  def counts_as(%Detection{kind: :alarm, stage: :confirmed, key: name}, counting) when is_binary(name),
    do: AlarmSettings.counts_as(counting.alarms, name)

  def counts_as(%Detection{}, _counting), do: :none

  # What counts in the product, read only for a device with something open.
  defp counting_for(product_id, detections) do
    if Enum.any?(detections, &is_nil(&1.ended_at)) do
      case Repo.get(Product, product_id) do
        %Product{} = product -> counting(product)
        nil -> %HealthStatusSettings{}
      end
    else
      %HealthStatusSettings{}
    end
  end

  defp products_counting(devices) do
    product_ids = devices |> Enum.map(& &1.product_id) |> Enum.uniq()

    Product
    |> where([p], p.id in ^product_ids)
    |> Repo.all()
    |> Map.new(&{&1.id, counting(&1)})
  end

  # What the badge and its tooltip need to name it, without reading it
  # again: since when it has counted, and for a threshold, the threshold.
  defp cause(%Detection{} = detection, level) do
    Map.merge(
      %{
        "id" => detection.id,
        "kind" => Atom.to_string(detection.kind),
        "key" => detection.key,
        "level" => Atom.to_string(level),
        "since" => detection |> counted_since() |> DateTime.to_iso8601()
      },
      details(detection)
    )
  end

  defp counted_since(%Detection{kind: :threshold, started_at: started_at}), do: started_at
  defp counted_since(%Detection{confirmed_at: %DateTime{} = confirmed_at}), do: confirmed_at
  defp counted_since(%Detection{started_at: started_at}), do: started_at

  defp details(%Detection{kind: :threshold} = detection),
    do: %{"direction" => Atom.to_string(detection.direction), "threshold" => Names.threshold_value(detection)}

  defp details(%Detection{kind: :anomaly} = detection), do: %{"direction" => Atom.to_string(detection.direction)}
  defp details(%Detection{kind: :outlier} = detection), do: %{"family" => detection.metadata["family"]}
  defp details(%Detection{}), do: %{}

  ## Announcing

  @doc """
  Announces the changes a committed transaction returned beside its result,
  `{:ok, {result, changes}}`, and gives `{:ok, result}`. An error passes
  through.
  """
  @spec announced({:ok, {result, [change()] | change() | nil}} | error) :: {:ok, result} | error
        when result: term(), error: {:error, term()}
  def announced({:ok, {result, changes}}) do
    :ok = announce(changes)
    {:ok, result}
  end

  def announced({:error, _reason} = error), do: error

  @doc """
  Announces each change once the transaction that saved it has committed:
  records it in the device's health history, sends a change of status to
  the product's integrations, and tells an open device page.
  """
  @spec announce([change()] | change() | nil) :: :ok
  def announce(changes) when is_list(changes), do: Enum.each(changes, &announce/1)
  def announce(nil), do: :ok

  def announce({subject, %DeviceHealth{} = health, previous}) do
    {device_id, product_id, org_id} = ids(subject)
    :ok = record(device_id, product_id, org_id, health)

    if health.status != previous do
      :ok =
        Integrations.dispatch(product_id, "device.health_status_changed", fn ->
          Payloads.health_status_changed(subject, previous, health)
        end)
    end

    ExtensionsPubSub.broadcast_report(device_id, "health_check_report", %{})
  end

  @doc """
  Announces `changes` once the transaction they were saved in commits, by a
  job queued in it (`Workers.AnnounceHealthStatus`), for a caller inside a
  transaction it didn't open. Queues nothing for no changes.
  """
  @spec announce_after_commit([change()]) :: :ok
  def announce_after_commit([]), do: :ok

  def announce_after_commit(changes) when is_list(changes) do
    {:ok, _job} = %{changes: Enum.map(changes, &change_args/1)} |> AnnounceHealthStatus.new() |> Oban.insert()
    :ok
  end

  defp change_args({subject, %DeviceHealth{} = health, previous}) do
    {device_id, product_id, org_id} = ids(subject)

    %{
      device_id: device_id,
      product_id: product_id,
      org_id: org_id,
      previous: previous,
      status: health.status,
      status_reasons: health.status_reasons,
      causes: health.causes,
      status_since: health.status_since,
      updated_at: health.updated_at
    }
  end

  @doc """
  A change as `announce_after_commit/1` queued it, read back from the job's
  arguments.
  """
  @spec change_from_args(map()) :: change()
  def change_from_args(args) do
    health = %DeviceHealth{
      device_id: args["device_id"],
      status: String.to_existing_atom(args["status"]),
      status_reasons: args["status_reasons"],
      causes: args["causes"] || [],
      status_since: datetime(args["status_since"]),
      updated_at: datetime(args["updated_at"])
    }

    subject = %{device_id: args["device_id"], product_id: args["product_id"], org_id: args["org_id"]}
    {subject, health, args["previous"] && String.to_existing_atom(args["previous"])}
  end

  defp datetime(nil), do: nil

  defp datetime(iso8601) do
    {:ok, datetime, 0} = DateTime.from_iso8601(iso8601)
    datetime
  end

  # Gated explicitly rather than relying on a cast to a missing buffer
  # quietly succeeding: a deployment without analytics is a decision.
  defp record(device_id, product_id, org_id, health) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      Buffer.insert(
        DeviceHealthHistory,
        DeviceHealthHistory.changeset(%{
          # Taken from the row itself, so the two stores agree rather than
          # nearly agree.
          timestamp: health.updated_at,
          org_id: org_id,
          product_id: product_id,
          device_id: device_id,
          status: to_string(health.status),
          status_reasons: if(health.status_reasons, do: Jason.encode!(health.status_reasons), else: "")
        })
      )
    end

    :ok
  end

  defp ids(%Device{id: id, product_id: product_id, org_id: org_id}), do: {id, product_id, org_id}
  defp ids(%{device_id: id, product_id: product_id, org_id: org_id}), do: {id, product_id, org_id}
end
