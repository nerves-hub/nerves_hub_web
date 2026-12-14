defmodule NervesHub.HealthDetections.Timeline do
  @moduledoc """
  A device's health over a span of time, for the History card on its Health
  tab.

    * `statuses/4` is its status over the span, from ClickHouse's
      `device_health_history`. The history keeps 90 days, so a device whose
      status hasn't changed for longer has no row left, and its status now
      (`device_health`) stands for the whole span.
    * `detections/4` is every detection it had over the span, from
      PostgreSQL, through the viewer's scope.
    * `counted/3` is when a detection counted toward the status, and as
      what, by the product's settings now (`Status.counting/1`): a
      threshold at each level it went through (`Detection.levels/1`), any
      other kind from when it was confirmed.
  """

  import Ecto.Query

  alias NervesHub.Accounts.Scope
  alias NervesHub.AnalyticsRepo
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceHealthHistory
  alias NervesHub.Devices.Visibility
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Status
  alias NervesHub.Repo

  @typedoc "A change of status in the history: when, and to what."
  @type change() :: {DateTime.t(), String.t()}

  @typedoc "A stretch of one status, `until` exclusive."
  @type span() :: %{from: DateTime.t(), until: DateTime.t(), status: Status.status()}

  @typedoc "When a detection counted toward the status, and as what."
  @type counted() :: %{from: DateTime.t(), until: DateTime.t(), level: :warning | :unhealthy}

  # The most status changes read for one device's span. A device whose
  # status changes this often over a week shows the first ones, and the
  # card draws its stretches no finer than it can show anyway.
  @most_changes 5_000

  # The most detections the card lists.
  @most_detections 50

  @statuses ~w(unknown healthy warning unhealthy)

  @doc """
  The device's status from `from` to `until`, as stretches in time order.

  Begins with the status the device had at `from`, from the last change
  before it. Before a device's first change in the history nothing is
  known, so the first stretch starts there, unless the device has no row
  at all, when `health` (its `device_health`) stands from when that status
  began, or from `from`. Callers check that analytics is enabled first.
  """
  @spec statuses(Device.t(), map() | nil, DateTime.t(), DateTime.t()) :: {:ok, [span()]} | {:error, term()}
  def statuses(%Device{} = device, health, %DateTime{} = from, %DateTime{} = until) do
    history =
      DeviceHealthHistory
      |> where([h], h.product_id == ^device.product_id and h.device_id == ^device.id)
      |> select([h], {h.timestamp, h.status})

    changes =
      history
      |> where([h], h.timestamp > ^from and h.timestamp <= ^until)
      |> order_by([h], asc: h.timestamp)
      |> limit(@most_changes)
      |> AnalyticsRepo.all()

    before =
      history
      |> where([h], h.timestamp <= ^from)
      |> order_by([h], desc: h.timestamp)
      |> limit(1)
      |> AnalyticsRepo.one()

    {:ok, build(before, changes, health, from, until)}
  rescue
    error in [Ch.Error, DBConnection.ConnectionError] -> {:error, error}
  end

  @doc """
  Builds the stretches from `before`, the last change at or before `from`
  (nil if none), and `changes`, those after it up to `until` in time order,
  each `{timestamp, status}`. Without either, `health` stands.
  """
  @spec build(change() | nil, [change()], map() | nil, DateTime.t(), DateTime.t()) :: [span()]
  def build(nil, [], health, from, until) do
    case health do
      %{status: status} when not is_nil(status) ->
        since = Map.get(health, :status_since)
        start = if since && DateTime.after?(since, from), do: since, else: from
        if DateTime.before?(start, until), do: [%{from: start, until: until, status: status}], else: []

      _none ->
        []
    end
  end

  def build(before, changes, _health, from, until) do
    starts =
      case before do
        {_at, status} -> [{from, status}]
        nil -> []
      end

    (starts ++ Enum.map(changes, fn {at, status} -> {to_utc(at), status} end))
    |> Enum.flat_map(fn {at, status} ->
      if status in @statuses, do: [{at, String.to_existing_atom(status)}], else: []
    end)
    |> Enum.dedup_by(fn {_at, status} -> status end)
    |> spans(until)
  end

  defp spans([], _until), do: []

  defp spans(starts, until) do
    starts
    |> Enum.chunk_every(2, 1, [{until, nil}])
    |> Enum.flat_map(fn [{at, status}, {next, _next_status}] ->
      if DateTime.before?(at, next), do: [%{from: at, until: next, status: status}], else: []
    end)
  end

  defp to_utc(%DateTime{} = at), do: at
  defp to_utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  @doc """
  The device's detections of `kinds` open at some time from `from` to
  `until`, in its product, through `scope`: the open ones, then those that
  ended, each newest first, at most #{@most_detections}. None for a device
  `scope` doesn't see.

  Which kinds a person sees is the caller's to decide: anomalies where
  they're visible (`NervesHub.Anomalies.visible?/2`), outliers only for one
  who sees every device too.
  """
  @spec detections(Scope.t(), Device.t(), [atom()], {DateTime.t(), DateTime.t()}) :: [Detection.t()]
  def detections(%Scope{} = scope, %Device{} = device, kinds, {%DateTime{} = from, %DateTime{} = until}) do
    Device
    |> where([d], d.id == ^device.id and is_nil(d.deleted_at))
    |> Visibility.where_visible(scope)
    |> join(:inner, [d], f in Detection,
      on: f.device_id == d.id and f.org_id == d.org_id and f.product_id == d.product_id
    )
    |> where([_d, f], f.kind in ^kinds)
    |> where([_d, f], f.started_at <= ^until and (is_nil(f.ended_at) or f.ended_at >= ^from))
    |> order_by([_d, f], desc: is_nil(f.ended_at), desc: f.started_at, desc: f.id)
    |> limit(@most_detections)
    |> select([_d, f], f)
    |> Repo.all()
  end

  @doc """
  The device's open detection `id`, if it's of one of `kinds` and `scope`
  sees the device, for a person about to dismiss it. Whether they may is
  for the dismissal to decide.
  """
  @spec fetch_open(Scope.t(), Device.t(), [atom()], integer()) :: {:ok, Detection.t()} | {:error, :not_found}
  def fetch_open(%Scope{} = scope, %Device{} = device, kinds, id) when is_integer(id) do
    Device
    |> where([d], d.id == ^device.id and is_nil(d.deleted_at))
    |> Visibility.where_visible(scope)
    |> join(:inner, [d], f in Detection,
      on: f.device_id == d.id and f.org_id == d.org_id and f.product_id == d.product_id
    )
    |> where([_d, f], f.id == ^id and f.kind in ^kinds and is_nil(f.ended_at))
    |> select([_d, f], f)
    |> Repo.fetch()
  end

  @doc """
  When `detection` counted toward its device's status, and as what, by
  `counting` (`Status.counting/1`), in time order. One still open counts
  until `now`.
  """
  @spec counted(Detection.t(), Status.counting(), DateTime.t()) :: [counted()]
  def counted(%Detection{kind: :threshold} = detection, counting, now) do
    stop = detection.ended_at || now

    case Detection.levels(detection) do
      [] -> [{detection.started_at, detection.level}]
      levels -> levels
    end
    |> Enum.chunk_every(2, 1, [{stop, nil}])
    |> Enum.flat_map(fn [{at, level}, {next, _next_level}] ->
      as = Status.counts_as(%Detection{kind: :threshold, level: level}, counting)
      at = latest(at, detection.started_at)
      next = earliest(next, stop)

      if as != :none and DateTime.before?(at, next), do: [%{from: at, until: next, level: as}], else: []
    end)
  end

  def counted(%Detection{confirmed_at: %DateTime{} = confirmed_at} = detection, counting, now) do
    stop = detection.ended_at || now

    case Status.counts_as(%Detection{kind: detection.kind, stage: :confirmed}, counting) do
      :none -> []
      level -> if DateTime.before?(confirmed_at, stop), do: [%{from: confirmed_at, until: stop, level: level}], else: []
    end
  end

  def counted(%Detection{}, _counting, _now), do: []

  defp latest(a, b), do: if(DateTime.after?(a, b), do: a, else: b)
  defp earliest(a, b), do: if(DateTime.before?(a, b), do: a, else: b)
end
