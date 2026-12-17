defmodule NervesHub.HealthDetections.DetectionList do
  @moduledoc """
  A product's detections of every kind as a person sees them, for the Health
  signals page's Detections tab: the open ones split by what they do to
  their device's health, the open ones by device, and the ones that ended in
  the last #{30} days by the day they ended.

  An open detection's section is what it does to its device's health now:
  `:unhealthy` or `:warning` where it's one of the causes the device's
  `device_health` row keeps at that level (`NervesHub.HealthDetections.Status`),
  else `:suspected` while it isn't confirmed, else `:none`. Reading it from
  the causes keeps the list in step with the health badge and the Overview
  tab, which read them too.

  Every read takes the person's scope and the kinds they may see
  (`filters.kinds`, which the page decides: anomalies only where they're
  visible, outliers only for a member who sees every device), and goes
  through `NervesHub.Devices.Visibility.where_visible/2`. The anomalies
  and the outliers the peers detector keeps follow the product's anomalies
  mode, so neither is read for a person who doesn't see anomalies
  (`NervesHub.Anomalies.visible?/2`), whatever `filters.kinds` says: in
  preview, only a server admin gets them.

  The filters are a map:

    * `:kinds` - the kinds the person may see, required;
    * `:picked` - those to narrow to, or none for all of them;
    * `:health` - a section to narrow the open ones to, or nil;
    * `:detail` - what a kind is narrowed by: a metric or alarm name, a
      flapping connection's network (`interface`), or the UUID of the
      firmware failing updates were last sent;
    * `:firmware` - the version of the firmware the device runs;
    * `:search` - part of the device's identifier.

  Any other key, such as one the page keeps for itself, is ignored.
  """

  import Ecto.Query

  alias NervesHub.Accounts.Scope
  alias NervesHub.Anomalies
  alias NervesHub.Anomalies.Anomaly
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.Visibility
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.ListQuery
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  @type kind() :: :threshold | :alarm | :update_failure | :flapping | :anomaly | :outlier
  @type section() :: :unhealthy | :warning | :none | :suspected
  @type status() :: :unhealthy | :warning | :healthy | :unknown

  @type filters() :: %{
          required(:kinds) => [kind()],
          optional(:picked) => [kind()],
          optional(:health) => section() | nil,
          optional(:detail) => String.t() | nil,
          optional(:firmware) => String.t() | nil,
          optional(:search) => String.t() | nil,
          optional(atom()) => term()
        }

  @type row() :: %{detection: Detection.t(), section: section(), others: non_neg_integer()}

  @type device_entry() :: %{
          device: Device.t(),
          status: status(),
          status_since: DateTime.t() | nil,
          detections: [%{detection: Detection.t(), section: section()}],
          also: [%{detection: Detection.t(), section: section()}]
        }

  @type ended_row() :: %{detection: Detection.t(), anomaly: Anomaly.t() | nil, reset_to: String.t() | nil}

  # The kinds in the order the page lists them.
  @kinds [:threshold, :alarm, :update_failure, :flapping, :anomaly, :outlier]
  @sections [:unhealthy, :warning, :none, :suspected]
  @statuses [:unhealthy, :warning, :healthy, :unknown]

  # The kinds narrowed by a metric or an alarm name. Flapping connections are
  # narrowed by network and failing updates by firmware instead.
  @keyed [:threshold, :alarm, :anomaly, :outlier]

  # How many of a section (or a status's devices) are listed until it's
  # shown in full, and the most it shows then.
  @shown 5
  @most 500

  # How many of a day's ended detections are listed until it's shown in
  # full, and the most it shows then.
  @ended_shown 3
  @ended_most 200

  @ended_days 30

  # Where an open detection goes: the level it's a cause of its device's
  # status at, else suspected while it isn't confirmed, else none.
  defmacrop section(f, h) do
    quote do
      fragment(
        """
        CASE
          WHEN coalesce(?, '[]'::jsonb) @> jsonb_build_array(jsonb_build_object('id', ?, 'level', 'unhealthy')) THEN 'unhealthy'
          WHEN coalesce(?, '[]'::jsonb) @> jsonb_build_array(jsonb_build_object('id', ?, 'level', 'warning')) THEN 'warning'
          WHEN ? = 'suspected' THEN 'suspected'
          ELSE 'none'
        END
        """,
        unquote(h).causes,
        unquote(f).id,
        unquote(h).causes,
        unquote(f).id,
        unquote(f).stage
      )
    end
  end

  # What a detection is narrowed by: a flapping connection's network, the
  # firmware failing updates were last sent, or any other's metric or name.
  defmacrop detail(f) do
    quote do
      fragment(
        "CASE ? WHEN 'flapping' THEN ?->>'interface' WHEN 'update_failure' THEN ?->'target'->>'uuid' ELSE ? END",
        unquote(f).kind,
        unquote(f).metadata,
        unquote(f).metadata,
        unquote(f).key
      )
    end
  end

  @doc "Every kind, in the order the page lists them."
  @spec kinds() :: [kind(), ...]
  def kinds(), do: @kinds

  @doc "The open detections' sections, in the order the page lists them."
  @spec sections() :: [section(), ...]
  def sections(), do: @sections

  @doc "A device's statuses, in the order the By device list goes through them."
  @spec statuses() :: [status(), ...]
  def statuses(), do: @statuses

  @doc "How many days the ended detections are listed for."
  @spec ended_days() :: 30
  def ended_days(), do: @ended_days

  @doc "How many of a section's rows are listed until it's shown in full."
  @spec shown() :: 5
  def shown(), do: @shown

  @doc "How many of a day's ended detections are listed until it's shown in full."
  @spec ended_shown() :: 3
  def ended_shown(), do: @ended_shown

  @doc "The most rows a section, a status or a day lists when shown in full."
  @spec most(:open) :: 500
  @spec most(:ended) :: 200
  def most(:open), do: @most
  def most(:ended), do: @ended_most

  ## Open

  @doc """
  How many detections of `kinds` are open in `product` on the devices
  `scope` sees, for the Detections tab's count.
  """
  @spec open_count(Scope.t(), Product.t(), [kind()]) :: non_neg_integer()
  def open_count(%Scope{} = scope, %Product{} = product, kinds) do
    scope
    |> open_query(product, %{kinds: kinds})
    |> select([detection: f], count(f.id))
    |> Repo.one()
  end

  @doc """
  How many detections are open, and how many ended in the #{@ended_days}
  days before `now`, under every filter but `health`, for the page's Open
  and Ended switch.
  """
  @spec totals(Scope.t(), Product.t(), filters(), DateTime.t()) :: %{open: non_neg_integer(), ended: non_neg_integer()}
  def totals(%Scope{} = scope, %Product{} = product, filters, %DateTime{} = now) do
    filters = Map.put(filters, :health, nil)

    %{
      open: scope |> open_query(product, filters) |> select([detection: f], count(f.id)) |> Repo.one(),
      ended: scope |> ended_query(product, filters, now) |> select([detection: f], count(f.id)) |> Repo.one()
    }
  end

  @doc """
  How many open detections of each kind in `filters.kinds` are in each
  section, under every filter but the kinds picked and the detail, for the
  page's kinds rail: `%{kind => %{unhealthy:, warning:, none:, suspected:, total:}}`.
  """
  @spec rail(Scope.t(), Product.t(), filters()) :: %{kind() => map()}
  def rail(%Scope{} = scope, %Product{} = product, filters) do
    counts =
      scope
      |> open_query(product, Map.merge(filters, %{picked: [], detail: nil}))
      |> group_by([detection: f, health: h], [f.kind, section(f, h)])
      |> select([detection: f, health: h], {f.kind, section(f, h), count(f.id)})
      |> Repo.all()

    empty = %{unhealthy: 0, warning: 0, none: 0, suspected: 0, total: 0}

    Enum.reduce(counts, Map.new(filters.kinds, &{&1, empty}), fn {kind, section, count}, rail ->
      section = String.to_existing_atom(section)

      Map.update(rail, kind, empty, fn counts ->
        counts |> Map.update!(section, &(&1 + count)) |> Map.update!(:total, &(&1 + count))
      end)
    end)
  end

  @doc """
  The open detections under `filters`, counted for the page's header: how
  many there are, on how many devices, in each section, and how many
  devices they make Unhealthy and Warning (a device made Unhealthy by one
  and Warning by another counts as Unhealthy).
  """
  @spec summary(Scope.t(), Product.t(), filters()) :: %{
          total: non_neg_integer(),
          devices: non_neg_integer(),
          unhealthy: non_neg_integer(),
          warning: non_neg_integer(),
          none: non_neg_integer(),
          suspected: non_neg_integer(),
          unhealthy_devices: non_neg_integer(),
          warning_devices: non_neg_integer()
        }
  def summary(%Scope{} = scope, %Product{} = product, filters) do
    inner =
      scope
      |> open_query(product, filters)
      |> select([device: d, detection: f, health: h], %{
        id: f.id,
        device_id: d.id,
        section: section(f, h),
        status: type(h.status, :string)
      })

    from(s in subquery(inner),
      select: %{
        total: count(s.id),
        devices: count(s.device_id, :distinct),
        unhealthy: filter(count(s.id), s.section == "unhealthy"),
        warning: filter(count(s.id), s.section == "warning"),
        none: filter(count(s.id), s.section == "none"),
        suspected: filter(count(s.id), s.section == "suspected"),
        unhealthy_devices: filter(count(s.device_id, :distinct), s.section == "unhealthy"),
        warning_devices: filter(count(s.device_id, :distinct), s.section == "warning" and s.status == "warning")
      }
    )
    |> Repo.one()
  end

  @doc """
  The open detections under `filters`, by section, each with its device:
  the first #{@shown} of each, oldest first, or up to #{@most} of the
  sections in `expanded`. Each section says how many it holds in all, and
  each row how many others of the list are on its device.
  """
  @spec by_section(Scope.t(), Product.t(), filters(), [section()]) :: %{
          section() => %{count: non_neg_integer(), rows: [row()]}
        }
  def by_section(%Scope{} = scope, %Product{} = product, filters, expanded \\ []) do
    inner =
      scope
      |> open_query(product, filters)
      |> select([device: d, detection: f, health: h], %{
        id: f.id,
        device_id: d.id,
        started_at: f.started_at,
        section: section(f, h)
      })

    ranked =
      from(s in subquery(inner),
        windows: [
          ordered: [partition_by: s.section, order_by: [asc: s.started_at, asc: s.id]],
          section: [partition_by: s.section],
          device: [partition_by: s.device_id]
        ],
        select: %{
          id: s.id,
          section: s.section,
          rank: over(row_number(), :ordered),
          total: over(count(s.id), :section),
          on_device: over(count(s.id), :device)
        }
      )

    expanded = Enum.map(expanded, &Atom.to_string/1)

    picked =
      from(r in subquery(ranked),
        where: r.rank <= ^@shown or (r.section in ^expanded and r.rank <= ^@most),
        order_by: [asc: r.section, asc: r.rank],
        select: r
      )
      |> Repo.all()

    detections = load(Enum.map(picked, & &1.id))
    empty = Map.new(@sections, &{&1, %{count: 0, rows: []}})

    picked
    |> Enum.group_by(&String.to_existing_atom(&1.section))
    |> Enum.reduce(empty, fn {section, rows}, sections ->
      Map.put(sections, section, %{
        count: hd(rows).total,
        rows: section_rows(rows, detections, section)
      })
    end)
  end

  defp section_rows(rows, detections, section) do
    for row <- rows, detection = detections[row.id] do
      %{detection: detection, section: section, others: row.on_device - 1}
    end
  end

  @doc """
  The devices with open detections under `filters`, by their health status:
  the first #{@shown} of each status, unhealthy or warning longest first,
  or up to #{@most} of the statuses in `expanded`. Each device has the
  detections that matched, and in `also` the others of `filters.kinds`
  open on it, each with its section.
  """
  @spec by_device(Scope.t(), Product.t(), filters(), [status()]) :: %{
          status() => %{count: non_neg_integer(), devices: [device_entry()]}
        }
  def by_device(%Scope{} = scope, %Product{} = product, filters, expanded \\ []) do
    inner =
      scope
      |> open_query(product, filters)
      |> group_by([device: d, health: h], [d.id, h.status, h.status_since])
      |> select([device: d, detection: f, health: h], %{
        device_id: d.id,
        status:
          fragment(
            "CASE WHEN ? IN ('unhealthy', 'warning', 'healthy') THEN ? ELSE 'unknown' END",
            h.status,
            type(h.status, :string)
          ),
        since: h.status_since,
        first: min(f.started_at)
      })

    ranked =
      from(s in subquery(inner),
        windows: [
          ordered: [partition_by: s.status, order_by: [asc_nulls_last: s.since, asc: s.first, asc: s.device_id]],
          status: [partition_by: s.status]
        ],
        select: %{
          device_id: s.device_id,
          status: s.status,
          since: s.since,
          rank: over(row_number(), :ordered),
          total: over(count(s.device_id), :status)
        }
      )

    expanded = Enum.map(expanded, &Atom.to_string/1)

    picked =
      from(r in subquery(ranked),
        where: r.rank <= ^@shown or (r.status in ^expanded and r.rank <= ^@most),
        order_by: [asc: r.status, asc: r.rank],
        select: r
      )
      |> Repo.all()

    device_ids = Enum.map(picked, & &1.device_id)
    on_devices = open_on_devices(scope, product, filters, device_ids)
    empty = Map.new(@statuses, &{&1, %{count: 0, devices: []}})

    picked
    |> Enum.group_by(&String.to_existing_atom(&1.status))
    |> Enum.reduce(empty, fn {status, entries}, statuses ->
      Map.put(statuses, status, %{
        count: hd(entries).total,
        devices: device_entries(entries, on_devices, status)
      })
    end)
  end

  defp device_entries(entries, on_devices, status) do
    for entry <- entries, %{device: device} = open = on_devices[entry.device_id] do
      %{device: device, status: status, status_since: entry.since, detections: open.matched, also: open.also}
    end
  end

  # Every open detection of `filters.kinds` on each device, split into those
  # `filters` match and the rest, each oldest first with its section.
  defp open_on_devices(_scope, _product, _filters, []), do: %{}

  defp open_on_devices(scope, product, filters, device_ids) do
    matched =
      scope
      |> open_query(product, filters)
      |> where([device: d], d.id in ^device_ids)
      |> select([detection: f], f.id)
      |> Repo.all()
      |> MapSet.new()

    scope
    |> open_query(product, %{kinds: filters.kinds})
    |> where([device: d], d.id in ^device_ids)
    |> order_by([detection: f], asc: f.started_at, asc: f.id)
    |> select([device: d, detection: f, health: h], {d, f, section(f, h)})
    |> Repo.all()
    |> Enum.group_by(fn {device, _detection, _section} -> device.id end)
    |> Map.new(fn {device_id, [{device, _detection, _section} | _rest] = rows} ->
      {matched_rows, also} =
        rows
        |> Enum.map(fn {_device, detection, section} ->
          %{detection: %{detection | device: device}, section: String.to_existing_atom(section)}
        end)
        |> Enum.split_with(&MapSet.member?(matched, &1.detection.id))

      {device_id, %{device: device, matched: matched_rows, also: also}}
    end)
  end

  @doc """
  The open detection `id`, of one of `kinds` in `product`, on a device
  `scope` sees, with the device and its health row, for a person about to
  dismiss it. Whether they may is for
  the caller to check (`NervesHub.HealthDetections.dismiss_permission/1`).
  """
  @spec fetch_open(Scope.t(), Product.t(), [kind()], integer()) :: {:ok, Detection.t()} | {:error, :not_found}
  def fetch_open(%Scope{} = scope, %Product{} = product, kinds, id) when is_integer(id) do
    scope
    |> open_query(product, %{kinds: kinds})
    |> where([detection: f], f.id == ^id)
    |> select([device: d, detection: f, health: h], {f, d, h})
    |> Repo.fetch()
    |> case do
      {:ok, {detection, device, health}} -> {:ok, %{detection | device: %{device | latest_health: health}}}
      error -> error
    end
  end

  @doc """
  The open detections under `filters` that a person may select to dismiss
  together, each as `{id, section}`: those of `filters.kinds`, by section in
  the order the page lists them, then oldest first, up to #{@most}. Says
  too whether there are more than that, which no selection takes.
  """
  @spec selectable(Scope.t(), Product.t(), filters()) :: {[{pos_integer(), section()}], boolean()}
  def selectable(%Scope{} = scope, %Product{} = product, filters) do
    inner =
      scope
      |> open_query(product, filters)
      |> select([detection: f, health: h], %{id: f.id, section: section(f, h), started_at: f.started_at})

    sections = Enum.map(@sections, &Atom.to_string/1)

    rows =
      from(s in subquery(inner),
        order_by: [
          asc: fragment("array_position(?, ?)", type(^sections, {:array, :string}), s.section),
          asc: s.started_at,
          asc: s.id
        ],
        limit: ^(@most + 1),
        select: {s.id, s.section}
      )
      |> Repo.all()

    {rows |> Enum.take(@most) |> Enum.map(fn {id, section} -> {id, String.to_existing_atom(section)} end),
     length(rows) > @most}
  end

  @doc """
  The open detections among `ids`, of one of `kinds` in `product`, on
  devices `scope` sees, each with its device and health row as
  `fetch_open/4` gives one, oldest first: for a person about to dismiss them
  together. Whether they may is for the caller to check of each
  (`NervesHub.HealthDetections.dismiss_permission/1`).
  """
  @spec fetch_open_all(Scope.t(), Product.t(), [kind()], [pos_integer()]) :: [Detection.t()]
  def fetch_open_all(_scope, _product, _kinds, []), do: []

  def fetch_open_all(%Scope{} = scope, %Product{} = product, kinds, ids) when is_list(ids) do
    scope
    |> open_query(product, %{kinds: kinds})
    |> where([detection: f], f.id in ^ids)
    |> order_by([detection: f], asc: f.started_at, asc: f.id)
    |> select([device: d, detection: f, health: h], {f, d, h})
    |> Repo.all()
    |> Enum.map(fn {detection, device, health} -> %{detection | device: %{device | latest_health: health}} end)
  end

  ## Ended

  @doc """
  How many detections of each kind in `filters.kinds` ended in the
  #{@ended_days} days before `now`, under every filter but the kinds
  picked and the detail, for the page's kinds rail.
  """
  @spec ended_rail(Scope.t(), Product.t(), filters(), DateTime.t()) :: %{kind() => non_neg_integer()}
  def ended_rail(%Scope{} = scope, %Product{} = product, filters, %DateTime{} = now) do
    counts =
      scope
      |> ended_query(product, Map.merge(filters, %{picked: [], detail: nil}), now)
      |> group_by([detection: f], f.kind)
      |> select([detection: f], {f.kind, count(f.id)})
      |> Repo.all()
      |> Map.new()

    Map.new(filters.kinds, &{&1, Map.get(counts, &1, 0)})
  end

  @doc """
  The detections that ended in the #{@ended_days} days before `now` under
  `filters`, counted for the page's header: how many, on how many devices,
  and how many recovered, were dismissed or ended another way.
  """
  @spec ended_summary(Scope.t(), Product.t(), filters(), DateTime.t()) :: %{
          total: non_neg_integer(),
          devices: non_neg_integer(),
          recovered: non_neg_integer(),
          dismissed: non_neg_integer(),
          other: non_neg_integer()
        }
  def ended_summary(%Scope{} = scope, %Product{} = product, filters, %DateTime{} = now) do
    scope
    |> ended_query(product, filters, now)
    |> select([device: d, detection: f], %{
      total: count(f.id),
      devices: count(d.id, :distinct),
      recovered: filter(count(f.id), f.end_reason == :recovered),
      dismissed: filter(count(f.id), f.end_reason == :dismissed),
      other: filter(count(f.id), f.end_reason not in [:recovered, :dismissed])
    })
    |> Repo.one()
  end

  @doc """
  The detections that ended in the #{@ended_days} days before `now` under
  `filters`, by the day they ended in `time_zone`, newest first: the first
  #{@ended_shown} of each day, or up to #{@ended_most} of the days in
  `expanded`. An anomaly comes with its `Anomaly`, for whether it was
  useful.
  """
  @spec by_day(Scope.t(), Product.t(), filters(), String.t(), DateTime.t(), [Date.t()]) :: [
          %{day: Date.t(), count: non_neg_integer(), rows: [ended_row()]}
        ]
  def by_day(%Scope{} = scope, %Product{} = product, filters, time_zone, %DateTime{} = now, expanded \\ []) do
    inner =
      scope
      |> ended_query(product, filters, now)
      |> select([detection: f], %{
        id: f.id,
        ended_at: f.ended_at,
        day: fragment("(? AT TIME ZONE 'UTC' AT TIME ZONE ?)::date", f.ended_at, ^time_zone)
      })

    ranked =
      from(s in subquery(inner),
        windows: [
          ordered: [partition_by: s.day, order_by: [desc: s.ended_at, desc: s.id]],
          day: [partition_by: s.day]
        ],
        select: %{id: s.id, day: s.day, rank: over(row_number(), :ordered), total: over(count(s.id), :day)}
      )

    picked =
      from(r in subquery(ranked),
        where: r.rank <= ^@ended_shown or (r.day in type(^expanded, {:array, :date}) and r.rank <= ^@ended_most),
        order_by: [desc: r.day, asc: r.rank],
        select: r
      )
      |> Repo.all()

    rows = picked |> Enum.map(& &1.id) |> load() |> with_anomalies()

    picked
    |> Enum.chunk_by(& &1.day)
    |> Enum.map(fn [first | _rest] = day ->
      %{day: first.day, count: first.total, rows: for(%{id: id} <- day, row = rows[id], do: row)}
    end)
  end

  @doc """
  The devices with detections that ended in the #{@ended_days} days before
  `now` under `filters`, the one that ended last first: the first
  #{@shown}, or up to #{@most} when `all?`, each with those detections,
  newest first, and how many devices there are in all.
  """
  @spec ended_by_device(Scope.t(), Product.t(), filters(), DateTime.t(), boolean()) :: %{
          count: non_neg_integer(),
          devices: [%{device: Device.t(), rows: [ended_row()]}]
        }
  def ended_by_device(%Scope{} = scope, %Product{} = product, filters, %DateTime{} = now, all? \\ false) do
    query = ended_query(scope, product, filters, now)

    count = query |> select([device: d], count(d.id, :distinct)) |> Repo.one()

    device_ids =
      query
      |> group_by([device: d], d.id)
      |> order_by([device: d, detection: f], desc: max(f.ended_at), asc: d.id)
      |> limit(^if(all?, do: @most, else: @shown))
      |> select([device: d], d.id)
      |> Repo.all()

    rows =
      query
      |> where([device: d], d.id in ^device_ids)
      |> order_by([detection: f], desc: f.ended_at, desc: f.id)
      |> select([device: d, detection: f], {f, d})
      |> Repo.all()
      |> Enum.map(fn {detection, device} -> %{detection | device: device} end)
      |> Map.new(&{&1.id, &1})
      |> with_anomalies()
      |> Map.values()
      |> Enum.group_by(& &1.detection.device_id)

    %{
      count: count,
      devices: ended_devices(device_ids, rows)
    }
  end

  defp ended_devices(device_ids, rows) do
    for device_id <- device_ids, [first | _rest] = device_rows = rows[device_id] do
      %{
        device: first.detection.device,
        rows: Enum.sort_by(device_rows, &{&1.detection.ended_at, &1.detection.id}, &>=/2)
      }
    end
  end

  ## Filters

  @doc """
  What the page's filters can pick from among the open detections
  (`:open`) or those that ended in the #{@ended_days} days before `now`
  (`:ended`), each under the other filters:

    * `details` - what the kinds picked can be narrowed by, as
      `%{value:, kind:, version:, count:}`, most first: the metrics and
      alarm names of those named by one (`kind` is the kind that names
      them), or with one kind picked alone, its own: networks for flapping
      connections, and the firmware failing updates were last sent, with
      its `version`;
    * `firmware` - the firmware versions the devices run, as
      `{version, count}`, most first.
  """
  @spec facets(Scope.t(), Product.t(), :open | :ended, filters(), DateTime.t()) :: %{
          details: [%{value: String.t(), kind: kind(), version: String.t() | nil, count: pos_integer()}],
          firmware: [{String.t(), pos_integer()}]
        }
  def facets(%Scope{} = scope, %Product{} = product, view, filters, %DateTime{} = now) do
    details =
      scope
      |> view_query(product, view, Map.put(filters, :detail, nil), now)
      |> where([detection: f], f.kind in ^detail_kinds(filters[:picked]))
      |> group_by([detection: f], [detail(f), f.kind])
      |> select([detection: f], %{
        value: detail(f),
        kind: f.kind,
        version: max(fragment("?->'target'->>'version'", f.metadata)),
        count: count(f.id)
      })
      |> Repo.all()
      |> Enum.reject(&is_nil(&1.value))
      |> merge_details()

    firmware =
      scope
      |> view_query(product, view, Map.put(filters, :firmware, nil), now)
      |> where([device: d], not is_nil(d.firmware_metadata["version"]))
      |> group_by([device: d], fragment("?->>'version'", d.firmware_metadata))
      |> select([device: d, detection: f], {fragment("?->>'version'", d.firmware_metadata), count(f.id)})
      |> Repo.all()
      |> Enum.sort_by(fn {version, count} -> {-count, version} end)

    %{details: details, firmware: firmware}
  end

  # A metric can be named by more than one kind (a threshold and an
  # anomaly on memory): it's one choice, counted once for each.
  defp merge_details(details) do
    details
    |> Enum.group_by(& &1.value)
    |> Enum.map(fn {_value, [first | _rest] = same} -> %{first | count: Enum.sum_by(same, & &1.count)} end)
    |> Enum.sort_by(&{-&1.count, &1.value})
  end

  defp detail_kinds([kind]), do: [kind]
  defp detail_kinds(picked) when picked in [nil, []], do: @keyed
  defp detail_kinds(picked), do: Enum.filter(picked, &(&1 in @keyed))

  ## Queries

  defp view_query(scope, product, :open, filters, _now), do: open_query(scope, product, filters)
  defp view_query(scope, product, :ended, filters, now), do: ended_query(scope, product, filters, now)

  defp open_query(scope, product, filters) do
    scope
    |> detections(product, filters.kinds)
    |> where([detection: f], is_nil(f.ended_at))
    |> filter_by(filters)
    |> filter_health(filters[:health])
  end

  defp ended_query(scope, product, filters, now) do
    since = DateTime.add(now, -@ended_days, :day)

    scope
    |> detections(product, filters.kinds)
    |> where([detection: f], not is_nil(f.ended_at) and f.ended_at >= ^since)
    |> filter_by(filters)
  end

  # The detections of `kinds` made in `product` on the devices `scope` sees,
  # with each device's health row where it has one. A device that has since
  # moved to another product keeps its detections here, ended as moved.
  # `where_visible/2` needs the device as the first binding.
  defp detections(scope, %Product{id: product_id} = product, kinds) do
    kinds = if Anomalies.visible?(scope, product), do: kinds, else: kinds -- [:anomaly, :outlier]

    from(d in Device, as: :device, where: is_nil(d.deleted_at))
    |> Visibility.where_visible(scope)
    |> join(:inner, [device: d], f in Detection,
      as: :detection,
      on: f.device_id == d.id and f.org_id == d.org_id and f.product_id == ^product_id and f.kind in ^kinds
    )
    |> join(:left, [device: d], h in assoc(d, :latest_health), as: :health)
  end

  defp filter_by(query, filters) do
    query
    |> filter_kinds(filters[:picked])
    |> filter_detail(filters[:detail])
    |> filter_firmware(filters[:firmware])
    |> filter_search(filters[:search])
  end

  defp filter_kinds(query, picked) when picked in [nil, []], do: query
  defp filter_kinds(query, picked), do: where(query, [detection: f], f.kind in ^picked)

  defp filter_health(query, nil), do: query

  defp filter_health(query, section) when section in @sections,
    do: where(query, [detection: f, health: h], section(f, h) == ^Atom.to_string(section))

  defp filter_detail(query, detail) when detail in [nil, ""], do: query
  defp filter_detail(query, detail), do: where(query, [detection: f], detail(f) == ^detail)

  defp filter_firmware(query, firmware) when firmware in [nil, ""], do: query
  defp filter_firmware(query, firmware), do: where(query, [device: d], d.firmware_metadata["version"] == ^firmware)

  defp filter_search(query, search) when search in [nil, ""], do: query

  defp filter_search(query, search),
    do: where(query, [device: d], ilike(d.identifier, ^"%#{ListQuery.escape_like(search)}%"))

  # The detections `ids`, each with its device, by ID.
  defp load([]), do: %{}

  defp load(ids) do
    Detection
    |> where([f], f.id in ^ids)
    |> preload(device: :product)
    |> Repo.all()
    |> Map.new(&{&1.id, &1})
  end

  # Each ended detection as a row: an anomaly with its `Anomaly` (rating and
  # who rated it), and an anomaly or outlier an update reset with the
  # firmware version it reset to (`Anomalies.reset_versions/1`).
  defp with_anomalies(detections) do
    episode_ids = for {id, %Detection{kind: kind}} <- detections, kind in Anomaly.kinds(), do: id

    episodes =
      if episode_ids == [] do
        %{}
      else
        Anomaly
        |> where([a], a.id in ^episode_ids)
        |> preload([:rated_by, :feedback_by])
        |> Repo.all()
        |> Map.new(&{&1.id, &1})
      end

    reset_to = episodes |> Map.values() |> Anomalies.reset_versions()

    Map.new(detections, fn {id, detection} ->
      anomaly = if detection.kind == :anomaly, do: episodes[id]
      {id, %{detection: detection, anomaly: anomaly, reset_to: reset_to[id]}}
    end)
  end
end
