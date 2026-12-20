defmodule NervesHub.Anomalies do
  @moduledoc """
  Anomalies: a device's metric leaving its own usual range.

  An anomaly is about one device against its own history, which sets it apart
  from Outliers (`NervesHub.Insights.Outliers`), a device against its peers,
  and from health status, a reading against the product's thresholds. Each
  episode is one `NervesHub.Anomalies.Anomaly`, raised by a detector as
  suspected, confirmed once it has held as long as that detector's rules ask
  (12 hours for the basic one), and ended by recovering, a firmware change,
  the device going quiet, a person dismissing it, its product being switched
  off, or the device moving to another product.

  The peers detector (`NervesHub.Anomalies.PeersDetector`) keeps Outliers'
  findings as episodes the same way, so the devices list can count and filter
  a device that's unlike its peers beside one with an anomaly. Its episodes
  are kept apart from a device's own: they write no Activity entries, the
  Health tab's reads (`open_for_device/2`, `for_device/4`) leave them out,
  and `open_for_devices/3` leaves them out for a member who sees only some
  devices, since a device's peers are drawn from all of them.

  A product turns this on with its `anomalies` mode:

    * `:off` (the default): nothing is judged and nothing is shown, and
      switching to it ends every anomaly still open;
    * `:preview`: devices are judged, and only server admins see the results
      on the Health tab (any `server_role` at `/status/anomalies`), so a
      detector can be watched on real devices before their owners see it;
    * `:on`: members see the results, and Activity entries are written.

  Members switch between off and on (`switch/2`). Only a server admin sets
  preview (`set_preview/2`), and members don't see the setting while it's
  there.

  An instance can have anomalies off altogether (`enabled?/0`), whatever each
  product's mode. Which detectors raise them is a separate setting: the basic
  detector can be off while another detector in the cluster raises them
  (`BasicDetector.raises_in?/1`).

  Each product watches a list of metrics (`metrics/1`), each one way: a rise
  is the problem, or a fall. A product that never chose its own watches
  `default_metrics/0`. Saving a list (`save_metrics/3`) moves the product's
  `anomaly_metrics_version` on, ends the anomalies of a metric it no longer
  watches that way, and queues the basic detector's new ranges. A detector
  judges each product only against ranges it worked out with the product's
  current version, and can't raise an anomaly of a metric the product
  doesn't watch that way (`suspect/2`).

  The writes (`suspect/2`, `record_check/2`, `confirm/2`, `finish/3`,
  `record_ranges/3`) and reads (`judged_product_ids/0`,
  `judged_products/0`, `open_for_product/2`, `dismissed_since/2`) are a
  detector's, which the basic one (`NervesHub.Anomalies.BasicDetector`) uses.
  Each of the first four has a batched form (`suspect_all/2`,
  `record_checks/1`, `confirm_all/1`, `finish_all/1`) that gives what it
  would for each of many, in a few queries rather than a transaction each,
  Activity entries included. Both detectors write a run's changes through
  them.
  Each write that moves an anomaly to another stage announces it on the
  device's reports topic as `anomalies:updated`, so an open Health tab reloads.

  Every read for a person takes their scope, goes through
  `NervesHub.Devices.Visibility.where_visible/2`, and returns nothing for a
  product the scope can't see anomalies in (`visible?/2`).

  ## Detectors in other applications

  A detector in another application in the cluster calls a detector's reads
  and writes over `:erpc`, as the basic one calls them here. Each takes and
  returns plain data (maps, lists, atoms, numbers, strings and `DateTime`s),
  so a node without NervesHub's modules can use it. Only a changeset, for
  attributes a write refuses, is a struct, which that node can log but not
  read. Changing one's name, its arguments or the shape of what it returns
  breaks that application, and `NervesHub.AnomaliesTest` pins the shapes.
  "Detectors in other applications" in `docs/anomalies.md` has more.
  """
  import Ecto.Query

  alias NervesHub.Accounts.Org
  alias NervesHub.Accounts.Scope
  alias NervesHub.Accounts.User
  alias NervesHub.AnalyticsRepo
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Anomalies.BasicDetector
  alias NervesHub.Anomalies.Metric
  alias NervesHub.Anomalies.PeersDetector
  alias NervesHub.Anomalies.RangeRun
  alias NervesHub.AuditLogs
  alias NervesHub.AuditLogs.DeviceTemplates
  alias NervesHub.AuditLogs.ProductTemplates
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceFirmware
  alias NervesHub.Devices.Visibility
  alias NervesHub.Extensions.PubSub, as: ExtensionsPubSub
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.HealthDetections.Status
  alias NervesHub.Insights.OutlierMetric
  alias NervesHub.Insights.Outliers
  alias NervesHub.ListQuery
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.Workers.ComputeAnomalyBands
  alias NervesHub.Workers.RefreshHealthStatus

  @type mode() :: :off | :preview | :on

  @typedoc "Whether a product compares its devices with their peers, on which metrics and how."
  @type outlier_settings() :: %{enabled: boolean(), metrics: [OutlierMetric.t()]}

  # The largest product ID: IDs are bigints, and Postgrex refuses to send a
  # larger integer, so a longer number typed on the admin page isn't one.
  @max_id 9_223_372_036_854_775_807

  # The peers detector's name, to match its episodes on in a function head.
  @peers PeersDetector.detector()

  # The kinds of detection read and written here, of those
  # `device_health_detections` keeps (`Anomaly.kinds/0`).
  @kinds Anomaly.kinds()

  # The fields of an anomaly a detector is given back, as a plain map.
  @fields [
    :id,
    :org_id,
    :product_id,
    :device_id,
    :key,
    :direction,
    :detector,
    :detector_version,
    :stage,
    :started_at,
    :detected_at,
    :confirmed_at,
    :usual_low,
    :typical,
    :usual_high,
    :latest,
    :latest_at,
    :peak,
    :last_outside_at,
    :firmware_uuid,
    :ended_at,
    :end_reason,
    :feedback,
    :feedback_by_id,
    :feedback_at,
    :note,
    :metadata
  ]

  # What `record_checks/1` writes of each anomaly, and the type of each in its
  # list of values.
  @check_types %{
    id: :id,
    latest: :float,
    latest_at: :utc_datetime,
    peak: :float,
    last_outside_at: :utc_datetime,
    metadata: :map
  }

  # What `confirm_all/1` and `finish_all/1` write of each anomaly: a check's
  # fields and its stage's. An enum goes as the text it's stored as.
  @stage_types Map.merge(@check_types, %{
                 stage: :string,
                 confirmed_at: :utc_datetime,
                 end_reason: :string,
                 ended_at: :utc_datetime
               })

  # What `suspect_all/2` can insert of each anomaly: every field but those
  # the database fills in.
  @insert_fields Anomaly.__schema__(:fields) -- [:id, :inserted_at, :updated_at]

  # Anomalies per INSERT or UPDATE in the batched writes (`suspect_all/2`,
  # `record_checks/1`, `confirm_all/1`, `finish_all/1`), each taking one
  # parameter per field it writes, so well under PostgreSQL's 65,535.
  @rows_per_write 1_000

  # The metrics read in whole numbers, whatever their scale, unless a narrow
  # range beside them needs more (`format_range/3`).
  @whole_numbers ~w(cpu_usage_percent mem_used_mb disk_used_percentage mem_used_percent)

  # The most decimals `format_range/3` adds to show a narrow range's width.
  @range_decimals 2

  # How each metric a detector judges is named on a page and in the Activity
  # tab.
  @metric_names %{
    "cpu_usage_percent" => "CPU",
    "load_1min" => "Load average (1 min)",
    "load_5min" => "Load average (5 min)",
    "load_15min" => "Load average (15 min)",
    "mem_used_mb" => "Memory",
    "disk_used_percentage" => "Disk"
  }

  ## Who sees them

  @doc """
  Whether the instance has anomalies at all (`ANOMALIES_ENABLED`, read into `:anomalies_enabled`, on by default).

  With it off, no product's devices are judged and nobody sees an anomaly,
  whatever the product's mode: `visible?/2` is false, `judged_product_ids/0`
  is empty, `suspect/2` refuses as it does for a product that's off, and no
  product can be switched on or put in preview. Modes and anomalies are kept
  as they are, so turning it on again carries on from there, and the
  anomalies still open are judged again from then.
  """
  @spec enabled?() :: boolean()
  def enabled?(), do: Application.get_env(:nerves_hub, :anomalies_enabled, true)

  @doc """
  Whether the detectors judge `product`'s devices, as `judged_product_ids/0`
  has it: the instance has anomalies on and the product isn't `:off`.

  The peers detector keeps a product's outliers only while it's judged, so
  where it isn't, a page that lists outliers shows the ones
  `NervesHub.Insights.Outliers.find/3` finds instead.
  """
  @spec judged?(Product.t()) :: boolean()
  def judged?(%Product{anomalies: mode, deleted_at: deleted_at}), do: enabled?() and mode != :off and is_nil(deleted_at)

  @doc """
  Whether `scope` sees anomalies in `product` at all: always when it's `:on`,
  only for a server admin when it's in `:preview`, and never where the
  instance has them off (`enabled?/0`).
  """
  @spec visible?(Scope.t() | nil, Product.t()) :: boolean()
  def visible?(scope, product), do: enabled?() and visible_in_mode?(scope, product)

  defp visible_in_mode?(_scope, %Product{anomalies: :on}), do: true
  defp visible_in_mode?(%Scope{user: %User{server_role: :admin}}, %Product{anomalies: :preview}), do: true
  defp visible_in_mode?(_scope, _product), do: false

  @doc """
  How a metric a detector judges is named, such as "Memory" for `mem_used_mb`.

  A metric no detector judges keeps its own name.
  """
  @spec metric_name(String.t()) :: String.t()
  def metric_name(key), do: Map.get(@metric_names, key, key)

  @doc """
  How a metric is named in a product's anomaly settings: as `metric_name/1`
  names one a detector judges by default, else by the label the product gave
  it on the Health tab (`labels`, from
  `NervesHub.Products.custom_health_metrics_labels/1`), else as devices send
  it.
  """
  @spec metric_label(String.t(), %{optional(String.t()) => String.t()}) :: String.t()
  def metric_label(key, labels), do: Map.get(@metric_names, key) || Map.get(labels, key) || key

  @doc ~s(The unit a metric is judged in, such as "MB" or "%", or "" for one without.)
  @spec metric_unit(String.t()) :: String.t()
  def metric_unit(key), do: String.trim(unit(key))

  @doc """
  An amount a metric moves by, such as a minimum change or a range's width,
  in its own unit, to two significant figures below 100: "0.05 MB", "4.3%" or
  "6".
  """
  @spec format_amount(String.t(), number()) :: String.t()
  def format_amount(key, value), do: readable(value) <> unit(key)

  @doc """
  A reading of a judged metric as a person reads it: "1,302 MB", "77%" or
  "3.6".
  """
  @spec format_value(String.t(), number()) :: String.t()
  def format_value(key, value), do: number(key, value, 0) <> unit(key)

  @doc """
  A reading shown beside its usual range (`format_range/3`), with as many
  decimals as the range needs, so "2.74% now, usually 2.58–2.61%" doesn't
  read as "3% now, usually 3%".
  """
  @spec format_value(String.t(), number(), number(), number()) :: String.t()
  def format_value(key, value, low, high), do: number(key, value, range_decimals(key, low, high)) <> unit(key)

  @doc """
  A usual range as a person reads it: "1,180–1,240 MB", "64–68%" or "0.3–0.6".

  A range narrower than its metric's own decimals show gets up to
  #{@range_decimals} more, enough that a step of the last one is at most half
  its width, so a narrow one reads as narrow: "2.58–2.61%", not "3%". A range
  whose ends read the same is one number.
  """
  @spec format_range(String.t(), number(), number()) :: String.t()
  def format_range(key, low, high) do
    decimals = range_decimals(key, low, high)

    case {number(key, low, decimals), number(key, high, decimals)} do
      {same, same} -> same <> unit(key)
      {low, high} -> low <> "–" <> high <> unit(key)
    end
  end

  # How many more decimals than its metric's own a range needs to show its
  # width: enough that a step of the last one is at most half of it. A range
  # with no width keeps the metric's own, which its resolution matches.
  defp range_decimals(_key, same, same), do: 0

  defp range_decimals(key, low, high) do
    width = abs(high - low)
    magnitude = max(abs(low), abs(high))

    Enum.find(0..@range_decimals, @range_decimals, fn extra ->
      2 * :math.pow(10, -decimals(key, magnitude, extra)) <= width * (1 + 1.0e-9)
    end)
  end

  @doc """
  How long an anomaly lasted, in its two largest units: "45 min", "6 h 30 min"
  or "2 days 4 h".
  """
  @spec format_duration(integer()) :: String.t()
  def format_duration(seconds) when seconds < 3_600, do: "#{max(div(seconds, 60), 1)} min"

  def format_duration(seconds) when seconds < 86_400 do
    case {div(seconds, 3_600), seconds |> rem(3_600) |> div(60)} do
      {hours, 0} -> "#{hours} h"
      {hours, minutes} -> "#{hours} h #{minutes} min"
    end
  end

  def format_duration(seconds) do
    days = div(seconds, 86_400)
    noun = if days == 1, do: "day", else: "days"

    seconds
    |> rem(86_400)
    |> div(3_600)
    |> case do
      0 -> "#{days} #{noun}"
      hours -> "#{days} #{noun} #{hours} h"
    end
  end

  # A metric's reading with `extra` decimals past its own.
  defp number("load_" <> _window = key, value, extra),
    do: :erlang.float_to_binary(value / 1, decimals: decimals(key, value, extra))

  defp number(key, value, extra) when key in @whole_numbers, do: delimited(value, decimals(key, value, extra))
  defp number(_key, value, extra), do: readable(value, extra)

  # How many decimals a metric's reading is written with, `extra` past its own.
  defp decimals("load_" <> _window, _value, extra), do: 1 + extra
  defp decimals(key, _value, extra) when key in @whole_numbers, do: extra
  defp decimals(_key, value, extra), do: readable_decimals(value, extra)

  # A metric whose scale isn't known here, such as one a product chose to
  # watch: whole from 100 up, and two significant figures below, so 0.05 and
  # 6.3 don't read as 0 and 6. `Float.round/2` takes no more than 15
  # decimals, so anything smaller than that reads as 0. `extra` adds decimals.
  defp readable(value, extra \\ 0)
  defp readable(value, _extra) when value == 0, do: "0"

  defp readable(value, extra) do
    decimals = readable_decimals(value, extra)

    if abs(value) >= 100 do
      delimited(value, decimals)
    else
      (value / 1)
      |> Float.round(decimals)
      |> :erlang.float_to_binary([{:decimals, decimals}, :compact])
      |> String.replace_suffix(".0", "")
    end
  end

  defp readable_decimals(value, extra) do
    magnitude = abs(value)

    if magnitude == 0 or magnitude >= 100,
      do: extra,
      else: min(max(1 - floor(:math.log10(magnitude)), 0) + extra, 15)
  end

  defp delimited(value, 0), do: Number.Delimit.number_to_delimited(round(value), precision: 0)
  defp delimited(value, decimals), do: Number.Delimit.number_to_delimited(value / 1, precision: decimals)

  defp unit("mem_used_mb"), do: " MB"
  defp unit(key) when key in ["cpu_usage_percent", "disk_used_percentage", "mem_used_percent"], do: "%"
  defp unit(_key), do: ""

  ## Turning them on

  @doc """
  A product's members switching anomalies `:on` or `:off`.

  Switching on works out the product's usual ranges at once
  (`Workers.ComputeAnomalyBands`, where analytics is on and the instance lets
  the basic detector raise anomalies in it, `BasicDetector.raises_in?/1`),
  rather than at the next twice-daily refresh. Switching off ends the
  product's open anomalies (`:switched_off`), with an Activity entry for each
  but the peers detector's, since the product was on. Refused while the
  product is in preview, which only a server admin ends, and switching on is
  refused where the instance has anomalies off (`enabled?/0`).
  """
  @spec switch(Product.t(), :on | :off) ::
          {:ok, Product.t()} | {:error, :disabled | :in_preview | :not_found | Ecto.Changeset.t()}
  def switch(%Product{} = product, mode) when mode in [:on, :off] do
    if mode == :on and not enabled?() do
      {:error, :disabled}
    else
      change_mode(product, mode, :preview, :in_preview)
    end
  end

  @doc """
  A server admin putting a product into `:preview`, or taking it out to `:off`.

  Putting it in works out its usual ranges at once, as `switch/2` does when
  turning a product on. Taking it out ends its open anomalies
  (`:switched_off`) with no Activity entries, as preview writes none. A
  product that's `:on` is refused: turning it on, and off again, is the
  product's own call (`switch/2`). Putting one in is refused where the
  instance has anomalies off (`enabled?/0`).
  """
  @spec set_preview(Product.t(), :preview | :off) ::
          {:ok, Product.t()} | {:error, :disabled | :on | :not_found | Ecto.Changeset.t()}
  def set_preview(%Product{} = product, mode) when mode in [:preview, :off] do
    if mode == :preview and not enabled?() do
      {:error, :disabled}
    else
      change_mode(product, mode, :on, :on)
    end
  end

  # Reads the product's mode again under a lock and refuses a change out of
  # `refused`, so a page that loaded the product before someone else changed
  # its mode can't undo that change. The lock also keeps a check that's
  # running from raising an anomaly as the product is switched off
  # (`suspect/2`).
  defp change_mode(product, mode, refused, reason) do
    Repo.transact(fn ->
      Product
      |> where([p], p.id == ^product.id)
      |> select([p], p.anomalies)
      |> lock("FOR UPDATE")
      |> Repo.fetch()
      |> case do
        {:ok, ^refused} ->
          {:error, reason}

        {:ok, current} ->
          with {:ok, product} <- %{product | anomalies: current} |> Product.anomalies_changeset(mode) |> Repo.update(),
               :ok <- queue_ranges(product, current),
               :ok <- RefreshHealthStatus.enqueue_if(product.id, counting_changed?(current, product.anomalies)) do
            {:ok, {product, end_open(product, current)}}
          end

        {:error, :not_found} ->
          {:error, :not_found}
      end
    end)
    |> case do
      {:ok, {product, ended}} ->
        Enum.each(ended, &broadcast/1)
        {:ok, product}

      error ->
        error
    end
  end

  # Nothing judges a product that's off, so an anomaly left open would never
  # end, and would come back still open, from before, once the product was
  # judged again. Switching off ends them, with Activity entries if the
  # product was on, other than for the peers detector's, which write none,
  # and clears its dismissed outliers (`clear_dismissed_outliers/2`).
  defp end_open(%Product{anomalies: :off} = product, was) do
    now = DateTime.utc_now(:second)
    _cleared = clear_dismissed_outliers(product.id, now)

    {_count, ended} =
      episodes()
      |> where([a], a.product_id == ^product.id and is_nil(a.ended_at))
      |> select([a], a)
      |> Repo.update_all(set: [ended_at: now, end_reason: :switched_off, updated_at: now])

    if was == :on do
      ended
      |> Enum.reject(&peers?/1)
      |> Repo.preload(:device)
      |> Enum.each(&(:ok = DeviceTemplates.audit_anomaly_ended(&1.device, &1)))
    end

    ended
  end

  defp end_open(_product, _was), do: []

  # A product that's starting to be judged has no usual ranges until the next
  # twice-daily refresh, so it couldn't raise anything for up to 12 hours.
  # Working them out now, from the readings already stored, lets the next
  # quarter-hour's check use them. Queued in the transaction, so the job only
  # exists if the switch commits.
  defp queue_ranges(%Product{id: id, anomalies: mode}, :off) when mode in [:on, :preview] do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      with {:ok, _job} <- %{product_id: id} |> ComputeAnomalyBands.new() |> Oban.insert(), do: :ok
    else
      :ok
    end
  end

  defp queue_ranges(_product, _was), do: :ok

  @doc """
  Saves whether a product's devices are compared with their peers, on which metrics and how.

  `enabled` is its `outliers_enabled`, and `metrics` each metric's settings,
  as `Outliers.check_metrics/1` takes them. Metrics equal to the defaults
  are stored as nothing, so a later change to the defaults still reaches the
  product. With `from:` (the `outlier_metrics_version` a draft began from),
  it's refused with `{:error, :stale}` if the product has been saved since,
  so a draft can't undo, unseen, what someone else saved while it was open.
  In one transaction, under a lock on the product, it:

    * stores both, and moves the version on;
    * ends the open peers episodes nothing can find any more as
      `:switched_off`: every one if it's turned off, otherwise those of a
      metric taken off, and those the other way from a metric now flagged
      only higher or only lower. Ending them now rather than at the next
      hourly check means a metric put back starts every device over rather
      than bringing its episode back as it was. One under a raised minimum
      is left to that check, which ends it as switched off too if it's no
      longer found (`PeersDetector`), since only readings can say;
    * clears the dismissed outliers nothing can find, which nothing could
      clear now;
    * queues the status of the product's devices to be worked out again
      (`Workers.RefreshHealthStatus`) if it's turned on or off, or an
      episode ended, since an outlier can count toward it;
    * writes an audit log entry naming `actor` if anything changed.

  Saved whatever the platform says: the product's own choice counts again if
  the platform turns outliers back on.
  """
  @spec save_outliers(Product.t(), outlier_settings(), AuditLogs.actor(), from: non_neg_integer()) ::
          {:ok, Product.t()} | {:error, :not_found | :stale | Ecto.Changeset.t()}
  def save_outliers(%Product{} = product, %{enabled: enabled, metrics: metrics}, actor, opts \\ [])
      when is_boolean(enabled) and is_list(metrics) do
    Repo.transact(fn ->
      with {:ok, current} <- lock_product(product),
           :ok <- check_outliers_from(current, Keyword.get(opts, :from)),
           {:ok, saved} <- current |> Product.outliers_changeset(enabled, metrics) |> Repo.update(),
           ended = end_not_compared(saved),
           switched? = saved.outliers_enabled != current.outliers_enabled,
           :ok <- RefreshHealthStatus.enqueue_if(saved.id, switched? or ended > 0) do
        :ok = ProductTemplates.audit_outliers_saved(actor, saved, current)
        {:ok, saved}
      end
    end)
  end

  @doc """
  Ends a product's open peers episodes nothing can find any more
  (`:switched_off`): on metrics it doesn't compare (see
  `NervesHub.Insights.Outliers.settings/1`), or the other way from a metric
  it flags only higher or only lower. Returns how many.

  The hourly check (`PeersDetector.check/2`) calls it before it judges, so
  such an outlier ends as switched off rather than recovered, including one
  a save left open because the check was already running. Like
  `end_peers/1`, it clears the dismissals of those metrics, queues the
  product's health status to be worked out again if any ended, and writes no
  Activity entries.
  """
  @spec end_peers_not_compared(Product.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def end_peers_not_compared(%Product{} = product) do
    Repo.transact(fn ->
      count = end_not_compared(product)
      with :ok <- RefreshHealthStatus.enqueue_if(product.id, count > 0), do: {:ok, count}
    end)
  end

  defp check_outliers_from(_product, nil), do: :ok
  defp check_outliers_from(%Product{outlier_metrics_version: version}, version), do: :ok
  defp check_outliers_from(_product, _version), do: {:error, :stale}

  defp end_not_compared(product) do
    now = DateTime.utc_now(:second)
    compared = if product.outliers_enabled, do: Outliers.settings(product), else: []

    {count, _ended} =
      episodes()
      |> where([a], a.product_id == ^product.id and a.detector == ^PeersDetector.detector() and is_nil(a.ended_at))
      |> where(^not_found(compared))
      |> Repo.update_all(set: [ended_at: now, end_reason: :switched_off, updated_at: now])

    _cleared = clear_dismissed_outliers(product.id, now, compared)
    count
  end

  # The peers episodes `compared` can't find: on a metric it doesn't
  # compare, or the other way from one it flags only higher or only lower.
  defp not_found(compared) do
    keys = Enum.map(compared, & &1.key)
    higher = for %OutlierMetric{direction: :higher, key: key} <- compared, do: key
    lower = for %OutlierMetric{direction: :lower, key: key} <- compared, do: key

    dynamic(
      [a],
      a.key not in ^keys or (a.key in ^higher and a.direction == :down) or (a.key in ^lower and a.direction == :up)
    )
  end

  # Anomalies count toward health status only while the product is on, so
  # only a switch into or out of `:on` changes what counts.
  defp counting_changed?(was, now), do: was != now and :on in [was, now]

  @doc """
  Ends a product's open peers episodes (`:switched_off`) and returns how many.

  The hourly check (`Workers.CheckPeers`, `PeersDetector.check/2`) calls it
  once outliers are off for the product or the platform
  (`Outliers.enabled?/1`): nothing compares its devices then, so an episode left open would never
  end, and would come back from before once they were on again. An outlier
  can count toward health status, so ending any queues the status of the
  product's devices to be worked out again (`Workers.RefreshHealthStatus`).
  It also clears the product's dismissed outliers, which nothing could
  clear while they're off. Writes no Activity entries and announces
  nothing, as no peers episode does.
  """
  @spec end_peers(Product.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def end_peers(%Product{} = product) do
    now = DateTime.utc_now(:second)

    Repo.transact(fn ->
      {count, _ended} =
        episodes()
        |> where([a], a.product_id == ^product.id and a.detector == ^PeersDetector.detector() and is_nil(a.ended_at))
        |> Repo.update_all(set: [ended_at: now, end_reason: :switched_off, updated_at: now])

      _cleared = clear_dismissed_outliers(product.id, now)

      with :ok <- RefreshHealthStatus.enqueue_if(product.id, count > 0), do: {:ok, count}
    end)
  end

  # Nothing judges a dismissed outlier while outliers are off for its
  # product, so it could only be cleared by a check long after the device
  # was back with its peers, or had left and returned. Clearing it as they
  # go off lets a device that stands out once they're back on be raised
  # afresh, as a dismissed flapping connection is once flapping is back on.
  # `compared` keeps the dismissals it can still find, for when only some
  # metrics are taken off or turned to flag one way.
  defp clear_dismissed_outliers(product_id, now, compared \\ []) do
    {count, _cleared} =
      episodes()
      |> where([a], a.product_id == ^product_id and a.detector == ^@peers and a.end_reason == :dismissed)
      |> where([a], is_nil(a.cleared_at))
      |> where(^not_found(compared))
      |> Repo.update_all(set: [cleared_at: now, updated_at: now])

    count
  end

  @doc """
  Ends a device's open anomalies as `:moved`, from `NervesHub.Devices.move/3` inside its transaction.

  The new product judges the device afresh, and its old product's check would
  otherwise find no readings and end them as `:offline` while it still
  reports. A move within the same product ends nothing. `device` is as it was
  before the move, so an Activity entry, written when the anomaly's product is
  on (never for a peers episode), stays with the organization it was raised
  in. Announces nothing: the move tells the device's open pages itself.
  """
  @spec end_for_move(Device.t(), Product.t()) :: {:ok, [Anomaly.t()]}
  def end_for_move(%Device{product_id: product_id}, %Product{id: product_id}), do: {:ok, []}

  def end_for_move(%Device{} = device, %Product{}) do
    now = DateTime.utc_now(:second)

    {_count, ended} =
      episodes()
      |> where([a], a.device_id == ^device.id and is_nil(a.ended_at))
      |> select([a], a)
      |> Repo.update_all(set: [ended_at: now, end_reason: :moved, updated_at: now])

    ended
    |> Enum.reject(&peers?/1)
    |> Repo.preload(:product)
    |> Enum.filter(&(&1.product.anomalies == :on))
    |> Enum.each(&(:ok = DeviceTemplates.audit_anomaly_ended(device, &1)))

    {:ok, ended}
  end

  ## The metrics a product watches

  # What a product watches until its members choose: each as
  # `{key, resolution, min_change}`, all rising. The numbers are the ones the
  # basic detector's rules were picked with (`docs/anomalies.md`).
  @default_metrics [
    {"cpu_usage_percent", 1.0, 5.0},
    {"load_5min", 0.1, 0.5},
    {"load_15min", 0.1, 0.5},
    {"mem_used_mb", 25.0, 50.0},
    {"disk_used_percentage", 1.0, 2.0}
  ]

  @doc """
  The metrics anomalies watch in a product that never chose its own: CPU,
  the 5 and 15 minute load averages, memory used and disk used, each when it
  rises.
  """
  @spec default_metrics() :: [Metric.t()]
  def default_metrics() do
    Enum.map(@default_metrics, fn {key, resolution, min_change} ->
      %Metric{key: key, direction: :up, resolution: resolution, min_change: min_change}
    end)
  end

  @doc "The metrics anomalies watch in a product, in order: its own list, or the defaults."
  @spec metrics(Product.t()) :: [Metric.t()]
  def metrics(%Product{anomaly_metrics: []}), do: default_metrics()
  def metrics(%Product{anomaly_metrics: metrics}), do: metrics

  @doc """
  Saves the metrics anomalies watch in a product, from a person's choices:
  a list of maps of `NervesHub.Anomalies.Metric` fields, in order, at most
  `Product.max_anomaly_metrics/0`.

  In one transaction it:

    * stores the list, or nothing if it's the defaults, so a later change to
      the defaults reaches the product, and moves the version on
      (`anomaly_metrics_version`);
    * ends every open anomaly, from any detector but the peers one, of a
      metric no longer watched that way (removed, or its direction changed)
      as `:switched_off`, with Activity entries if the product is on. One
      whose minimum change moved stays open, since it's judged against the
      range it kept;
    * queues the basic detector's ranges for the new version
      (`Workers.ComputeAnomalyBands`), where analytics is on and it raises
      anomalies in the product (`BasicDetector.raises_in?/1`);
    * writes an audit log entry for the product.

  Each detector judges a product only against ranges worked out with its
  current version, so nothing is raised under the old list once it's saved,
  and nothing under the new one until its ranges are ready.

  A list that's the same as the one watched now, in the same order, changes
  nothing and returns the product as it is.

  With `version:`, the version the person's list was started from, it's
  refused as `{:error, :stale}` if someone else has saved since, so one
  person's save doesn't quietly undo another's.
  """
  @spec save_metrics(Product.t(), [map()], AuditLogs.actor(), version: non_neg_integer()) ::
          {:ok, Product.t()} | {:error, :not_found | :stale | Ecto.Changeset.t()}
  def save_metrics(%Product{} = product, metrics, actor, opts \\ []) when is_list(metrics) do
    version = Keyword.get(opts, :version)

    Repo.transact(fn ->
      with {:ok, current} <- lock_product(product),
           :ok <- check_version(current, version),
           {:ok, %Product{anomaly_metrics: chosen}} <-
             current |> Product.anomaly_metrics_changeset(metrics) |> Ecto.Changeset.apply_action(:update) do
        was = metrics(current)

        if same_metrics?(chosen, was) do
          {:ok, {current, []}}
        else
          store_metrics(current, chosen, was, actor)
        end
      end
    end)
    |> case do
      {:ok, {product, ended}} ->
        Enum.each(ended, &broadcast/1)
        {:ok, product}

      error ->
        error
    end
  end

  defp check_version(_product, nil), do: :ok
  defp check_version(%Product{anomaly_metrics_version: version}, version), do: :ok
  defp check_version(_product, _version), do: {:error, :stale}

  @doc """
  The resolution a metric is saved with when a person chooses its minimum
  change: the step it moves in (a default metric's own, or `step`, worked out
  from its readings), but no more than `min_change`.

  A resolution wider than the minimum change would widen every usual range
  past it, so the minimum change chosen would never be the one judged. A
  default metric whose minimum change is put back gets its own resolution
  back too, so the list is the defaults again. A step of 0, from readings
  that differ only by float noise, gives the minimum change, since a
  resolution has to be above zero.
  """
  @spec resolution_for(String.t(), number(), number()) :: float()
  def resolution_for(key, min_change, step) do
    step = Enum.find_value(@default_metrics, step, fn {default, resolution, _min} -> default == key && resolution end)
    if step > 0, do: min(step, min_change) / 1, else: min_change / 1
  end

  defp store_metrics(product, chosen, was, actor) do
    stored = if same_metrics?(chosen, default_metrics()), do: [], else: chosen

    with {:ok, product} <- product |> Product.put_anomaly_metrics_changeset(stored) |> Repo.update(),
         :ok <- queue_ranges_for(product),
         ended = end_unwatched(product, chosen),
         :ok <- RefreshHealthStatus.enqueue_if(product.id, ended != []) do
      :ok = ProductTemplates.audit_anomaly_metrics_saved(actor, product, was, chosen)
      {:ok, {product, ended}}
    end
  end

  defp lock_product(%Product{id: id}) do
    Product
    |> where([p], p.id == ^id and is_nil(p.deleted_at))
    |> lock("FOR UPDATE")
    |> Repo.fetch()
  end

  defp same_metrics?(metrics, others), do: Enum.map(metrics, &Metric.to_map/1) == Enum.map(others, &Metric.to_map/1)

  # The product no longer raises these (`suspect/2` refuses them), and while
  # one is open the index on (device_id, key, detector) blocks a new one of
  # the same metric the other way.
  defp end_unwatched(product, watched) do
    watched = Enum.map(watched, &{&1.key, &1.direction})
    now = DateTime.utc_now(:second)

    unwatched =
      episodes()
      |> where([a], a.product_id == ^product.id and is_nil(a.ended_at) and a.detector != ^@peers)
      |> select([a], {a.id, a.key, a.direction})
      |> Repo.all()
      |> Enum.reject(fn {_id, key, direction} -> {key, direction} in watched end)
      |> Enum.map(fn {id, _key, _direction} -> id end)

    {_count, ended} =
      episodes()
      |> where([a], a.id in ^unwatched and is_nil(a.ended_at))
      |> select([a], a)
      |> Repo.update_all(set: [ended_at: now, end_reason: :switched_off, updated_at: now])

    if product.anomalies == :on do
      ended
      |> Repo.preload(:device)
      |> Enum.each(&(:ok = DeviceTemplates.audit_anomaly_ended(&1.device, &1)))
    end

    ended
  end

  # The new version has no ranges until they're worked out, so nothing new is
  # raised in the product until then. Queued in the transaction, so the job
  # only exists if the save commits. A product that's off gets its ranges when
  # it's switched on (`queue_ranges/2`).
  defp queue_ranges_for(%Product{} = product) do
    if Application.get_env(:nerves_hub, :analytics_enabled) and BasicDetector.raises_in?(product.anomalies) do
      args = %{product_id: product.id, metrics_version: product.anomaly_metrics_version}
      with {:ok, _job} <- args |> ComputeAnomalyBands.new() |> Oban.insert(), do: :ok
    else
      :ok
    end
  end

  @doc """
  The product with this ID, with its organization, unless it was deleted.

  For the server-admin page and the basic detector's jobs, which reach
  products in every organization, so it doesn't take a scope: the page
  checks the `server_role`. A number no product ID can be, such as one from
  a URL, is `{:error, :not_found}`.
  """
  @spec get_product(integer()) :: {:ok, Product.t()} | {:error, :not_found}
  def get_product(id) when not (is_integer(id) and id in 1..@max_id), do: {:error, :not_found}

  def get_product(id) do
    Product
    |> where([p], p.id == ^id and is_nil(p.deleted_at))
    |> preload(:org)
    |> Repo.fetch()
  end

  @doc """
  How far a product's usual ranges have got with the metrics it watches now
  (its `anomaly_metrics_version`), for the line on its Health signals page.

  The detectors counted are the basic one, where analytics is on and it
  raises anomalies in the product (`BasicDetector.raises_in?/1`), and any
  other that recorded ranges for the product (`record_ranges/3`) in the last
  day before `now`, so one that has stopped doesn't hold the line for ever.

    * `:none`: no detector is counted;
    * `:not_yet`: a counted detector has never worked them out;
    * `:working`: each has, but one only with an older version, as after a save;
    * `{:updated, at}`: each has, with this version, the last of them at `at`.
  """
  @spec ranges_status(Product.t(), DateTime.t()) :: :none | :not_yet | :working | {:updated, DateTime.t()}
  def ranges_status(%Product{} = product, %DateTime{} = now \\ DateTime.utc_now()) do
    basic = BasicDetector.detector()
    since = DateTime.add(now, -1, :day)
    runs = RangeRun |> where([r], r.product_id == ^product.id) |> Repo.all()
    others = Enum.filter(runs, &(&1.detector != basic and DateTime.after?(&1.ran_at, since)))

    counted =
      if Application.get_env(:nerves_hub, :analytics_enabled) and BasicDetector.raises_in?(product.anomalies),
        do: [Enum.find(runs, &(&1.detector == basic)) | others],
        else: others

    cond do
      counted == [] -> :none
      nil in counted -> :not_yet
      Enum.any?(counted, &(&1.metrics_version < product.anomaly_metrics_version)) -> :working
      true -> {:updated, counted |> Enum.map(& &1.ran_at) |> Enum.max(DateTime)}
    end
  end

  ## A person's reads

  @doc """
  How many anomalies are open in a product for each metric watched each way,
  as `{key, direction}`, from every detector but the peers one: what saving
  a list without that metric, or with it the other way, would end
  (`save_metrics/3`). Only those `scope` can see.
  """
  @spec open_counts(Scope.t(), Product.t()) :: %{optional({String.t(), :up | :down}) => pos_integer()}
  def open_counts(%Scope{} = scope, %Product{} = product) do
    Device
    |> where([d], d.product_id == ^product.id)
    |> visible_anomalies(scope)
    |> where([_d, a], a.product_id == ^product.id and is_nil(a.ended_at) and a.detector != ^@peers)
    |> group_by([_d, a], [a.key, a.direction])
    |> exclude(:select)
    |> select([_d, a], {{a.key, a.direction}, count(a.id)})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  A product's open outliers, the peers detector's episodes.

  What saving the metrics outliers compare, or turning them off, would end
  (`save_outliers/3`): each with which way it's out and how far, its
  `latest` median beside its group's `typical` one, so a raised minimum
  can say which it would leave behind. None for a member who sees only
  some devices, since every group is drawn from all of them.
  """
  @spec open_outliers(Scope.t(), Product.t()) :: [
          %{
            device_id: pos_integer(),
            key: String.t(),
            stage: :suspected | :confirmed,
            direction: :up | :down,
            latest: float() | nil,
            typical: float() | nil
          }
        ]
  def open_outliers(%Scope{} = scope, %Product{} = product) do
    if Scope.devices_limited?(scope), do: [], else: read_open_outliers(scope, product)
  end

  defp read_open_outliers(scope, product) do
    Device
    |> where([d], d.product_id == ^product.id)
    |> visible_anomalies(scope)
    |> where([_d, a], a.product_id == ^product.id and is_nil(a.ended_at) and a.detector == ^@peers)
    |> exclude(:select)
    |> select([_d, a], %{
      device_id: a.device_id,
      key: a.key,
      stage: a.stage,
      direction: a.direction,
      latest: a.latest,
      typical: a.typical
    })
    |> Repo.all()
  end

  @doc """
  A device's open anomalies against its own history, newest first, if `scope` can see them.

  The peers detector's are left out: the Health tab shows the device beside
  its peers itself.
  """
  @spec open_for_device(Scope.t(), Device.t()) :: [Anomaly.t()]
  def open_for_device(%Scope{} = scope, %Device{} = device) do
    scope
    |> device_query(device)
    |> where([_d, a], is_nil(a.ended_at) and a.detector != ^PeersDetector.detector())
    |> order_by([_d, a], desc: a.started_at, desc: a.id)
    |> Repo.all()
  end

  @doc """
  A device's anomalies against its own history that were open at any time from `from` to `until`, oldest first.

  Only those `scope` can see. The peers detector's are left out, as in
  `open_for_device/2`.
  """
  @spec for_device(Scope.t(), Device.t(), DateTime.t(), DateTime.t()) :: [Anomaly.t()]
  def for_device(%Scope{} = scope, %Device{} = device, %DateTime{} = from, %DateTime{} = until) do
    scope
    |> device_query(device)
    |> where([_d, a], a.detector != ^PeersDetector.detector())
    |> where([_d, a], a.started_at <= ^until)
    |> where([_d, a], is_nil(a.ended_at) or a.ended_at >= ^from)
    |> order_by([_d, a], asc: a.started_at, asc: a.id)
    |> Repo.all()
  end

  @doc """
  The open anomalies of each of `device_ids` that `scope` can see, keyed by device ID.

  For the devices list's rows and peek: what each device's own detectors
  found, newest first, then the peers detector's, furthest from its peers
  first. A device with none isn't a key. The peers detector's are left out
  for a scope that sees only some devices (`Scope.devices_limited?/1`), since
  a device's peers are drawn from all of them, and where outliers are off for
  the product or the platform (`Outliers.enabled?/1`).
  """
  @spec open_for_devices(Scope.t(), Product.t(), [pos_integer()]) :: %{pos_integer() => [Anomaly.t()]}
  def open_for_devices(_scope, _product, []), do: %{}

  def open_for_devices(%Scope{} = scope, %Product{} = product, device_ids) do
    if visible?(scope, product) do
      Device
      |> where([d], d.id in ^device_ids and d.product_id == ^product.id)
      |> visible_anomalies(scope)
      |> where([_d, a], is_nil(a.ended_at))
      |> maybe_without_peers(Scope.devices_limited?(scope) or not Outliers.enabled?(product))
      |> Repo.all()
      |> Enum.group_by(& &1.device_id)
      |> Map.new(fn {device_id, anomalies} -> {device_id, Enum.sort_by(anomalies, &open_order/1)} end)
    else
      %{}
    end
  end

  defp maybe_without_peers(query, false), do: query
  defp maybe_without_peers(query, true), do: where(query, [_d, a], a.detector != ^PeersDetector.detector())

  # A device's own anomalies first, newest first, then how it's unlike its
  # peers, furthest out first.
  defp open_order(%Anomaly{detector: @peers} = anomaly),
    do: {1, -abs((anomaly.metadata || %{})["score"] || 0), anomaly.id}

  defp open_order(%Anomaly{} = anomaly), do: {0, -DateTime.to_unix(anomaly.started_at), anomaly.id}

  @doc "Whether an anomaly is the peers detector's: a device unlike its peers."
  @spec peers?(%{required(:detector) => String.t(), optional(any()) => any()}) :: boolean()
  def peers?(%{detector: detector}), do: detector == PeersDetector.detector()

  @doc """
  The firmware version a device was updated to in the 7 days before an anomaly began, or nil if it wasn't.

  Its first firmware isn't an update, so only an install with another before
  it counts. Takes an anomaly already read through a scope.
  """
  @spec update_before(Anomaly.t()) :: String.t() | nil
  def update_before(%Anomaly{device_id: device_id, started_at: started_at}) do
    installs =
      DeviceFirmware
      |> where([f], f.device_id == ^device_id and f.inserted_at <= ^started_at)
      |> order_by([f], desc: f.inserted_at)
      |> limit(2)
      |> Repo.all()

    case installs do
      [latest, _earlier] ->
        if DateTime.diff(started_at, latest.inserted_at, :day) < 7, do: latest.firmware_metadata.version

      _first_or_none ->
        nil
    end
  end

  defp device_query(scope, device) do
    Device
    |> where([d], d.id == ^device.id)
    |> visible_anomalies(scope)
  end

  # Every query here starts from these, or joins them with the same
  # condition, so a detection of another kind is never shown as an anomaly,
  # ended with them, or given to a detector.
  defp episodes(), do: where(Anomaly, [a], a.kind in ^@kinds)

  # The anomalies of `devices` that `scope` can see: on devices it sees
  # (`where_visible/2` needs the device as the first binding), raised in the
  # device's organization, in a product whose mode shows them to it. A device
  # moved to another product keeps the anomalies it had there, ended by the
  # move (`end_for_move/2`) and shown by that product's mode; one moved to
  # another organization leaves them behind.
  defp visible_anomalies(devices, scope) do
    admin? = match?(%Scope{user: %User{server_role: :admin}}, scope)

    devices
    |> Visibility.where_visible(scope)
    |> join(:inner, [d], a in Anomaly, on: a.device_id == d.id and a.org_id == d.org_id and a.kind in ^@kinds)
    |> join(:inner, [_d, a], p in Product, on: p.id == a.product_id)
    |> where([_d, _a, p], p.anomalies == :on or (p.anomalies == :preview and ^admin?))
    |> select([_d, a], a)
  end

  @doc """
  Dismisses an open anomaly or outlier as `:expected` (it changed on purpose) or `:not_a_problem` (a false alarm).

  Either way an anomaly's usual range is relearned from after the dismissal
  (`dismissed_since/2`), and an outlier keeps its device and metric quiet
  until the device is back with its peers or on other firmware
  (`dismissed_outliers/1`). The optional note is up to `Anomaly.note_max_length/0` characters. Finds it
  through `scope`, and only among the devices of the scope's organization,
  where its caller checked `anomaly:dismiss`: one the scope can't see, an
  outlier for a scope that sees only some devices, one in another of the
  user's organizations, or one that has already ended, is
  `{:error, :not_found}`.
  """
  @spec dismiss(Scope.t(), pos_integer(), :expected | :not_a_problem, String.t() | nil) ::
          {:ok, Anomaly.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def dismiss(%Scope{user: %User{} = user, org: %Org{}} = scope, id, feedback, note)
      when feedback in [:expected, :not_a_problem] do
    Repo.transact(fn ->
      with {:ok, visible} <- fetch_open_visible(scope, id),
           :ok <- Status.lock_all([visible.device_id]),
           {:ok, anomaly} <- lock_open(visible.id),
           {:ok, anomaly} <- dismiss_locked_one(anomaly, user, feedback, note) do
        {:ok, {anomaly, Status.update([anomaly.device_id])}}
      end
    end)
    |> Status.announced()
    |> tap(fn
      {:ok, anomaly} -> broadcast(anomaly)
      _error -> :ok
    end)
  end

  @doc """
  The open anomalies and outliers among `ids` that `scope` sees, as
  `dismiss/4` finds one, each as `{id, device_id}`: for
  `NervesHub.HealthDetections.dismiss_all/4` to lock their devices' health
  rows before `dismiss_locked/4`.
  """
  @spec open_visible(Scope.t(), [pos_integer()]) :: [{pos_integer(), pos_integer()}]
  def open_visible(_scope, []), do: []

  def open_visible(%Scope{org: %Org{id: org_id}} = scope, ids) when is_list(ids) do
    Device
    |> where([d], d.org_id == ^org_id)
    |> visible_anomalies(scope)
    |> where([_d, a], a.id in ^ids and is_nil(a.ended_at))
    |> maybe_without_peers(Scope.devices_limited?(scope))
    |> exclude(:select)
    |> select([_d, a], {a.id, a.device_id})
    |> Repo.all()
  end

  @doc """
  Dismisses each of `ids` that is still open, as `dismiss/4` dismisses one,
  inside the caller's transaction, as `user`. The caller found them with
  `open_visible/2` and locked their devices' health rows
  (`NervesHub.HealthDetections.Status.lock_all/1`), and works out the
  devices' status afterwards. Gives the ones dismissed, for
  `broadcast_dismissed/1` once the transaction commits, or the first
  changeset that failed (a note too long), which the caller rolls back.
  """
  @spec dismiss_locked([pos_integer()], User.t(), :expected | :not_a_problem, String.t() | nil) ::
          {:ok, [Anomaly.t()]} | {:error, Ecto.Changeset.t()}
  def dismiss_locked([], _user, _feedback, _note), do: {:ok, []}

  def dismiss_locked(ids, %User{} = user, feedback, note) when feedback in [:expected, :not_a_problem] do
    episodes()
    |> where([a], a.id in ^ids and is_nil(a.ended_at))
    |> order_by([a], a.id)
    |> lock("FOR UPDATE")
    |> Repo.all()
    |> Repo.preload([:device, :product])
    |> Enum.reduce_while({:ok, []}, fn anomaly, {:ok, dismissed} ->
      case dismiss_locked_one(anomaly, user, feedback, note) do
        {:ok, anomaly} -> {:cont, {:ok, [anomaly | dismissed]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, dismissed} -> {:ok, Enum.reverse(dismissed)}
      error -> error
    end
  end

  @doc """
  Tells the device pages open on `anomalies`, which `dismiss_locked/4`
  dismissed, once the transaction that did it has committed.
  """
  @spec broadcast_dismissed([Anomaly.t()]) :: :ok
  def broadcast_dismissed(anomalies) when is_list(anomalies), do: Enum.each(anomalies, &broadcast/1)

  # An open anomaly, locked, dismissed with its Activity entry.
  defp dismiss_locked_one(anomaly, user, feedback, note) do
    with {:ok, dismissed} <-
           anomaly |> Anomaly.dismiss_changeset(user, %{feedback: feedback, note: note}) |> Repo.update() do
      :ok = audit(:dismissed, dismissed, user)
      {:ok, dismissed}
    end
  end

  @doc """
  The feedback a dismissal form sends (`"expected"` or `"not_a_problem"`) as
  the atom `dismiss/4` takes, or `:error` for anything else.
  """
  @spec parse_feedback(term()) :: {:ok, :expected | :not_a_problem} | :error
  def parse_feedback(feedback) when is_binary(feedback) do
    case Enum.find(Anomaly.feedback(), &(Atom.to_string(&1) == feedback)) do
      nil -> :error
      feedback -> {:ok, feedback}
    end
  end

  def parse_feedback(_feedback), do: :error

  # A device's peers are drawn from all of the product's devices, so an
  # outlier is only for a scope that sees every one, as everywhere it shows.
  defp fetch_open_visible(%Scope{org: %Org{id: org_id}} = scope, id) do
    Device
    |> where([d], d.org_id == ^org_id)
    |> visible_anomalies(scope)
    |> where([_d, a], a.id == ^id and is_nil(a.ended_at))
    |> maybe_without_peers(Scope.devices_limited?(scope))
    |> Repo.fetch()
  end

  @doc """
  Says whether an anomaly that has ended was `:useful` or `:not_useful`, as the scope's user.

  Only once, and only for one that ended some other way than a dismissal,
  which already says what it was. Finds it through `scope`, among the devices
  of the scope's organization, where its caller checked `anomaly:feedback`:
  one the scope can't see, one in another of the user's organizations, one
  still open, one dismissed or one of the peers detector's is
  `{:error, :not_found}`, and one already rated `{:error, :already_rated}`.
  Writes an Activity entry while the product is on.
  """
  @spec rate(Scope.t(), pos_integer(), :useful | :not_useful) ::
          {:ok, Anomaly.t()} | {:error, :not_found | :already_rated | Ecto.Changeset.t()}
  def rate(%Scope{user: %User{} = user, org: %Org{id: org_id}} = scope, id, rating)
      when rating in [:useful, :not_useful] do
    Repo.transact(fn ->
      with {:ok, visible} <-
             Device
             |> where([d], d.org_id == ^org_id)
             |> visible_anomalies(scope)
             |> where([_d, a], a.id == ^id and not is_nil(a.ended_at) and a.end_reason != :dismissed)
             |> where([_d, a], a.detector != ^PeersDetector.detector())
             |> Repo.fetch(),
           {:ok, anomaly} <- episodes() |> where(id: ^visible.id) |> lock("FOR UPDATE") |> Repo.fetch(),
           :ok <- if(is_nil(anomaly.rating), do: :ok, else: {:error, :already_rated}),
           {:ok, anomaly} <- anomaly |> Anomaly.rate_changeset(user, rating) |> Repo.update() do
        :ok = audit(:rated, anomaly, user)
        {:ok, anomaly}
      end
    end)
  end

  ## The product's Health signals page

  @doc """
  When each device with an anomaly open in `product` that `scope` can see
  started its longest running one, by device ID.

  Leaves out the peers detector's and those of deleted devices, one row per
  device, for the Health signals page's count of devices and the lists that
  rank devices by how long their anomaly has been open. Empty where the
  scope can't see the product's anomalies.
  """
  @spec open_since_by_device(Scope.t(), Product.t()) :: %{pos_integer() => DateTime.t()}
  def open_since_by_device(%Scope{} = scope, %Product{} = product) do
    if visible?(scope, product) do
      scope
      |> page_query(product)
      |> where([_d, a], is_nil(a.ended_at))
      |> group_by([_d, a], a.device_id)
      |> exclude(:select)
      |> select([_d, a], {a.device_id, min(a.started_at)})
      |> Repo.all()
      |> Map.new()
    else
      %{}
    end
  end

  @doc """
  The open anomalies of each of `device_ids` that `scope` can see, the
  longest running first, keyed by device ID.

  The peers detector's are left out, as `open_since_by_device/2` leaves them out. A device
  with none isn't a key, and the map is empty where the scope can't see the
  product's anomalies. Each comes with its device, with its latest
  connection.
  """
  @spec open_on_devices(Scope.t(), Product.t(), [pos_integer()]) :: %{pos_integer() => [Anomaly.t()]}
  def open_on_devices(_scope, _product, []), do: %{}

  def open_on_devices(%Scope{} = scope, %Product{} = product, device_ids) do
    if visible?(scope, product) do
      scope
      |> page_query(product)
      |> where([d, a], d.id in ^device_ids and is_nil(a.ended_at))
      |> order_by([_d, a], asc: a.started_at, asc: a.id)
      |> Repo.all()
      |> Repo.preload(device: :latest_connection)
      |> Enum.group_by(& &1.device_id)
    else
      %{}
    end
  end

  @doc """
  The version of each firmware `anomalies` were raised on, keyed by its UUID.

  A firmware that was never uploaded to the product has no key.
  """
  @spec firmware_versions(Product.t(), [Anomaly.t()]) :: %{String.t() => String.t()}
  def firmware_versions(%Product{} = product, anomalies) do
    uuids = for %Anomaly{firmware_uuid: uuid} <- anomalies, uuid, uniq: true, do: uuid

    if uuids == [] do
      %{}
    else
      Firmware
      |> where([f], f.product_id == ^product.id and f.uuid in ^uuids)
      |> select([f], {f.uuid, f.version})
      |> Repo.all()
      |> Map.new()
    end
  end

  @doc """
  The firmware version each anomaly that ended `:reset` was reset by, keyed by
  the anomaly's ID: the device's first install after the anomaly started of
  firmware other than the one it was raised on.

  Not the install last before it ended: the basic detector ends one at the
  start of the first quarter-hour read on the new firmware, which can come
  before the install was recorded. Takes anomalies already read through a
  scope. One whose device has no such install has no key.
  """
  @spec reset_versions([Anomaly.t()]) :: %{pos_integer() => String.t()}
  def reset_versions(anomalies) do
    reset = for %Anomaly{end_reason: :reset} = anomaly <- anomalies, do: anomaly.id

    if reset == [] do
      %{}
    else
      installs =
        from(f in DeviceFirmware,
          where: f.device_id == parent_as(:anomaly).device_id and f.inserted_at > parent_as(:anomaly).started_at,
          where:
            fragment("(?->>'uuid') IS DISTINCT FROM ?::text", f.firmware_metadata, parent_as(:anomaly).firmware_uuid),
          order_by: [asc: f.inserted_at],
          limit: 1,
          select: %{version: fragment("?->>'version'", f.firmware_metadata)}
        )

      from(a in episodes(), as: :anomaly)
      |> where([a], a.id in ^reset)
      |> join(:inner_lateral, [a], f in subquery(installs), on: true)
      |> select([a, f], {a.id, f.version})
      |> Repo.all()
      |> Map.new()
    end
  end

  @doc """
  How many of the devices `scope` can see in `product` were updated in the
  last day, by the version they run: a version and its count, most devices
  first.

  The basic detector learns a device's range again on new firmware, from a
  day of its readings, so until then it doesn't judge it. A device's first
  install isn't an update.
  """
  @spec recently_updated(Scope.t(), Product.t(), DateTime.t()) :: [{String.t(), pos_integer()}]
  def recently_updated(%Scope{} = scope, %Product{} = product, now \\ DateTime.utc_now()) do
    since = DateTime.add(now, -1, :day)

    earlier =
      from(e in DeviceFirmware,
        where: e.device_id == parent_as(:install).device_id and e.inserted_at < parent_as(:install).inserted_at
      )

    updates =
      from(f in DeviceFirmware,
        as: :install,
        where: f.device_id == parent_as(:device).id and f.inserted_at >= ^since,
        where: exists(earlier)
      )

    from(d in Device, as: :device)
    |> where([d], d.product_id == ^product.id and is_nil(d.deleted_at))
    |> Visibility.where_visible(scope)
    |> where([d], exists(updates))
    |> group_by([d], fragment("?->>'version'", d.firmware_metadata))
    |> select([d], {fragment("?->>'version'", d.firmware_metadata), count()})
    |> Repo.all()
    |> Enum.reject(fn {version, _count} -> is_nil(version) end)
    |> Enum.sort_by(fn {version, count} -> {-count, version} end)
  end

  @doc """
  The last day of each anomaly's metric on its device, as 15-minute means, oldest first, keyed by `{device_id, key}`.

  For the Anomalies tab's sparklines, read from ClickHouse. Takes anomalies
  already read through a scope. `{:error, :analytics_off}` where analytics
  is off.
  """
  @spec last_day(Product.t(), [Anomaly.t()], DateTime.t()) ::
          {:ok, %{{pos_integer(), String.t()} => [{DateTime.t(), float()}]}} | {:error, term()}
  def last_day(product, anomalies, now \\ DateTime.utc_now())

  def last_day(_product, [], _now), do: {:ok, %{}}

  def last_day(%Product{id: product_id}, anomalies, now) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      wanted = MapSet.new(anomalies, &{&1.device_id, &1.key})

      params = [
        product_id,
        wanted |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
        wanted |> Enum.map(&elem(&1, 1)) |> Enum.uniq(),
        DateTime.add(now, -1, :day),
        now
      ]

      case AnalyticsRepo.query(last_day_sql(), params, timeout: to_timeout(second: 30)) do
        {:ok, %{rows: rows}} ->
          {:ok,
           rows
           |> Enum.filter(fn [device_id, key | _] -> MapSet.member?(wanted, {device_id, key}) end)
           |> Enum.group_by(fn [device_id, key | _] -> {device_id, key} end, fn [_device_id, _key, at, mean] ->
             {DateTime.from_naive!(at, "Etc/UTC"), mean}
           end)}

        {:error, error} ->
          {:error, error}
      end
    else
      {:error, :analytics_off}
    end
  end

  # Every device and key asked for, so a device's other anomalies come back
  # too, and are dropped afterwards.
  defp last_day_sql() do
    """
    SELECT
      device_id,
      toString(key),
      toDateTime(toStartOfFifteenMinutes(timestamp), 'UTC') AS quarter,
      avg(value)
    FROM device_metrics
    WHERE product_id = {$0:UInt64}
      AND device_id IN {$1:Array(UInt64)}
      AND key IN {$2:Array(String)}
      AND timestamp >= {$3:DateTime64(6, 'UTC')}
      AND timestamp < {$4:DateTime64(6, 'UTC')}
      AND abs(value) < 1e15
    GROUP BY device_id, key, quarter
    ORDER BY device_id, key, quarter
    """
  end

  defp page_query(scope, product) do
    Device
    |> where([d], is_nil(d.deleted_at))
    |> visible_anomalies(scope)
    |> where([_d, a], a.product_id == ^product.id and a.detector != ^PeersDetector.detector())
  end

  ## A server admin's reads

  @doc """
  The products a server admin's search names: the one with that ID, or those whose name contains it.

  Searches every organization, preloads each product's organization, and
  returns at most 20, never a deleted one, and `[]` for a blank search. For
  the server-admin page, whose caller checks the `server_role`.
  """
  @spec find_products(String.t()) :: [Product.t()]
  def find_products(search) do
    search = String.trim(search)

    query =
      case Integer.parse(search) do
        {id, ""} when id in 1..@max_id -> where(Product, [p], p.id == ^id)
        _name -> where(Product, [p], ilike(p.name, ^"%#{ListQuery.escape_like(search)}%"))
      end

    if search == "" do
      []
    else
      query
      |> where([p], is_nil(p.deleted_at))
      |> order_by([p], asc: p.name, asc: p.id)
      |> limit(20)
      |> preload(:org)
      |> Repo.all()
    end
  end

  @doc """
  A product's open anomalies, then the latest `limit` that ended, each with its device.

  For the server-admin page, which reaches products in every organization, so
  it doesn't take a scope: its caller checks the `server_role`.
  """
  @spec list_for_product(Product.t(), pos_integer()) :: %{open: [Anomaly.t()], ended: [Anomaly.t()]}
  def list_for_product(%Product{id: product_id}, limit \\ 50) do
    base = episodes() |> where(product_id: ^product_id) |> preload(:device)

    %{
      open: base |> where([a], is_nil(a.ended_at)) |> order_by(desc: :started_at, desc: :id) |> Repo.all(),
      ended:
        base
        |> where([a], not is_nil(a.ended_at))
        |> order_by(desc: :ended_at, desc: :id)
        |> limit(^limit)
        |> Repo.all()
    }
  end

  @doc """
  How many anomalies each detector and version has raised in a product, and
  how many of those a person dismissed or rated, by what they said.

  For the server-admin page.
  """
  @spec counts_by_detector(Product.t()) :: [
          %{
            detector: String.t(),
            detector_version: String.t(),
            total: non_neg_integer(),
            open: non_neg_integer(),
            confirmed: non_neg_integer(),
            expected: non_neg_integer(),
            not_a_problem: non_neg_integer(),
            useful: non_neg_integer(),
            not_useful: non_neg_integer()
          }
        ]
  def counts_by_detector(%Product{id: product_id}) do
    episodes()
    |> where(product_id: ^product_id)
    |> group_by([a], [a.detector, a.detector_version])
    |> order_by([a], [a.detector, desc: a.detector_version])
    |> select([a], %{
      detector: a.detector,
      detector_version: a.detector_version,
      total: count(),
      open: filter(count(), is_nil(a.ended_at)),
      confirmed: filter(count(), not is_nil(a.confirmed_at)),
      expected: filter(count(), a.feedback == :expected),
      not_a_problem: filter(count(), a.feedback == :not_a_problem),
      useful: filter(count(), a.rating == :useful),
      not_useful: filter(count(), a.rating == :not_useful)
    })
    |> Repo.all()
  end

  ## A detector's reads and writes

  @doc """
  The IDs of the products whose devices are judged: every one that isn't
  `:off` and wasn't deleted, or none where the instance has anomalies off
  (`enabled?/0`).

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec judged_product_ids() :: [pos_integer()]
  def judged_product_ids() do
    if enabled?() do
      judged_products_query()
      |> select([p], p.id)
      |> Repo.all()
    else
      []
    end
  end

  @doc """
  The products whose devices are judged, as `judged_product_ids/0` finds
  them, each with the metrics it watches, in order, and their version:

      [%{product_id: 78, metrics_version: 3,
         metrics: [%{key: "mem_used_mb", direction: :up, resolution: 25.0, min_change: 50.0}, ...]}]

  A detector judges each product's metrics with these numbers and
  directions, and only against ranges it worked out with this
  `metrics_version`, so nothing is raised under a list that has since been
  saved over. When the version moves on, it works its ranges out again and
  says so with `record_ranges/3`.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec judged_products() :: [
          %{
            product_id: pos_integer(),
            metrics_version: non_neg_integer(),
            metrics: [%{key: String.t(), direction: :up | :down, resolution: float(), min_change: float()}]
          }
        ]
  def judged_products() do
    if enabled?() do
      judged_products_query()
      |> select([p], struct(p, [:id, :anomaly_metrics, :anomaly_metrics_version]))
      |> Repo.all()
      |> Enum.map(fn product ->
        %{
          product_id: product.id,
          metrics_version: product.anomaly_metrics_version,
          metrics: product |> metrics() |> Enum.map(&Metric.to_map/1)
        }
      end)
    else
      []
    end
  end

  # The products `judged_product_ids/0` and `judged_products/0` give, in ID
  # order, so both always agree on which they are.
  defp judged_products_query() do
    Product
    |> where([p], p.anomalies != :off)
    |> where([p], is_nil(p.deleted_at))
    |> order_by(:id)
  end

  @doc """
  Records that `detector` has worked out a product's usual ranges with
  version `metrics_version` of its metrics (`judged_products/0`), so a page
  can say when a save has taken effect.

  Keeps the newest version each detector has recorded: a run that began
  before a save and finished after it doesn't move it back. A product that
  doesn't exist records nothing. Always `:ok`.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec record_ranges(pos_integer(), String.t(), non_neg_integer()) :: :ok
  def record_ranges(product_id, detector, metrics_version)
      when is_integer(product_id) and is_binary(detector) and is_integer(metrics_version) and metrics_version >= 0 do
    now = DateTime.utc_now(:second)

    run =
      from(p in Product,
        where: p.id == ^product_id,
        select: %{
          product_id: p.id,
          detector: type(^detector, :string),
          metrics_version: type(^metrics_version, :integer),
          ran_at: type(^now, :utc_datetime)
        }
      )

    newer =
      from(r in RangeRun,
        where: fragment("EXCLUDED.metrics_version") >= r.metrics_version,
        update: [set: [metrics_version: fragment("EXCLUDED.metrics_version"), ran_at: fragment("EXCLUDED.ran_at")]]
      )

    {_count, _rows} = Repo.insert_all(RangeRun, run, on_conflict: newer, conflict_target: [:product_id, :detector])
    :ok
  end

  @doc """
  A product's open anomalies from `detector`, for a check to judge.

  Each is a plain map with the fields `suspect/2` returns. Another detector's
  open anomalies, even on the same device and metric, aren't among them.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec open_for_product(pos_integer(), String.t()) :: [map()]
  def open_for_product(product_id, detector) do
    episodes()
    |> where(product_id: ^product_id, detector: ^detector)
    |> where([a], is_nil(a.ended_at))
    |> Repo.all()
    |> Enum.map(&to_map/1)
  end

  @doc """
  The anomalies people dismissed in a product since `since`, newest first, as
  `%{device_id, key, detector, feedback_at}`.

  A detector learns a metric's range again from after a dismissal of either
  kind, so the level a person dismissed doesn't raise it again.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec dismissed_since(pos_integer(), DateTime.t()) :: [map()]
  def dismissed_since(product_id, %DateTime{} = since) do
    episodes()
    |> where(product_id: ^product_id, end_reason: :dismissed)
    # The peers detector learns no range, so its dismissals aren't asked for.
    |> where([a], a.detector != ^@peers)
    |> where([a], a.feedback_at >= ^since)
    |> order_by(desc: :feedback_at)
    |> select([a], %{device_id: a.device_id, key: a.key, detector: a.detector, feedback_at: a.feedback_at})
    |> Repo.all()
  end

  @doc """
  The outliers people dismissed in a product that haven't been cleared, as `%{id, device_id, key, firmware_uuid}`.

  `firmware_uuid` is the firmware it was dismissed on. The peers detector
  raises nothing new for these, and clears each once its device is back
  with its peers on that metric or on other firmware (`clear_outliers/2`).
  Switching the product's outliers or anomalies off clears them all.
  """
  @spec dismissed_outliers(pos_integer()) :: [
          %{id: pos_integer(), device_id: pos_integer(), key: String.t(), firmware_uuid: Ecto.UUID.t() | nil}
        ]
  def dismissed_outliers(product_id) do
    episodes()
    |> where(product_id: ^product_id, detector: ^@peers, end_reason: :dismissed)
    |> where([a], is_nil(a.cleared_at))
    |> select([a], %{id: a.id, device_id: a.device_id, key: a.key, firmware_uuid: a.firmware_uuid})
    |> Repo.all()
  end

  @doc """
  Clears the dismissed outliers `ids` at `now`, once their devices are back
  with their peers or on other firmware, so standing out again raises a new
  one. Gives how many it cleared.
  """
  @spec clear_outliers([pos_integer()], DateTime.t()) :: non_neg_integer()
  def clear_outliers([], _now), do: 0

  def clear_outliers(ids, %DateTime{} = now) do
    now = DateTime.truncate(now, :second)

    {count, _rows} =
      episodes()
      |> where([a], a.id in ^ids and a.detector == ^@peers and a.end_reason == :dismissed and is_nil(a.cleared_at))
      |> Repo.update_all(set: [cleared_at: now, updated_at: DateTime.to_naive(now)])

    count
  end

  @doc """
  Raises a suspected anomaly on a device in the product from `attrs`, the
  fields a detector fills in (`Anomaly.create_changeset/2`).

  The device has to be in the product, and the product has to be judged: one
  that's `:off` is `{:error, :off}`, even for a check that began before it
  was switched off, and so is every product where the instance has anomalies
  off (`enabled?/0`). A metric the product doesn't watch, or doesn't watch
  that way (`metrics/1`), is `{:error, :not_watched}`, even for a check that
  began before the list was saved over, since nothing would end an anomaly
  raised then. The peers detector judges its own families, so it's never
  refused this way. One already open for the same device, metric and
  detector stays as it is, and this returns `{:error, :already_open}`, so a
  check that runs twice raises nothing new. Another detector's open anomaly
  of the same device and metric doesn't count: each detector has its own.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec suspect(pos_integer(), map()) ::
          {:ok, map()} | {:error, :not_found | :off | :not_watched | :already_open | Ecto.Changeset.t()}
  def suspect(product_id, attrs) do
    [result] = suspect_all(product_id, [attrs])
    result
  end

  # A check reads the metrics a product watches before its ClickHouse query,
  # so one that began before a save can come back with a metric the save
  # stopped watching, after the save ended its anomalies (`end_unwatched/2`).
  # `product` is the row share-locked by `lock_judged_product/1`, so a save
  # has either committed or waits for this. The peers detector judges its own
  # families, not the product's metrics.
  defp watched?(product, changeset) do
    case Ecto.Changeset.get_field(changeset, :detector) do
      @peers ->
        true

      _detector ->
        key = Ecto.Changeset.get_field(changeset, :key)
        direction = Ecto.Changeset.get_field(changeset, :direction)
        Enum.any?(metrics(product), &(&1.key == key and &1.direction == direction))
    end
  end

  @doc """
  Raises many suspected anomalies in a product at once, each as `suspect/2`
  does: `attrs_list` is a list of the attributes `suspect/2` takes.

  Returns what `suspect/2` would have returned for each, in the order given.
  It locks the product once, reads every device in one query and inserts the
  anomalies in one INSERT per 1,000, so raising many takes no more queries
  than raising one (`suspect/2` is this for a list of one). Two for the same
  device, metric and detector raise one anomaly, and the later is
  `{:error, :already_open}`. A `device_id` that isn't an id is
  `{:error, :not_found}`.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec suspect_all(pos_integer(), [map()]) :: [
          {:ok, map()} | {:error, :not_found | :off | :not_watched | :already_open | Ecto.Changeset.t()}
        ]
  def suspect_all(_product_id, []), do: []

  def suspect_all(product_id, attrs_list) do
    Repo.transact(fn ->
      with {:ok, product} <- lock_judged_product(product_id) do
        {:ok, insert_all_suspected(product, attrs_list)}
      end
    end)
    |> case do
      {:ok, results} ->
        Enum.map(results, fn
          {:ok, anomaly} ->
            broadcast(anomaly)
            {:ok, to_map(anomaly)}

          refused ->
            refused
        end)

      {:error, reason} ->
        List.duplicate({:error, reason}, length(attrs_list))
    end
  end

  # Refuses each of `attrs_list` as `suspect/2` would, in the same order of
  # reasons, and inserts the rest together.
  defp insert_all_suspected(product, attrs_list) do
    changesets = Enum.map(attrs_list, &Anomaly.create_changeset(product, &1))
    devices = devices_in(product, Enum.map(changesets, &Ecto.Changeset.get_field(&1, :device_id)))
    {judged, _raising} = Enum.map_reduce(changesets, MapSet.new(), &judge_suspected(product, devices, &1, &2))

    inserted =
      judged
      |> Enum.flat_map(fn
        {:insert, _series, changeset} -> [changeset]
        _refused -> []
      end)
      |> insert_suspected_rows()
      |> Map.new(&{{&1.device_id, &1.key, &1.detector}, &1})

    results = Enum.map(judged, &raised(inserted, &1))

    if product.anomalies == :on do
      results
      |> Enum.flat_map(fn
        {:ok, %Anomaly{} = anomaly} ->
          if peers?(anomaly),
            do: [],
            else: [DeviceTemplates.anomaly_suspected_entry(Map.fetch!(devices, anomaly.device_id), anomaly)]

        _refused ->
          []
      end)
      |> AuditLogs.audit_all!()
    end

    results
  end

  # Whether to insert `changeset`, or why it's refused. `raising` holds the
  # device, metric and detector of each before it that will be inserted.
  defp judge_suspected(product, devices, changeset, raising) do
    device_id = Ecto.Changeset.get_field(changeset, :device_id)
    series = {device_id, Ecto.Changeset.get_field(changeset, :key), Ecto.Changeset.get_field(changeset, :detector)}

    cond do
      not Map.has_key?(devices, device_id) -> {{:error, :not_found}, raising}
      not changeset.valid? -> {{:error, changeset}, raising}
      not watched?(product, changeset) -> {{:error, :not_watched}, raising}
      MapSet.member?(raising, series) -> {{:error, :already_open}, raising}
      true -> {{:insert, series, changeset}, MapSet.put(raising, series)}
    end
  end

  # What `suspect/2` would have returned for one judged to be inserted. One
  # already open in the database isn't returned by the insert.
  defp raised(inserted, {:insert, series, _changeset}) do
    case Map.fetch(inserted, series) do
      {:ok, anomaly} -> {:ok, anomaly}
      :error -> {:error, :already_open}
    end
  end

  defp raised(_inserted, refused), do: refused

  # The devices of `device_ids` in the product, unless deleted, by ID. The
  # key share lock keeps each from being deleted before the insert, whose
  # foreign key would then fail every anomaly in it, where `suspect/2`
  # turns that into a changeset error for its one.
  defp devices_in(product, device_ids) do
    device_ids
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> case do
      [] ->
        %{}

      ids ->
        Device
        |> where([d], d.id in ^ids and d.product_id == ^product.id)
        |> where([d], is_nil(d.deleted_at))
        |> order_by([d], d.id)
        |> lock("FOR KEY SHARE")
        |> Repo.all()
        |> Map.new(&{&1.id, &1})
    end
  end

  # The fields `Repo.insert/2` would send for each, which leaves out those
  # that are nil so the database's defaults apply, with one INSERT per
  # `@rows_per_write`. Those already open aren't inserted or returned.
  defp insert_suspected_rows([]), do: []

  defp insert_suspected_rows(changesets) do
    now = NaiveDateTime.utc_now(:second)

    changesets
    |> Enum.map(fn changeset ->
      changeset
      |> Ecto.Changeset.apply_changes()
      |> Map.take(@insert_fields)
      |> Map.reject(fn {_field, value} -> is_nil(value) end)
      |> Map.merge(%{inserted_at: now, updated_at: now})
    end)
    |> Enum.chunk_every(@rows_per_write)
    |> Enum.flat_map(fn rows ->
      {_count, inserted} =
        Repo.insert_all(Anomaly, rows,
          on_conflict: :nothing,
          conflict_target: {:unsafe_fragment, "(device_id, key, detector) WHERE ended_at IS NULL"},
          returning: true
        )

      inserted
    end)
  end

  @doc """
  Records what a check saw of an open anomaly: `latest`, `latest_at`, `peak` and `last_outside_at`.

  Announces nothing, since its stage hasn't changed. An anomaly that has
  ended, or never was, is `{:error, :not_found}`.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec record_check(pos_integer(), map()) :: {:ok, map()} | {:error, :not_found | Ecto.Changeset.t()}
  def record_check(id, attrs) do
    update_open(id, &Anomaly.check_changeset(&1, attrs), nil)
  end

  @doc """
  Records what a check saw of many open anomalies at once, each as
  `record_check/2` does: `checks` is a list of `{id, attrs}`.

  Returns a map of each ID to what `record_check/2` would have returned for
  it: `{:ok, anomaly}`, `{:error, :not_found}` for one that has ended or never
  was, or `{:error, changeset}` for attributes it refuses, which leaves the
  others recorded. It reads them in one query and writes them in one per
  1,000, where `record_check/2` takes four queries for each. An ID given twice
  is recorded with its last attributes.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec record_checks([{pos_integer(), map()}]) :: %{
          pos_integer() => {:ok, map()} | {:error, :not_found | Ecto.Changeset.t()}
        }
  def record_checks([]), do: %{}

  def record_checks(checks) do
    checks = Map.new(checks)

    {valid, invalid} =
      episodes()
      |> where([a], a.id in ^Map.keys(checks) and is_nil(a.ended_at))
      |> Repo.all()
      |> Enum.map(&Anomaly.check_changeset(&1, Map.fetch!(checks, &1.id)))
      |> Enum.split_with(& &1.valid?)

    checks
    |> Map.new(fn {id, _attrs} -> {id, {:error, :not_found}} end)
    |> Map.merge(Map.new(invalid, &{&1.data.id, {:error, &1}}))
    |> Map.merge(Map.new(write_checks(valid), &{&1.id, {:ok, to_map(&1)}}))
  end

  # One UPDATE per 1,000 anomalies from a list of values, rather than one per
  # anomaly. It writes each anomaly's fields as the check left them, those the
  # check didn't change included, so it gives the same result `record_check/2`
  # would. The `ended_at` guard takes the place of `lock_open/1`: an anomaly a
  # person dismissed since it was read is left as the dismissal left it.
  defp write_checks([]), do: []

  defp write_checks(changesets) do
    now = NaiveDateTime.utc_now(:second)

    changesets
    |> Enum.map(&(&1 |> Ecto.Changeset.apply_changes() |> Map.take(Map.keys(@check_types))))
    |> Enum.chunk_every(@rows_per_write)
    |> Enum.flat_map(fn rows ->
      {_count, updated} =
        Repo.update_all(
          from(a in episodes(),
            join: v in values(rows, @check_types),
            on: a.id == v.id,
            where: is_nil(a.ended_at),
            update: [
              set: [
                latest: v.latest,
                latest_at: v.latest_at,
                peak: v.peak,
                last_outside_at: v.last_outside_at,
                metadata: v.metadata,
                updated_at: ^now
              ]
            ],
            select: a
          ),
          []
        )

      updated
    end)
  end

  @doc """
  Confirms an open anomaly that has held long enough, at `attrs.confirmed_at`.

  Records what the check saw along with it (`record_check/2`). The basic
  detector confirms one 12 hours after it started. One already confirmed is
  `{:error, :not_suspected}`, and one that has ended `{:error, :not_found}`.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec confirm(pos_integer(), map()) :: {:ok, map()} | {:error, :not_found | :not_suspected | Ecto.Changeset.t()}
  def confirm(id, attrs) do
    update_open(
      id,
      fn
        %Anomaly{stage: :suspected} = anomaly -> Anomaly.confirm_changeset(anomaly, attrs)
        _confirmed -> {:error, :not_suspected}
      end,
      :confirmed
    )
  end

  @doc """
  Ends an open anomaly at `attrs.ended_at`, because it `:recovered`, was
  `:reset` by a firmware change, went `:offline`, or was `:switched_off` by
  a change to its product's settings that a check can only see in the
  readings, such as a raised minimum difference.

  A dismissal is a person's (`dismiss/4`). One that has already ended is
  `{:error, :not_found}`.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec finish(pos_integer(), :recovered | :reset | :offline | :switched_off, map()) ::
          {:ok, map()} | {:error, :not_found | Ecto.Changeset.t()}
  def finish(id, reason, attrs) when reason in [:recovered, :reset, :offline, :switched_off] do
    update_open(id, &Anomaly.finish_changeset(&1, reason, attrs), :ended)
  end

  @doc """
  Confirms many open anomalies at once, each as `confirm/2` does:
  `confirmations` is a list of `{id, attrs}`.

  Returns a map of each ID to what `confirm/2` would have returned for it.
  It takes one transaction for all of them, as `finish_all/1` does, where
  `confirm/2` takes one for each. An ID given twice is confirmed with its
  last attributes.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec confirm_all([{pos_integer(), map()}]) :: %{
          pos_integer() => {:ok, map()} | {:error, :not_found | :not_suspected | Ecto.Changeset.t()}
        }
  def confirm_all(confirmations) do
    update_all_open(confirmations, :confirmed, fn
      %Anomaly{stage: :suspected} = anomaly, attrs -> Anomaly.confirm_changeset(anomaly, attrs)
      _confirmed, _attrs -> {:error, :not_suspected}
    end)
  end

  @doc """
  Ends many open anomalies at once, each as `finish/3` does: `endings` is a
  list of `{id, reason, attrs}`.

  Returns a map of each ID to what `finish/3` would have returned for it.
  It takes one transaction for all of them, where `finish/3` takes one for
  each: it locks every device's health row and every anomaly once, writes
  them in one UPDATE per 1,000, and works out each device's health status
  once. An ID given twice is ended with its last reason and attributes.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec finish_all([{pos_integer(), :recovered | :reset | :offline | :switched_off, map()}]) :: %{
          pos_integer() => {:ok, map()} | {:error, :not_found | Ecto.Changeset.t()}
        }
  def finish_all(endings) do
    endings
    |> Enum.map(fn {id, reason, attrs} when reason in [:recovered, :reset, :offline, :switched_off] ->
      {id, {reason, attrs}}
    end)
    |> update_all_open(:ended, fn anomaly, {reason, attrs} -> Anomaly.finish_changeset(anomaly, reason, attrs) end)
  end

  # Locks the open anomaly, so a dismissal and a check can't both end it, and
  # records the change as an Activity entry when the product is on. A stage
  # change can change what counts toward the device's health status, which
  # is worked out again in the same transaction, so the device's health row
  # is locked first (`Status.lock_all/1`). A check (no `event`) changes no
  # stage, so it takes neither.
  defp update_open(id, change, event) do
    Repo.transact(fn ->
      with :ok <- if(event, do: Status.lock_all(devices_of([id])), else: :ok),
           {:ok, anomaly} <- lock_open(id),
           %Ecto.Changeset{} = changeset <- change.(anomaly),
           {:ok, anomaly} <- Repo.update(changeset) do
        :ok = audit(event, anomaly, nil)
        {:ok, {anomaly, if(event, do: Status.update([anomaly.device_id]), else: [])}}
      end
    end)
    |> Status.announced()
    |> case do
      {:ok, anomaly} ->
        if event, do: broadcast(anomaly)
        {:ok, to_map(anomaly)}

      error ->
        error
    end
  end

  # `update_open/3` for many anomalies, in one transaction. Every device's
  # health row is locked first, in order (`Status.lock_all/1`), then every
  # open anomaly, in ID order, so it waits on a dismissal or another write as
  # `update_open/3` does, and neither holds a lock the other waits for. Each
  # is written as its changeset left it, and each device's status is worked
  # out once.
  defp update_all_open([], _event, _change), do: %{}

  defp update_all_open(changes, event, change) do
    changes = Map.new(changes)
    ids = Map.keys(changes)

    {:ok, {updated, refused}} =
      Repo.transact(fn ->
        :ok = Status.lock_all(devices_of(ids))

        {valid, refused} =
          episodes()
          |> where([a], a.id in ^ids and is_nil(a.ended_at))
          |> order_by([a], a.id)
          |> lock("FOR UPDATE")
          |> Repo.all()
          |> Enum.map(&{&1.id, change.(&1, Map.fetch!(changes, &1.id))})
          |> Enum.split_with(&match?({_id, %Ecto.Changeset{valid?: true}}, &1))

        updated = valid |> Enum.map(&elem(&1, 1)) |> write_stages()
        :ok = audit_all(event, updated)

        {:ok, {{updated, refused}, Status.update(Enum.map(updated, & &1.device_id))}}
      end)
      |> Status.announced()

    Enum.each(updated, &broadcast/1)

    ids
    |> Map.new(&{&1, {:error, :not_found}})
    |> Map.merge(
      Map.new(refused, fn
        {id, %Ecto.Changeset{} = changeset} -> {id, {:error, changeset}}
        {id, {:error, reason}} -> {id, {:error, reason}}
      end)
    )
    |> Map.merge(Map.new(updated, &{&1.id, {:ok, to_map(&1)}}))
  end

  # Each anomaly's check and stage fields as its changeset left them, those
  # it didn't change included, in one UPDATE per `@rows_per_write`. The
  # `ended_at` guard keeps one that ended meanwhile as it is, though the
  # caller holds the rows' locks.
  defp write_stages([]), do: []

  defp write_stages(changesets) do
    now = NaiveDateTime.utc_now(:second)

    changesets
    |> Enum.map(fn changeset ->
      anomaly = Ecto.Changeset.apply_changes(changeset)

      anomaly
      |> Map.take(Map.keys(@stage_types))
      |> Map.merge(%{
        stage: Atom.to_string(anomaly.stage),
        end_reason: anomaly.end_reason && Atom.to_string(anomaly.end_reason)
      })
    end)
    |> Enum.chunk_every(@rows_per_write)
    |> Enum.flat_map(fn rows ->
      {_count, updated} =
        Repo.update_all(
          from(a in episodes(),
            join: v in values(rows, @stage_types),
            on: a.id == v.id,
            where: is_nil(a.ended_at),
            update: [
              set: [
                latest: v.latest,
                latest_at: v.latest_at,
                peak: v.peak,
                last_outside_at: v.last_outside_at,
                metadata: v.metadata,
                stage: v.stage,
                confirmed_at: v.confirmed_at,
                end_reason: v.end_reason,
                ended_at: v.ended_at,
                updated_at: ^now
              ]
            ],
            select: a
          ),
          []
        )

      updated
    end)
  end

  # `audit/3` for many, reading their devices and products together and
  # writing every entry in one insert. The peers detector's write none, so
  # nothing is read for them.
  defp audit_all(event, anomalies) do
    anomalies
    |> Enum.reject(&peers?/1)
    |> Repo.preload([:device, :product])
    |> Enum.filter(&(&1.product.anomalies == :on))
    |> Enum.map(fn anomaly ->
      case event do
        :confirmed -> DeviceTemplates.anomaly_confirmed_entry(anomaly.device, anomaly)
        :ended -> DeviceTemplates.anomaly_ended_entry(anomaly.device, anomaly)
      end
    end)
    |> AuditLogs.audit_all!()
  end

  defp devices_of(ids), do: Anomaly |> where([a], a.id in ^ids) |> select([a], a.device_id) |> Repo.all()

  defp lock_open(id) do
    episodes()
    |> where([a], a.id == ^id and is_nil(a.ended_at))
    |> lock("FOR UPDATE")
    |> Repo.fetch()
  end

  # The product, unless it was deleted, refused while it's off. The share lock
  # waits out a switch to `:off` under way (`change_mode/4`), so nothing is
  # raised in a product that has just ended its open anomalies.
  defp lock_judged_product(product_id) do
    if enabled?() do
      Product
      |> where(id: ^product_id)
      |> where([p], is_nil(p.deleted_at))
      |> lock("FOR SHARE")
      |> Repo.fetch()
      |> case do
        {:ok, %Product{anomalies: :off}} -> {:error, :off}
        found -> found
      end
    else
      {:error, :off}
    end
  end

  # Activity entries only when the product is on: in preview they'd show its
  # members what preview hides from them. The peers detector's episodes come
  # and go without one, since a device's peers change every hour and its
  # Activity would fill with them, but a person dismissing one writes one.
  defp audit(nil, _anomaly, _user), do: :ok
  defp audit(event, %Anomaly{detector: @peers}, _user) when event != :dismissed, do: :ok

  defp audit(event, anomaly, user) do
    %Anomaly{device: device, product: product} = Repo.preload(anomaly, [:device, :product])

    if product.anomalies == :on do
      case event do
        :confirmed -> DeviceTemplates.audit_anomaly_confirmed(device, anomaly)
        :ended -> DeviceTemplates.audit_anomaly_ended(device, anomaly)
        :dismissed when anomaly.detector == @peers -> DeviceTemplates.audit_outlier_dismissed(user, device, anomaly)
        :dismissed -> DeviceTemplates.audit_anomaly_dismissed(user, device, anomaly)
        :rated -> DeviceTemplates.audit_anomaly_rated(user, device, anomaly)
      end
    else
      :ok
    end
  end

  # Only the Health tab listens, and it leaves the peers detector's out.
  defp broadcast(%Anomaly{detector: @peers}), do: :ok

  defp broadcast(%Anomaly{device_id: device_id}) do
    ExtensionsPubSub.broadcast_report(device_id, "anomalies:updated", %{})
  end

  defp to_map(%Anomaly{} = anomaly), do: Map.take(anomaly, @fields)
end
