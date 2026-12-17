defmodule NervesHub.HealthDetections do
  @moduledoc """
  Health detections the platform raises itself, beside the anomalies and
  outliers in `NervesHub.Anomalies`.

  So far that's flapping connections, a device that keeps dropping its
  connection and coming back (`HealthDetections.FlappingDetector`),
  thresholds, a device's metric over a threshold of its health profile,
  which health evaluation keeps (`HealthDetections.ThresholdDetector`), and
  failing updates, a device that keeps failing to take the firmware it's
  sent, kept as each update's outcome is recorded
  (`HealthDetections.UpdateFailureDetector`, `save_update_failures/3`), and
  alarms, kept as each device raises and clears them
  (`HealthDetections.AlarmDetector`), counted by rules members set with
  `save_alarms/3`. Flapping
  needs analytics, since drops are read from connection history
  (`available?/0`), and nothing else: it doesn't follow a product's anomalies
  mode. It's on for every product until the product's members turn it off,
  and they change the numbers it judges with from the Health signals page
  (`save_flapping/3`).

  Every read for a person takes their scope and goes through
  `NervesHub.Devices.Visibility.where_visible/2`, so a member who sees only
  some devices sees only theirs. Dismissing a flapping connection, a
  threshold, failing updates or an alarm needs `health_detection:dismiss`,
  checked by the caller in the scope's organization.

  A device's health status is worked out from its detections
  (`HealthDetections.Status`), by what each kind counts as in its product
  (`save_health_status/3`). Whatever here ends a detection that counts works
  it out again in the same transaction.
  """

  import Ecto.Query

  alias NervesHub.Accounts.Org
  alias NervesHub.Accounts.Scope
  alias NervesHub.Accounts.User
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.AuditLogs
  alias NervesHub.AuditLogs.DeviceTemplates
  alias NervesHub.AuditLogs.ProductTemplates
  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.Visibility
  alias NervesHub.HealthDetections.AlarmDetector
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.FlappingDetector
  alias NervesHub.HealthDetections.FlappingRules
  alias NervesHub.HealthDetections.FlappingSettings
  alias NervesHub.HealthDetections.HealthStatusSettings
  alias NervesHub.HealthDetections.Status
  alias NervesHub.HealthDetections.UpdateFailureDetector
  alias NervesHub.HealthDetections.UpdateFailureSettings
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.Workers.OpenAlarmDetections
  alias NervesHub.Workers.RefreshHealthStatus

  # Postgres integer IDs; anything else from a URL is no product at all.
  @max_id 2_147_483_647

  # The most open detections the page lists at once.
  @open_limit 500

  # The platform's own kinds, which `dismiss/4` dismisses and a move ends.
  @dismissible [:flapping, :threshold, :update_failure, :alarm]

  @doc "Whether flapping connections are looked for on this instance: only where analytics is on."
  @spec available?() :: boolean()
  def available?(), do: Application.get_env(:nerves_hub, :analytics_enabled, false) == true

  @doc """
  A product by ID, unless it was deleted, for a detector. An ID that isn't a
  Postgres integer, as from a URL, is `{:error, :not_found}`.
  """
  @spec get_product(integer()) :: {:ok, Product.t()} | {:error, :not_found}
  def get_product(id) when not (is_integer(id) and id in 1..@max_id), do: {:error, :not_found}

  def get_product(id) do
    Product
    |> where([p], p.id == ^id and is_nil(p.deleted_at))
    |> Repo.fetch()
  end

  ## Settings

  @doc """
  Saves how a product's devices are judged for flapping connections, from
  `attrs` as `FlappingSettings.changeset/2` takes them.

  Turning flapping off ends the product's open flapping detections as
  `:switched_off` and clears its dismissed ones, in the same transaction, so
  a check can't keep one going and turning it back on starts every device
  over, and works out again the status of the devices they ended on. Saved
  under a lock on the product, which a check's share lock waits for
  (`FlappingDetector`), with an audit log entry naming `actor` when anything
  changed.
  """
  @spec save_flapping(Product.t(), map(), AuditLogs.actor()) ::
          {:ok, Product.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def save_flapping(%Product{} = product, attrs, actor) when is_map(attrs) do
    Repo.transact(fn ->
      with {:ok, locked} <- lock_product(product),
           {:ok, saved} <- locked |> Product.flapping_changeset(attrs) |> Repo.update() do
        changes =
          if saved.flapping.enabled do
            []
          else
            ended = end_flapping(saved, :switched_off)
            _cleared = clear_dismissed(saved)
            Status.update(ended)
          end

        :ok = ProductTemplates.audit_flapping_settings_saved(actor, saved, locked.flapping, saved.flapping)
        {:ok, {saved, changes}}
      end
    end)
    |> Status.announced()
  end

  @doc """
  Saves how a product's devices are judged for failing updates, from
  `attrs` as `UpdateFailureSettings.changeset/2` takes them.

  Turning it off ends the product's open failing updates detections as
  `:switched_off` and clears its dismissed ones, in the same transaction, so
  an outcome can't keep one going and turning it back on starts every
  device over. A confirmed one they end changes its device's status, which
  a job queued in the same transaction works out again
  (`Workers.RefreshHealthStatus`). Saved under the product's lock and its
  failing updates settings lock, which every outcome takes shared
  (`UpdateFailureDetector.lock_settings/2`), with an audit log entry naming
  `actor` when anything changed.

  A new `confirm_after` judges failures from then on: a suspected one
  already past it is confirmed at its next failure.
  """
  @spec save_update_failures(Product.t(), map(), AuditLogs.actor()) ::
          {:ok, Product.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def save_update_failures(%Product{} = product, attrs, actor) when is_map(attrs) do
    Repo.transact(fn ->
      with {:ok, locked} <- lock_product(product),
           :ok <- UpdateFailureDetector.lock_settings(locked.id, :exclusive),
           {:ok, saved} <- locked |> Product.update_failures_changeset(attrs) |> Repo.update(),
           :ok <- end_update_failures(saved) do
        :ok =
          ProductTemplates.audit_update_failure_settings_saved(
            actor,
            saved,
            locked.update_failures,
            saved.update_failures
          )

        {:ok, saved}
      end
    end)
  end

  defp end_update_failures(%Product{update_failures: %UpdateFailureSettings{enabled: true}}), do: :ok

  defp end_update_failures(%Product{id: product_id}) do
    now = DateTime.utc_now(:second)
    naive = DateTime.to_naive(now)
    detections = where(Detection, [f], f.product_id == ^product_id and f.kind == :update_failure)

    {_count, ended} =
      detections
      |> where([f], is_nil(f.ended_at))
      |> select([f], f.stage)
      |> Repo.update_all(set: [ended_at: now, end_reason: :switched_off, updated_at: naive])

    {_count, _cleared} =
      detections
      |> where([f], f.end_reason == :dismissed and is_nil(f.cleared_at))
      |> Repo.update_all(set: [cleared_at: now, updated_at: naive])

    RefreshHealthStatus.enqueue_if(product_id, :confirmed in ended)
  end

  @doc """
  How a product's devices are judged for failing updates: its settings, or
  the defaults.
  """
  @spec update_failures(Product.t()) :: UpdateFailureSettings.t()
  def update_failures(%Product{update_failures: %UpdateFailureSettings{} = settings}), do: settings
  def update_failures(%Product{}), do: %UpdateFailureSettings{}

  @doc """
  Saves what each kind of detection counts as toward the health status of a
  product's devices, from `attrs` as `HealthStatusSettings.changeset/2`
  takes them.

  Saved under a lock on the product, with an audit log entry naming `actor`
  when anything changed, and a job that works out again the status of every
  device it could change (`Workers.RefreshHealthStatus`), queued in the same
  transaction.
  """
  @spec save_health_status(Product.t(), map(), AuditLogs.actor()) ::
          {:ok, Product.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def save_health_status(%Product{} = product, attrs, actor) when is_map(attrs) do
    Repo.transact(fn ->
      with {:ok, locked} <- lock_product(product),
           {:ok, saved} <- locked |> Product.health_status_changeset(attrs) |> Repo.update(),
           :ok <- RefreshHealthStatus.enqueue_if(saved.id, saved.health_status != locked.health_status) do
        :ok = ProductTemplates.audit_health_status_saved(actor, saved, locked.health_status, saved.health_status)
        {:ok, saved}
      end
    end)
  end

  @doc """
  Saves how a product's devices' alarms are kept as detections and what
  each counts as, from `attrs` as `AlarmSettings.changeset/2` takes them.

  Saved under a lock on the product, with an audit log entry naming `actor`
  when anything changed. A change to what any alarm counts as queues a job
  that works out again the status of every device it could change
  (`Workers.RefreshHealthStatus`), in the same transaction. New minutes
  apply from the next check (`AlarmDetector.check/1`).

  A name the save ignores has its open detections ended `:switched_off` and
  its dismissed ones cleared in the same transaction
  (`AlarmDetector.end_ignored/3`), and their devices' status worked out
  again and announced once it commits. A change to the rules also queues
  `Workers.OpenAlarmDetections`, which opens a detection for each device
  with a name raised that the save stopped ignoring.
  """
  @spec save_alarms(Product.t(), map(), AuditLogs.actor()) ::
          {:ok, Product.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def save_alarms(%Product{} = product, attrs, actor) when is_map(attrs) do
    Repo.transact(fn ->
      with {:ok, locked} <- lock_product(product),
           {:ok, saved} <- locked |> Product.alarms_changeset(attrs) |> Repo.update(),
           was = alarm_settings(locked),
           now = alarm_settings(saved),
           rules_changed? = AlarmSettings.rules(was) != AlarmSettings.rules(now),
           :ok <- RefreshHealthStatus.enqueue_if(saved.id, rules_changed? or was.default != now.default),
           :ok <- OpenAlarmDetections.enqueue_if(saved.id, rules_changed?) do
        changes =
          if rules_changed?,
            do: saved |> AlarmDetector.end_ignored(now, DateTime.utc_now()) |> Status.update(),
            else: []

        :ok = ProductTemplates.audit_alarm_settings_saved(actor, saved, was, now)
        {:ok, {saved, changes}}
      end
    end)
    |> Status.announced()
  end

  @doc "How a product's devices' alarms are kept as detections, and what each counts as."
  @spec alarm_settings(Product.t()) :: AlarmSettings.t()
  def alarm_settings(%Product{alarms: %AlarmSettings{} = settings}), do: settings
  def alarm_settings(%Product{}), do: %AlarmSettings{}

  @doc """
  How many detections of each kind `HealthStatusSettings` sets are open in
  the product now, on the devices `scope` sees: thresholds by the level
  they're at, and flapping connections, anomalies and outliers once
  confirmed. Keyed as `HealthStatusSettings.kinds/0` names them.
  """
  @spec open_counts(Scope.t(), Product.t()) :: %{atom() => non_neg_integer()}
  def open_counts(%Scope{} = scope, %Product{id: product_id}) do
    Device
    |> where([d], d.product_id == ^product_id and is_nil(d.deleted_at))
    |> Visibility.where_visible(scope)
    |> join(:inner, [d], f in Detection, on: f.device_id == d.id and f.org_id == d.org_id)
    |> where([_d, f], is_nil(f.ended_at) and (f.kind == :threshold or f.stage == :confirmed))
    |> group_by([_d, f], [f.kind, f.level])
    |> select([_d, f], {f.kind, f.level, count(f.id)})
    |> Repo.all()
    |> Enum.reduce(Map.new(HealthStatusSettings.kinds(), &{&1, 0}), fn
      {:threshold, :unhealthy, count}, counts -> Map.update!(counts, :threshold_alert, &(&1 + count))
      {:threshold, _warning, count}, counts -> Map.update!(counts, :threshold_warning, &(&1 + count))
      {kind, _level, count}, counts -> Map.update(counts, kind, count, &(&1 + count))
    end)
  end

  @doc "What each kind of detection counts as toward health status in `product`."
  @spec health_status(Product.t()) :: HealthStatusSettings.t()
  def health_status(%Product{health_status: %HealthStatusSettings{} = settings}), do: settings
  def health_status(%Product{}), do: %HealthStatusSettings{}

  # `FOR NO KEY UPDATE`, as saving the product takes anyway: it waits out a
  # flapping check's share lock, but not the key share lock a detection's
  # insert takes on its product, so an evaluation holding a health row that
  # this save waits for isn't left waiting on the product.
  defp lock_product(%Product{id: product_id}) do
    Product
    |> where([p], p.id == ^product_id and is_nil(p.deleted_at))
    |> lock("FOR NO KEY UPDATE")
    |> Repo.fetch()
  end

  @doc """
  The products whose devices are judged for flapping connections: those not
  deleted, with flapping on and at least one device.
  """
  @spec flapping_product_ids() :: [pos_integer()]
  def flapping_product_ids() do
    devices = from(d in Device, where: d.product_id == parent_as(:product).id and is_nil(d.deleted_at), select: 1)

    from(p in Product,
      as: :product,
      where: is_nil(p.deleted_at),
      where: fragment("coalesce((?->>'enabled')::boolean, true)", p.flapping),
      where: exists(devices),
      select: p.id
    )
    |> Repo.all()
  end

  @doc """
  How many devices each of `settings` would have suspected and confirmed
  over the week before `now`, in the order given, from that week's drops in
  the product's connection history (`FlappingRules.replay/3`).

  Reads ClickHouse once for all of them, and returns the error it gave if it
  doesn't answer. Counts every device in the product, so callers show it only
  to a member who sees every device.
  """
  @spec replay_flapping(Product.t(), [FlappingSettings.t()], DateTime.t()) ::
          {:ok, [%{suspected: non_neg_integer(), confirmed: non_neg_integer()}]} | {:error, term()}
  def replay_flapping(%Product{} = product, settings, %DateTime{} = now) when is_list(settings) do
    drops =
      product
      |> Connections.unplanned_drops(DateTime.add(now, -7, :day), now)
      |> Map.new(fn {device_id, read} -> {device_id, read.drops} end)

    {:ok, Enum.map(settings, &FlappingRules.replay(drops, &1, DateTime.to_unix(now)))}
  rescue
    error in [Ch.Error, DBConnection.ConnectionError] -> {:error, error}
  end

  ## Ending

  # Ends a product's open flapping detections as `:switched_off` and returns
  # the devices they were on.
  # Under the product's lock, which keeps a check from opening one meanwhile,
  # and after their devices' health rows (`Status.lock_all/1`).
  defp end_flapping(%Product{id: product_id}, :switched_off) do
    now = DateTime.utc_now(:second)
    open = where(Detection, [f], f.product_id == ^product_id and f.kind == :flapping and is_nil(f.ended_at))

    :ok = open |> select([f], f.device_id) |> Repo.all() |> Status.lock_all()

    {_count, device_ids} =
      open
      |> select([f], f.device_id)
      |> Repo.update_all(set: [ended_at: now, end_reason: :switched_off, updated_at: DateTime.to_naive(now)])

    device_ids
  end

  # A product with flapping off judges nothing, so its dismissed ones would
  # never settle. Clearing them lets a device dismissed before it was turned
  # off be judged again once it's back on.
  defp clear_dismissed(%Product{id: product_id}) do
    now = DateTime.utc_now(:second)

    {count, _cleared} =
      Detection
      |> where([f], f.product_id == ^product_id and f.kind == :flapping)
      |> where([f], f.end_reason == :dismissed and is_nil(f.cleared_at))
      |> Repo.update_all(set: [cleared_at: now, updated_at: DateTime.to_naive(now)])

    count
  end

  @doc """
  Ends a device's open flapping, threshold, failing updates and alarm
  detections as `:moved`, from `NervesHub.Devices.move/3` inside its
  transaction.

  The new product judges the device afresh: flapping from the drops it has
  there, thresholds from its next report, failing updates from its next
  update, and each alarm it has raised as if raised at the move
  (`AlarmDetector.reopen_for_move/3`). A move within the same product ends
  nothing. Returns how many it ended, and the alarms that opened no
  detection in the new product, for `AlarmDetector.notify_refused/2` once
  the move has committed.
  """
  @spec end_for_move(Device.t(), Product.t()) :: {:ok, {non_neg_integer(), [String.t()]}}
  def end_for_move(%Device{product_id: product_id}, %Product{id: product_id}), do: {:ok, {0, []}}

  def end_for_move(%Device{} = device, %Product{} = product) do
    now = DateTime.utc_now(:second)

    {count, _ended} =
      Detection
      |> where([f], f.device_id == ^device.id and f.kind in @dismissible and is_nil(f.ended_at))
      |> Repo.update_all(set: [ended_at: now, end_reason: :moved, updated_at: DateTime.to_naive(now)])

    {:ok, refused} =
      AlarmDetector.reopen_for_move(
        %{device_id: device.id, product_id: device.product_id, org_id: device.org_id},
        product,
        now
      )

    {:ok, {count, refused}}
  end

  @doc """
  Dismisses an open flapping connection, threshold, failing updates or
  alarm detection as `:expected` (it was meant to happen) or
  `:not_a_problem`, with an optional note of up to
  `Detection.note_max_length/0` characters. It stops counting toward the
  device's health status at once.

  After a flapping connection, the detector raises nothing new for the
  device until it has held one connection for the product's `hold_hours`.
  After a threshold, nothing opens for its metric until the metric has been
  back within its warning threshold (`ThresholdDetector`). After failing
  updates, nothing opens until the device takes firmware or is sent
  different firmware (`UpdateFailureDetector`), or failing updates are
  turned off. After an alarm, nothing opens for it on that device until it
  has stayed clear for the product's `clear_minutes` (`AlarmDetector`).
  Dismissing one never clears the alarm itself.

  Writes an Activity entry on the device naming who dismissed it, in the
  same transaction. Finds the detection through `scope`, among the devices
  of the scope's organization, where its caller checked
  `health_detection:dismiss`: one the scope can't see, one in another of
  the user's organizations, or one that has already ended, is
  `{:error, :not_found}`.
  """
  @spec dismiss(Scope.t(), pos_integer(), :expected | :not_a_problem, String.t() | nil) ::
          {:ok, Detection.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def dismiss(%Scope{user: %User{} = user, org: %Org{id: org_id}} = scope, id, feedback, note)
      when is_integer(id) and feedback in [:expected, :not_a_problem] do
    Repo.transact(fn ->
      with {:ok, {visible, device}} <- fetch_open_visible(scope, org_id, id),
           :ok <- Status.lock_all([device.id]),
           {:ok, locked} <- lock_open(visible.id),
           {:ok, dismissed} <-
             locked |> Detection.dismiss_changeset(user, %{feedback: feedback, note: note}) |> Repo.update() do
        :ok = audit_dismissed(user, device, dismissed)
        {:ok, {dismissed, Status.update([device.id])}}
      end
    end)
    |> Status.announced()
  end

  @doc """
  The permission a person needs to dismiss `detection`: anomalies and
  outliers are dismissed as anomalies are (`anomaly:dismiss`), the others as
  the platform's own detections (`health_detection:dismiss`).
  """
  @spec dismiss_permission(Detection.t()) :: :"anomaly:dismiss" | :"health_detection:dismiss"
  def dismiss_permission(%Detection{kind: kind}) when kind in [:anomaly, :outlier], do: :"anomaly:dismiss"
  def dismiss_permission(%Detection{}), do: :"health_detection:dismiss"

  @doc """
  Dismisses `detection` of any kind: an anomaly or outlier through
  `NervesHub.Anomalies.dismiss/4`, the others through `dismiss/4`.

  Its caller checked `dismiss_permission/1` in the scope's organization.
  """
  @spec dismiss_detection(Scope.t(), Detection.t(), :expected | :not_a_problem, String.t() | nil) ::
          {:ok, Detection.t() | Anomaly.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def dismiss_detection(scope, %Detection{kind: kind, id: id}, feedback, note) when kind in [:anomaly, :outlier],
    do: Anomalies.dismiss(scope, id, feedback, note)

  def dismiss_detection(scope, %Detection{id: id}, feedback, note), do: dismiss(scope, id, feedback, note)

  defp audit_dismissed(user, device, %Detection{kind: :flapping} = detection),
    do: DeviceTemplates.audit_flapping_dismissed(user, device, detection)

  defp audit_dismissed(user, device, %Detection{kind: :threshold} = detection),
    do: DeviceTemplates.audit_threshold_dismissed(user, device, detection)

  defp audit_dismissed(user, device, %Detection{kind: :update_failure} = detection),
    do: DeviceTemplates.audit_update_failure_dismissed(user, device, detection)

  defp audit_dismissed(user, device, %Detection{kind: :alarm} = detection),
    do: DeviceTemplates.audit_alarm_dismissed(user, device, detection)

  defp fetch_open_visible(scope, org_id, id) do
    Device
    |> where([d], d.org_id == ^org_id and is_nil(d.deleted_at))
    |> open_dismissible(scope)
    |> where([_d, f], f.id == ^id)
    |> select([d, f], {f, d})
    |> Repo.fetch()
  end

  defp lock_open(id) do
    Detection
    |> where([f], f.id == ^id and f.kind in @dismissible and is_nil(f.ended_at))
    |> lock("FOR UPDATE")
    |> Repo.fetch()
  end

  ## What a person sees

  @doc """
  The device's open thresholds, flapping connections, failing updates and
  alarms, the ones that can be dismissed, oldest first, for its Health tab.
  None for a device `scope` doesn't see.
  """
  @spec open_on_device(Scope.t(), Device.t()) :: [Detection.t()]
  def open_on_device(%Scope{} = scope, %Device{id: device_id}) do
    Device
    |> where([d], d.id == ^device_id and is_nil(d.deleted_at))
    |> open_dismissible(scope)
    |> order_by([_d, f], asc: f.started_at, asc: f.id)
    |> select([_d, f], f)
    |> Repo.all()
  end

  # The open detections on `devices` that `scope` sees and may dismiss,
  # raised in the device's organization: what the Health tab lists, and so
  # what can be dismissed.
  defp open_dismissible(devices, scope) do
    devices
    |> Visibility.where_visible(scope)
    |> join(:inner, [d], f in Detection, on: f.device_id == d.id and f.org_id == d.org_id and f.kind in @dismissible)
    |> where([_d, f], is_nil(f.ended_at))
  end

  # The flapping detections on `devices` that `scope` sees, raised in the
  # device's organization. `where_visible/2` needs the device as the first
  # binding.
  defp visible(devices, scope) do
    devices
    |> Visibility.where_visible(scope)
    |> join(:inner, [d], f in Detection,
      on:
        f.device_id == d.id and f.org_id == d.org_id and f.kind == :flapping and
          f.detector == ^FlappingDetector.detector()
    )
  end

  defp product_query(scope, %Product{id: product_id}) do
    Device
    |> where([d], is_nil(d.deleted_at))
    |> visible(scope)
    |> where([_d, f], f.product_id == ^product_id)
  end

  defp where_interface(query, nil), do: query

  defp where_interface(query, interface) do
    where(query, [_d, f], fragment("?->>'interface'", f.metadata) == ^interface)
  end

  defp with_device(rows), do: Enum.map(rows, fn {detection, device} -> %{detection | device: device} end)

  @doc """
  How many flapping detections are open in `product` on devices `scope`
  sees, for the sidebar. Callers check `available?/0` first.
  """
  @spec open_count(Scope.t(), Product.t()) :: non_neg_integer()
  def open_count(%Scope{} = scope, %Product{} = product) do
    scope
    |> product_query(product)
    |> where([_d, f], is_nil(f.ended_at))
    |> Repo.aggregate(:count)
  end

  @doc """
  The devices with a flapping detection open in `product` that `scope`
  sees, for the page's tab count and its summary of how many devices have
  something open.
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
  The flapping detections of `product` that `scope` sees, counted for the
  page's header: open ones confirmed and suspected, and how many ended in
  the day and in the 30 days before `now`, on `interface` alone where one is
  given.
  """
  @spec counts(Scope.t(), Product.t(), String.t() | nil, DateTime.t()) :: %{
          confirmed: non_neg_integer(),
          suspected: non_neg_integer(),
          ended_day: non_neg_integer(),
          ended_month: non_neg_integer()
        }
  def counts(%Scope{} = scope, %Product{} = product, interface, %DateTime{} = now) do
    day = DateTime.add(now, -1, :day)
    month = DateTime.add(now, -30, :day)

    scope
    |> product_query(product)
    |> where_interface(interface)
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
  The networks the open flapping detections of `product` that `scope` sees
  last dropped on, with how many are on each, most first. A detection whose
  network wasn't known is counted under nil.
  """
  @spec open_interfaces(Scope.t(), Product.t()) :: [{String.t() | nil, pos_integer()}]
  def open_interfaces(%Scope{} = scope, %Product{} = product) do
    scope
    |> product_query(product)
    |> where([_d, f], is_nil(f.ended_at))
    |> group_by([_d, f], fragment("?->>'interface'", f.metadata))
    |> select([_d, f], {fragment("?->>'interface'", f.metadata), count(f.id)})
    |> Repo.all()
    |> Enum.map(fn {interface, count} -> {if(interface not in ["", "unknown"], do: interface), count} end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {interface, counts} -> {interface, Enum.sum(counts)} end)
    |> Enum.sort_by(fn {interface, count} -> {-count, interface || ""} end)
  end

  @doc """
  The open flapping detections of `product` that `scope` sees, on
  `interface` alone where one is given, each with its device: the confirmed
  first, longest confirmed at the top, then the suspected, due to be
  confirmed soonest at the top. At most 500.
  """
  @spec list_open(Scope.t(), Product.t(), String.t() | nil) :: [Detection.t()]
  def list_open(%Scope{} = scope, %Product{} = product, interface) do
    scope
    |> product_query(product)
    |> where_interface(interface)
    |> where([_d, f], is_nil(f.ended_at))
    |> order_by([_d, f], asc: f.stage, asc: f.confirmed_at, asc: f.detected_at, asc: f.id)
    |> limit(@open_limit)
    |> select([d, f], {f, d})
    |> Repo.all()
    |> with_device()
  end

  @doc """
  A page of the flapping detections of `product` that `scope` sees that
  ended since `since`, newest first, each with its device and who dismissed
  it. `counts/4` gives how many there are.
  """
  @spec list_ended(Scope.t(), Product.t(), String.t() | nil, DateTime.t(), pos_integer(), pos_integer()) ::
          [Detection.t()]
  def list_ended(%Scope{} = scope, %Product{} = product, interface, %DateTime{} = since, page_number, page_size) do
    scope
    |> product_query(product)
    |> where_interface(interface)
    |> where([_d, f], f.ended_at >= ^since)
    |> join(:left, [_d, f], u in assoc(f, :feedback_by))
    |> order_by([_d, f], desc: f.ended_at, desc: f.id)
    |> offset(^((page_number - 1) * page_size))
    |> limit(^page_size)
    |> select([d, f, u], {f, d, u})
    |> Repo.all()
    |> Enum.map(fn {detection, device, user} -> %{detection | device: device, feedback_by: user} end)
  end
end
