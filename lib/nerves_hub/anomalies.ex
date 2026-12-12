defmodule NervesHub.Anomalies do
  @moduledoc """
  Anomalies: a device's metric leaving its own usual range.

  An anomaly is about one device against its own history, which sets it apart
  from Outliers (`NervesHub.Insights.Outliers`), a device against its peers,
  and from health status, a reading against the product's thresholds. Each
  episode is one `NervesHub.Anomalies.Anomaly`, raised by a detector as
  suspected, confirmed once it has held for 12 hours, and ended by recovering,
  a firmware change, the device going quiet, a person dismissing it, its
  product being switched off, or the device moving to another product.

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

  The writes (`suspect/2`, `record_check/2`, `confirm/2`, `finish/3`) and
  reads (`judged_product_ids/0`, `open_for_product/2`, `dismissed_since/2`)
  are a detector's, which the basic one (`NervesHub.Anomalies.BasicDetector`)
  uses. Each write that moves an anomaly to another stage announces it on the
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
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Anomalies.PeersDetector
  alias NervesHub.AuditLogs.DeviceTemplates
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceFirmware
  alias NervesHub.Devices.Visibility
  alias NervesHub.Extensions.PubSub, as: ExtensionsPubSub
  alias NervesHub.Insights.Outliers
  alias NervesHub.ListQuery
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.Workers.ComputeAnomalyBands

  @type mode() :: :off | :preview | :on

  # The largest product ID: IDs are bigints, and Postgrex refuses to send a
  # larger integer, so a longer number typed on the admin page isn't one.
  @max_id 9_223_372_036_854_775_807

  # The peers detector's name, to match its episodes on in a function head.
  @peers PeersDetector.detector()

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
  Whether `scope` sees anomalies in `product` at all: always when it's `:on`,
  and only for a server admin when it's in `:preview`.
  """
  @spec visible?(Scope.t() | nil, Product.t()) :: boolean()
  def visible?(_scope, %Product{anomalies: :on}), do: true
  def visible?(%Scope{user: %User{server_role: :admin}}, %Product{anomalies: :preview}), do: true
  def visible?(_scope, _product), do: false

  @doc """
  How a metric a detector judges is named, such as "Memory" for `mem_used_mb`.

  A metric no detector judges keeps its own name.
  """
  @spec metric_name(String.t()) :: String.t()
  def metric_name(key), do: Map.get(@metric_names, key, key)

  @doc """
  A reading of a judged metric as a person reads it: "1,302 MB", "77%" or
  "3.6".
  """
  @spec format_value(String.t(), number()) :: String.t()
  def format_value(key, value), do: number(key, value) <> unit(key)

  @doc """
  A usual range as a person reads it: "1,180–1,240 MB", "64–68%" or "0.3–0.6".

  A range whose ends read the same is one number.
  """
  @spec format_range(String.t(), number(), number()) :: String.t()
  def format_range(key, low, high) do
    case {number(key, low), number(key, high)} do
      {same, same} -> same <> unit(key)
      {low, high} -> low <> "–" <> high <> unit(key)
    end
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

  defp number("load_" <> _window, value), do: :erlang.float_to_binary(value / 1, decimals: 1)
  defp number(_key, value), do: Number.Delimit.number_to_delimited(round(value), precision: 0)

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
  product is in preview, which only a server admin ends.
  """
  @spec switch(Product.t(), :on | :off) ::
          {:ok, Product.t()} | {:error, :in_preview | :not_found | Ecto.Changeset.t()}
  def switch(%Product{} = product, mode) when mode in [:on, :off] do
    change_mode(product, mode, :preview, :in_preview)
  end

  @doc """
  A server admin putting a product into `:preview`, or taking it out to `:off`.

  Putting it in works out its usual ranges at once, as `switch/2` does when
  turning a product on. Taking it out ends its open anomalies
  (`:switched_off`) with no Activity entries, as preview writes none. A
  product that's `:on` is refused: turning it on, and off again, is the
  product's own call (`switch/2`).
  """
  @spec set_preview(Product.t(), :preview | :off) ::
          {:ok, Product.t()} | {:error, :on | :not_found | Ecto.Changeset.t()}
  def set_preview(%Product{} = product, mode) when mode in [:preview, :off] do
    change_mode(product, mode, :on, :on)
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
               :ok <- queue_ranges(product, current) do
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
  # product was on, other than for the peers detector's, which write none.
  defp end_open(%Product{anomalies: :off} = product, was) do
    now = DateTime.utc_now(:second)

    {_count, ended} =
      Anomaly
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
  A product's members turning outliers on or off for it (`outliers_enabled`).

  Turning them off ends the product's open peers episodes (`end_peers/1`) in
  the same transaction, so turning them back on before the next hourly check
  starts every device over rather than bringing its episode back as it was.
  """
  @spec switch_outliers(Product.t(), boolean()) :: {:ok, Product.t()} | {:error, Ecto.Changeset.t()}
  def switch_outliers(%Product{} = product, enabled) when is_boolean(enabled) do
    Repo.transact(fn ->
      with {:ok, product} <- product |> Product.changeset(%{outliers_enabled: enabled}) |> Repo.update() do
        _ended = if not enabled, do: end_peers(product)
        {:ok, product}
      end
    end)
  end

  @doc """
  Ends a product's open peers episodes (`:switched_off`) and returns how many.

  `switch_outliers/2` calls it as a product's outliers are turned off, and
  the hourly check (`Workers.CheckPeers`, `PeersDetector.check/2`) once
  outliers are off for the product or the platform (`Outliers.enabled?/1`):
  nothing compares its devices then, so an episode left open would never
  end, and would come back from before once they were on again. Writes no Activity entries and announces nothing, as no
  peers episode does.
  """
  @spec end_peers(Product.t()) :: non_neg_integer()
  def end_peers(%Product{} = product) do
    now = DateTime.utc_now(:second)

    {count, _ended} =
      Anomaly
      |> where([a], a.product_id == ^product.id and a.detector == ^PeersDetector.detector() and is_nil(a.ended_at))
      |> Repo.update_all(set: [ended_at: now, end_reason: :switched_off, updated_at: now])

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
      Anomaly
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

  ## A person's reads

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
    |> join(:inner, [d], a in Anomaly, on: a.device_id == d.id and a.org_id == d.org_id)
    |> join(:inner, [_d, a], p in Product, on: p.id == a.product_id)
    |> where([_d, _a, p], p.anomalies == :on or (p.anomalies == :preview and ^admin?))
    |> select([_d, a], a)
  end

  @doc """
  Dismisses an open anomaly as `:expected` (it changed on purpose) or `:not_a_problem` (a false alarm).

  Either way its usual range is relearned from after the dismissal
  (`dismissed_since/2`), and the optional note is up to
  `Anomaly.note_max_length/0` characters. Finds the anomaly through `scope`,
  and only among the devices of the scope's organization, where its caller
  checked `anomaly:dismiss`: one the scope can't see, one in another of the
  user's organizations, or one that has already ended, is
  `{:error, :not_found}`.
  """
  @spec dismiss(Scope.t(), pos_integer(), :expected | :not_a_problem, String.t() | nil) ::
          {:ok, Anomaly.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def dismiss(%Scope{user: %User{} = user, org: %Org{}} = scope, id, feedback, note)
      when feedback in [:expected, :not_a_problem] do
    Repo.transact(fn ->
      with {:ok, visible} <- fetch_open_visible(scope, id),
           {:ok, anomaly} <- lock_open(visible.id),
           {:ok, anomaly} <-
             anomaly |> Anomaly.dismiss_changeset(user, %{feedback: feedback, note: note}) |> Repo.update() do
        :ok = audit(:dismissed, anomaly, user)
        {:ok, anomaly}
      end
    end)
    |> tap(fn
      {:ok, anomaly} -> broadcast(anomaly)
      _error -> :ok
    end)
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

  defp fetch_open_visible(%Scope{org: %Org{id: org_id}} = scope, id) do
    Device
    |> where([d], d.org_id == ^org_id)
    |> visible_anomalies(scope)
    |> where([_d, a], a.id == ^id and is_nil(a.ended_at))
    |> where([_d, a], a.detector != ^PeersDetector.detector())
    |> Repo.fetch()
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
    base = Anomaly |> where(product_id: ^product_id) |> preload(:device)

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
  how many of those a person dismissed, by what they said it was.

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
            not_a_problem: non_neg_integer()
          }
        ]
  def counts_by_detector(%Product{id: product_id}) do
    Anomaly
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
      not_a_problem: filter(count(), a.feedback == :not_a_problem)
    })
    |> Repo.all()
  end

  ## A detector's reads and writes

  @doc """
  The IDs of the products whose devices are judged: every one that isn't
  `:off`, and wasn't deleted.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec judged_product_ids() :: [pos_integer()]
  def judged_product_ids() do
    Product
    |> where([p], p.anomalies != :off)
    |> where([p], is_nil(p.deleted_at))
    |> order_by(:id)
    |> select([p], p.id)
    |> Repo.all()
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
    Anomaly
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
    Anomaly
    |> where(product_id: ^product_id, end_reason: :dismissed)
    |> where([a], a.feedback_at >= ^since)
    |> order_by(desc: :feedback_at)
    |> select([a], %{device_id: a.device_id, key: a.key, detector: a.detector, feedback_at: a.feedback_at})
    |> Repo.all()
  end

  @doc """
  Raises a suspected anomaly on a device in the product from `attrs`, the
  fields a detector fills in (`Anomaly.create_changeset/2`).

  The device has to be in the product, and the product has to be judged: one
  that's `:off` is `{:error, :off}`, even for a check that began before it
  was switched off. One already open for the same device, metric and
  detector stays as it is, and this returns `{:error, :already_open}`, so a
  check that runs twice raises nothing new. Another detector's open anomaly
  of the same device and metric doesn't count: each detector has its own.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec suspect(pos_integer(), map()) ::
          {:ok, map()} | {:error, :not_found | :off | :already_open | Ecto.Changeset.t()}
  def suspect(product_id, attrs) do
    device_id = attrs[:device_id] || attrs["device_id"]

    Repo.transact(fn ->
      with {:ok, product} <- lock_judged_product(product_id),
           {:ok, device} <- fetch_device(product, device_id) do
        insert_suspected(product, device, attrs)
      end
    end)
    |> case do
      {:ok, anomaly} ->
        broadcast(anomaly)
        {:ok, to_map(anomaly)}

      error ->
        error
    end
  end

  defp insert_suspected(product, device, attrs) do
    product
    |> Anomaly.create_changeset(attrs)
    |> Repo.insert(
      on_conflict: :nothing,
      conflict_target: {:unsafe_fragment, "(device_id, key, detector) WHERE ended_at IS NULL"}
    )
    |> case do
      {:ok, %Anomaly{id: nil}} ->
        {:error, :already_open}

      {:ok, anomaly} ->
        if product.anomalies == :on and not peers?(anomaly),
          do: :ok = DeviceTemplates.audit_anomaly_suspected(device, anomaly)

        {:ok, anomaly}

      {:error, changeset} ->
        {:error, changeset}
    end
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
  `:reset` by a firmware change, or went `:offline`.

  A dismissal is a person's (`dismiss/4`). One that has already ended is
  `{:error, :not_found}`.

  ## Called over `:erpc` by other applications in the cluster

  A detector in another application calls it, so it keeps to "Detectors in
  other applications" in the moduledoc.
  """
  @spec finish(pos_integer(), :recovered | :reset | :offline, map()) ::
          {:ok, map()} | {:error, :not_found | Ecto.Changeset.t()}
  def finish(id, reason, attrs) when reason in [:recovered, :reset, :offline] do
    update_open(id, &Anomaly.finish_changeset(&1, reason, attrs), :ended)
  end

  # Locks the open anomaly, so a dismissal and a check can't both end it, and
  # records the change as an Activity entry when the product is on.
  defp update_open(id, change, event) do
    Repo.transact(fn ->
      with {:ok, anomaly} <- lock_open(id),
           %Ecto.Changeset{} = changeset <- change.(anomaly),
           {:ok, anomaly} <- Repo.update(changeset) do
        :ok = audit(event, anomaly, nil)
        {:ok, anomaly}
      end
    end)
    |> case do
      {:ok, anomaly} ->
        if event, do: broadcast(anomaly)
        {:ok, to_map(anomaly)}

      error ->
        error
    end
  end

  defp lock_open(id) do
    Anomaly
    |> where([a], a.id == ^id and is_nil(a.ended_at))
    |> lock("FOR UPDATE")
    |> Repo.fetch()
  end

  # The product, unless it was deleted, refused while it's off. The share lock
  # waits out a switch to `:off` under way (`change_mode/4`), so nothing is
  # raised in a product that has just ended its open anomalies.
  defp lock_judged_product(product_id) do
    Product
    |> where(id: ^product_id)
    |> where([p], is_nil(p.deleted_at))
    |> lock("FOR SHARE")
    |> Repo.fetch()
    |> case do
      {:ok, %Product{anomalies: :off}} -> {:error, :off}
      found -> found
    end
  end

  defp fetch_device(_product, nil), do: {:error, :not_found}

  defp fetch_device(product, device_id) do
    Device
    |> where(id: ^device_id, product_id: ^product.id)
    |> where([d], is_nil(d.deleted_at))
    |> Repo.fetch()
  end

  # Activity entries only when the product is on: in preview they'd show its
  # members what preview hides from them. The peers detector's write none: a
  # device's peers change every hour, and its Activity would fill with them.
  defp audit(nil, _anomaly, _user), do: :ok
  defp audit(_event, %Anomaly{detector: @peers}, _user), do: :ok

  defp audit(event, anomaly, user) do
    %Anomaly{device: device, product: product} = Repo.preload(anomaly, [:device, :product])

    if product.anomalies == :on do
      case event do
        :confirmed -> DeviceTemplates.audit_anomaly_confirmed(device, anomaly)
        :ended -> DeviceTemplates.audit_anomaly_ended(device, anomaly)
        :dismissed -> DeviceTemplates.audit_anomaly_dismissed(user, device, anomaly)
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
