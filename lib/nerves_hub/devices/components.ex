defmodule NervesHub.Devices.Components do
  @moduledoc """
  What each device is connected to, from its `components` snapshots.

  A device sends its whole component set, never single changes (see
  docs/components.md for why). `sync_snapshot/3` compares the set with what is
  stored, writes only the rows that changed, and records each change as
  history. A snapshot that changes nothing costs one read.

  Current components live in PostgreSQL (`NervesHub.Devices.DeviceComponent`),
  where the device page and the product's Components page read them. Changes go
  to ClickHouse (`NervesHub.Devices.DeviceComponentHistory`), as alarm
  transitions do, and are skipped where analytics are off.

  A component is missing when the device can't reach it or stops listing it.
  Neither deletes it, because a sensor that dropped off its gateway is the one
  somebody is looking for. `forget/3` deletes one, and a device storing more
  than 1,000 loses those missing longest.

  A component can also report what it measures and what state it is in.
  `record_readings/2` keeps each component's latest readings on its row and
  every reading in ClickHouse (`NervesHub.Devices.DeviceComponentReading`).
  `record_state/3` keeps the current state on the row and each change in the
  component's history. A snapshot may carry state too, which replaces what is
  stored. Neither changes whether a component is working or missing.
  """

  import Ecto.Query

  alias NervesHub.Analytics.Buffer
  alias NervesHub.AnalyticsRepo
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceComponent
  alias NervesHub.Devices.DeviceComponentHistory
  alias NervesHub.Devices.DeviceComponentReading
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Extensions.PubSub, as: ExtensionsPubSub
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  require Logger

  @max_components 500

  # How many a device keeps, listed or not. Twice what one snapshot can list,
  # so pruning only ever reaches components no snapshot lists any more.
  @max_stored 1000
  @max_string_length 255

  # How many models the product's Components page lists.
  @max_models 200
  @namespace_pattern ~r/\A[a-z][a-z0-9_]{0,31}\z/

  # Reading and state names, and how much of either is kept.
  @name_pattern ~r/\A[a-z][a-z0-9_]{0,63}\z/
  @max_states 8
  @max_state_value_length 64
  @max_reports_per_message 60
  @max_readings 20

  # A reading is believed from a day back to an hour ahead. A clock further
  # ahead would make its readings the newest for as long as it was ahead, so
  # the corrected clock's readings couldn't replace them.
  @max_reading_age_seconds 24 * 60 * 60

  # A component's row holds its latest readings for the device page's list,
  # not a record: ClickHouse has every one. So the row is rewritten at most
  # once in this many seconds of the device's clock, unless a report brings a
  # reading it doesn't have yet. The list can be that far behind.
  @latest_readings_interval_seconds 10

  # How many of a state's changes a panel's timeline reads from the last day.
  # A contact that bounces can change thousands of times.
  @max_state_changes 300
  # Far past anything a sensor measures, and small enough that drawing a
  # sparkline's range from two readings can't overflow a float.
  @max_reading_magnitude 1.0e15

  # A key in `versions` names something the component holds ("firmware",
  # "keypad_config"), written as a namespace is.
  @max_versions 16
  @version_key_pattern @namespace_pattern

  # The same window `NervesHub.Extensions.Alarms` believes a device's clock in.
  @max_future_skew_seconds 60 * 60
  @max_age_seconds 72 * 60 * 60

  @required ~w(namespace vendor model serial)
  @optional ~w(name vendor_name model_name hardware_revision address)

  # Written on every upsert. `first_seen_at` and `inserted_at` are left alone,
  # since they say when the component was first seen, not last.
  @replaced [
    :vendor,
    :model,
    :name,
    :vendor_name,
    :model_name,
    :hardware_revision,
    :versions,
    :address,
    :reachable,
    :listed,
    :last_seen_at,
    :missing_since,
    :state,
    :updated_at
  ]

  @typedoc """
  One component from a snapshot once `parse/2` has read it. `last_seen_at` is
  `nil` where the device gave no believable time.
  """
  @type entry() :: %{
          namespace: String.t(),
          vendor: String.t(),
          model: String.t(),
          serial: String.t(),
          name: String.t() | nil,
          vendor_name: String.t() | nil,
          model_name: String.t() | nil,
          hardware_revision: String.t() | nil,
          versions: %{optional(String.t()) => String.t()},
          address: String.t() | nil,
          reachable: boolean(),
          last_seen_at: DateTime.t() | nil,
          state: %{String.t() => String.t()} | nil
        }

  @type rejection() ::
          :not_a_list
          | :too_many
          | :malformed_entry
          | :bad_namespace
          | :bad_version_key
          | :too_long
          | :duplicate
          | :bad_state

  @doc """
  Reads a snapshot's `components` list, or says why it is rejected.

  All or nothing, as docs/components.md describes: the set replaces what is
  stored, so an entry that can't be read would otherwise count as a component
  the device no longer has. Fields the contract doesn't name are ignored.
  """
  @spec parse(term(), DateTime.t()) :: {:ok, [entry()]} | {:error, rejection()}
  def parse(components, now \\ DateTime.utc_now())

  def parse(components, _now) when is_list(components) and length(components) > @max_components, do: {:error, :too_many}

  def parse(components, now) when is_list(components) do
    components
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn component, {:ok, acc, seen} ->
      with {:ok, entry} <- parse_entry(component, now),
           key = {entry.namespace, entry.serial},
           false <- MapSet.member?(seen, key) do
        {:cont, {:ok, [entry | acc], MapSet.put(seen, key)}}
      else
        true -> {:halt, {:error, :duplicate}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, entries, _seen} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  def parse(_components, _now), do: {:error, :not_a_list}

  defp parse_entry(component, now) when is_map(component) do
    with {:ok, required} <- strings(component, @required, required: true),
         {:ok, optional} <- strings(component, @optional, required: false),
         :ok <- check_namespace(required["namespace"]),
         {:ok, versions} <- versions(component["versions"]),
         {:ok, reachable} <- reachable(component["reachable"]),
         {:ok, state} <- snapshot_state(component["state"]) do
      entry =
        Map.merge(required, optional)
        |> Map.new(fn {key, value} -> {String.to_existing_atom(key), value} end)
        |> Map.put(:versions, versions)
        |> Map.put(:reachable, reachable)
        |> Map.put(:last_seen_at, device_time(component["last_seen_at"], now))
        |> Map.put(:state, state)

      {:ok, entry}
    end
  end

  defp parse_entry(_component, _now), do: {:error, :malformed_entry}

  # An optional field sent empty counts as left out. A required one can't be.
  defp strings(component, keys, opts) do
    required = Keyword.fetch!(opts, :required)

    Enum.reduce_while(keys, {:ok, %{}}, fn key, {:ok, acc} ->
      case Map.get(component, key) do
        absent when absent in [nil, ""] and not required -> {:cont, {:ok, Map.put(acc, key, nil)}}
        value when is_binary(value) and value != "" -> check_length(key, value, acc)
        _missing_or_not_a_string -> {:halt, {:error, :malformed_entry}}
      end
    end)
  end

  # Counted in code points, as PostgreSQL counts a varchar. This runs on
  # whatever a device sends, before its rate limit, and a code point is at
  # most four bytes, so anything longer than that is refused before it is
  # read. Text that isn't valid UTF-8, or holds a NUL, is malformed:
  # PostgreSQL can store neither, and would raise mid-transaction rather than
  # refuse the snapshot.
  defp check_length(key, value, acc) do
    cond do
      byte_size(value) > @max_string_length * 4 -> {:halt, {:error, :too_long}}
      not storable?(value) -> {:halt, {:error, :malformed_entry}}
      length(String.to_charlist(value)) > @max_string_length -> {:halt, {:error, :too_long}}
      true -> {:cont, {:ok, Map.put(acc, key, value)}}
    end
  end

  # Storable text of at most `max` code points, refused by its size before it
  # is read, as `check_length/3` does.
  defp fits?(value, max),
    do: byte_size(value) <= max * 4 and storable?(value) and length(String.to_charlist(value)) <= max

  # Whether PostgreSQL can store `value` as text or in jsonb: valid UTF-8 with
  # no NUL.
  defp storable?(value) when is_binary(value), do: String.valid?(value) and not String.contains?(value, <<0>>)

  defp check_namespace(namespace) do
    if Regex.match?(@namespace_pattern, namespace), do: :ok, else: {:error, :bad_namespace}
  end

  # What the component holds and which version of each. A version sent empty
  # counts as left out, as an optional field does.
  defp versions(nil), do: {:ok, %{}}
  defp versions(versions) when is_map(versions) and map_size(versions) > @max_versions, do: {:error, :too_many}

  defp versions(versions) when is_map(versions) do
    Enum.reduce_while(versions, {:ok, %{}}, fn
      {key, value}, {:ok, acc} when is_binary(key) and is_binary(value) ->
        cond do
          not Regex.match?(@version_key_pattern, key) -> {:halt, {:error, :bad_version_key}}
          value == "" -> {:cont, {:ok, acc}}
          true -> check_length(key, value, acc)
        end

      _entry, _acc ->
        {:halt, {:error, :malformed_entry}}
    end)
  end

  defp versions(_versions), do: {:error, :malformed_entry}

  # `nil` when the entry says nothing about state, which leaves what is stored.
  defp snapshot_state(nil), do: {:ok, nil}

  defp snapshot_state(state) when is_map(state) and map_size(state) <= @max_states do
    if Enum.all?(state, fn {name, value} -> state_name?(name) and state_value?(value) end),
      do: {:ok, state},
      else: {:error, :bad_state}
  end

  defp snapshot_state(_state), do: {:error, :bad_state}

  defp state_name?(name), do: is_binary(name) and Regex.match?(@name_pattern, name)

  defp state_value?(value), do: is_binary(value) and value != "" and fits?(value, @max_state_value_length)

  # A readings report or state change names its component as a snapshot does.
  # Checked before the name reaches a query, which would raise on text
  # PostgreSQL can't store.
  defp component_key?(namespace, serial) do
    is_binary(namespace) and is_binary(serial) and Regex.match?(@namespace_pattern, namespace) and serial != "" and
      fits?(serial, @max_string_length)
  end

  defp reachable(nil), do: {:ok, true}
  defp reachable(reachable) when is_boolean(reachable), do: {:ok, reachable}
  defp reachable(_reachable), do: {:error, :malformed_entry}

  # A time is used only where it is believable, as `NervesHub.Extensions.Alarms`
  # does: a clock that hasn't caught up with NTP can say 1970.
  defp device_time(timestamp, now) when is_binary(timestamp) do
    with {:ok, parsed, _offset} <- DateTime.from_iso8601(timestamp),
         ahead = DateTime.diff(parsed, now, :second),
         true <- ahead <= @max_future_skew_seconds and -ahead <= @max_age_seconds do
      parsed
    else
      _ -> nil
    end
  end

  defp device_time(_absent, _now), do: nil

  @doc """
  Records a device's snapshot: `entries` is everything it has now.

  New components are inserted, changed ones updated, and stored ones the
  snapshot leaves out are marked unlisted. The comparison and the writes are
  one transaction, so a page never reads half a snapshot. History is buffered
  after the commit, outside it, so a ClickHouse hiccup can't lose the
  PostgreSQL write. An open device page is told whenever a row was written,
  which is more often than history is: a new name or a later `last_seen_at`
  changes what the page shows without being a change worth recording.

  A snapshot that changes nothing writes no component. It still says the
  device has just looked, so when it came is kept on the device's connection
  (`reported_at/2`) and an open page hears `components:reported`.
  """
  @spec sync_snapshot(DeviceInfo.t(), [entry()], DateTime.t()) :: :ok
  def sync_snapshot(%DeviceInfo{} = device_info, entries, %DateTime{} = now \\ DateTime.utc_now())
      when is_list(entries) do
    now = usec(now)

    Repo.transact(fn ->
      stored =
        DeviceComponent
        |> where(device_id: ^device_info.device_id)
        |> Repo.all()
        |> Map.new(&{{&1.namespace, &1.serial}, &1})

      {rows, events} = plan(device_info, entries, stored, now)
      {unlisted, unlisted_events} = unlisted(entries, stored, now)

      :ok = upsert(rows)
      :ok = mark_unlisted(unlisted, now)
      pruned_events = prune(device_info.device_id, entries, stored, now)
      :ok = mark_reported(device_info.device_id, now)

      written? = rows != [] or unlisted != [] or pruned_events != []
      {:ok, {written?, events ++ unlisted_events ++ pruned_events}}
    end)
    |> case do
      {:ok, {false, []}} ->
        broadcast(device_info.device_id, "components:reported")

      {:ok, {_written?, events}} ->
        :ok = write_history(device_info, events)
        broadcast(device_info.device_id)

      {:error, reason} ->
        Logger.warning("[Components] failed to sync device #{device_info.device_id}: #{inspect(reason)}")
        :ok
    end
  end

  defp mark_reported(device_id, now) do
    {_count, _} =
      DeviceConnection
      |> where(device_id: ^device_id)
      |> Repo.update_all(set: [components_reported_at: now])

    :ok
  end

  # The rows to write and the history to record. A row only goes out when
  # something in it differs from what is stored: an unchanged snapshot writes
  # none.
  defp plan(device_info, entries, stored, now) do
    Enum.reduce(entries, {[], []}, fn entry, {rows, events} ->
      previous = Map.get(stored, {entry.namespace, entry.serial})
      row = row(device_info, entry, previous, now)

      if previous && unchanged?(row, previous) do
        {rows, events}
      else
        {[row | rows], changes(entry, previous, now) ++ events}
      end
    end)
  end

  defp row(device_info, entry, previous, now) do
    missing_since =
      cond do
        entry.reachable -> nil
        previous && previous.missing_since -> previous.missing_since
        true -> now
      end

    %{
      device_id: device_info.device_id,
      product_id: device_info.product_id,
      namespace: entry.namespace,
      vendor: entry.vendor,
      model: entry.model,
      serial: entry.serial,
      name: entry.name,
      vendor_name: entry.vendor_name,
      model_name: entry.model_name,
      hardware_revision: entry.hardware_revision,
      versions: entry.versions,
      address: entry.address,
      reachable: entry.reachable,
      listed: true,
      last_seen_at: last_seen_at(entry, previous),
      first_seen_at: (previous && previous.first_seen_at) || now,
      missing_since: missing_since,
      state: stored_state(entry.state, previous, now),
      inserted_at: now,
      updated_at: now
    }
  end

  # A snapshot's state replaces what is stored, keeping when each value it
  # repeats was set. One that says nothing about state leaves it alone.
  #
  # A snapshot carries no time for its state, so a value it sets is stamped
  # with the platform's clock and marked as coming from a snapshot. A change
  # is stamped with the device's clock, and the two can't be compared.
  defp stored_state(nil, previous, _now), do: (previous && previous.state) || %{}

  defp stored_state(state, previous, now) do
    stored = (previous && previous.state) || %{}

    Map.new(state, fn {name, value} ->
      case stored do
        %{^name => %{"value" => ^value} = kept} -> {name, kept}
        _ -> {name, %{"value" => value, "since" => DateTime.to_iso8601(now), "detail" => nil, "snapshot" => true}}
      end
    end)
  end

  # The device's time where it gave a believable one, and otherwise the last
  # one it gave. Never the arrival time: that would change every row on every
  # snapshot, and an unchanged snapshot is meant to write none. The web UI
  # falls back to when the device itself was last seen for a working
  # component, and to when it went missing for a missing one.
  defp last_seen_at(%{last_seen_at: %DateTime{} = at}, _previous), do: usec(at)
  defp last_seen_at(_entry, %DeviceComponent{last_seen_at: at}), do: at
  defp last_seen_at(_entry, nil), do: nil

  defp unchanged?(row, previous) do
    Enum.all?(@replaced -- [:updated_at], fn field -> Map.fetch!(row, field) == Map.fetch!(previous, field) end)
  end

  defp changes(entry, nil, now) do
    appeared = event(entry, "appeared", "", now)

    # A microsecond after appearing, so the Recent list, ordered by time alone,
    # shows the two in the order they happened.
    status =
      if entry.reachable,
        do: [appeared],
        else: [appeared, event(entry, "missing", "unreachable", DateTime.add(now, 1, :microsecond))]

    status ++ state_changes(entry, %{}, now)
  end

  defp changes(entry, previous, now) do
    was_working? = DeviceComponent.status(previous) == :working

    status =
      cond do
        was_working? and not entry.reachable -> [event(entry, "missing", "unreachable", now)]
        not was_working? and entry.reachable -> [event(entry, "returned", "", now)]
        true -> []
      end

    status ++ version_changes(entry, previous, now) ++ state_changes(entry, previous.state, now)
  end

  # One event however many versions moved, so a snapshot writes at most one
  # per component. A version the component stops reporting, or reports for
  # the first time, isn't a change: a node that can't be asked for its
  # firmware on one snapshot would otherwise record a change every time it
  # answered again.
  defp version_changes(entry, previous, now) do
    moved =
      for {key, version} <- entry.versions,
          Map.get(previous.versions, key, version) != version,
          into: %{},
          do: {key, Map.fetch!(previous.versions, key)}

    if moved == %{},
      do: [],
      else: [entry |> event("version_changed", "", now) |> Map.put(:previous_versions, moved)]
  end

  # A state the snapshot sets to a value it didn't have. One it leaves out is
  # no longer shown but isn't a change: the device has stopped saying, not
  # said something new.
  defp state_changes(%{state: nil}, _stored, _now), do: []

  defp state_changes(entry, stored, now) do
    for {name, value} <- Enum.sort(entry.state), get_in(stored, [name, "value"]) != value do
      entry
      |> event("state_changed", "", now)
      |> Map.merge(%{state: name, value: value})
    end
  end

  defp unlisted(entries, stored, now) do
    listed = MapSet.new(entries, &{&1.namespace, &1.serial})

    stored
    |> Enum.reject(fn {key, component} -> MapSet.member?(listed, key) or not component.listed end)
    |> Enum.map(fn {_key, component} ->
      events =
        if DeviceComponent.status(component) == :working,
          do: [event(component, "missing", "unlisted", now)],
          else: []

      {component.id, events}
    end)
    |> Enum.unzip()
    |> then(fn {ids, events} -> {ids, List.flatten(events)} end)
  end

  defp event(component, event, detail, at) do
    %{
      namespace: component.namespace,
      serial: component.serial,
      event: event,
      detail: detail,
      versions: component.versions,
      previous_versions: %{},
      state: "",
      value: "",
      timestamp: at
    }
  end

  defp upsert([]), do: :ok

  defp upsert(rows) do
    {_count, _} =
      Repo.insert_all(DeviceComponent, rows,
        on_conflict: {:replace, @replaced},
        conflict_target: [:device_id, :namespace, :serial]
      )

    :ok
  end

  # A device that keeps listing new serials, such as a gateway that sees
  # Bluetooth devices with rotating addresses, would otherwise grow its stored
  # set without end, and every snapshot, page and count would read all of it.
  # Past `@max_stored`, the components missing longest are forgotten. The size
  # comes from what this transaction already read, so only the delete costs a
  # query, and only when this snapshot takes the device past it.
  defp prune(device_id, entries, stored, now) do
    keys = MapSet.union(MapSet.new(Map.keys(stored)), MapSet.new(entries, &{&1.namespace, &1.serial}))
    over = MapSet.size(keys) - @max_stored

    if over > 0 do
      oldest =
        DeviceComponent
        |> where(device_id: ^device_id, listed: false)
        |> order_by(asc: :missing_since, asc: :id)
        |> limit(^over)
        |> select([c], c.id)

      {_count, pruned} =
        DeviceComponent
        |> where([c], c.id in subquery(oldest))
        |> select([c], c)
        |> Repo.delete_all()

      Enum.map(pruned, &event(&1, "forgotten", "", now))
    else
      []
    end
  end

  defp mark_unlisted([], _now), do: :ok

  defp mark_unlisted(ids, now) do
    {_count, _} =
      DeviceComponent
      |> where([c], c.id in ^ids)
      |> update([c],
        set: [
          listed: false,
          missing_since: fragment("COALESCE(?, ?)", c.missing_since, ^now),
          updated_at: ^now
        ]
      )
      |> Repo.update_all([])

    :ok
  end

  # ------------------------------------------------------- readings and state

  @typedoc """
  One `components:readings` report once `parse_readings/2` has read it: the
  component, when the device took the readings, and the readings kept, sorted
  by name.
  """
  @type readings_report() :: %{
          namespace: String.t(),
          serial: String.t(),
          timestamp: DateTime.t(),
          metrics: [{String.t(), float()}]
        }

  @doc """
  Reads a `components:readings` message's reports, skipping the ones that
  can't be read, as docs/components.md describes. Unlike a snapshot, one bad
  report doesn't cost the rest: each stands alone.
  """
  @spec parse_readings(term(), DateTime.t()) :: [readings_report()]
  def parse_readings(reports, now \\ DateTime.utc_now())

  def parse_readings(reports, now) when is_list(reports) do
    reports
    |> Enum.take(@max_reports_per_message)
    |> Enum.flat_map(&parse_report(&1, now))
  end

  def parse_readings(_reports, _now), do: []

  defp parse_report(
         %{"namespace" => namespace, "serial" => serial, "timestamp" => timestamp, "metrics" => metrics},
         now
       )
       when is_binary(timestamp) and is_map(metrics) do
    with true <- component_key?(namespace, serial),
         {:ok, at, _offset} <- DateTime.from_iso8601(timestamp),
         ahead = DateTime.diff(at, now, :second),
         true <- ahead <= @max_future_skew_seconds and -ahead <= @max_reading_age_seconds,
         [_ | _] = kept <- readings(metrics) do
      [%{namespace: namespace, serial: serial, timestamp: usec(at), metrics: kept}]
    else
      _ -> []
    end
  end

  defp parse_report(_report, _now), do: []

  # At most `@max_readings` names, in sorted order, so which are kept doesn't
  # depend on how the device's JSON library ordered them.
  defp readings(metrics) do
    metrics
    |> Enum.filter(fn {name, value} ->
      is_binary(name) and Regex.match?(@name_pattern, name) and is_number(value) and
        abs(value) <= @max_reading_magnitude
    end)
    |> Enum.sort()
    |> Enum.take(@max_readings)
    |> Enum.map(fn {name, value} -> {name, value / 1} end)
  end

  @doc """
  Records what a device's components measured: every reading in ClickHouse,
  and the latest value of each on the component's row.

  The rows are written in one statement, and a row is rewritten at most once
  every ten seconds of the device's clock unless a report brings a reading it
  hasn't had, so a gateway with many busy sensors doesn't rewrite a row per
  sensor per message. The list can be that far behind the panel's charts.

  Reports for a component the device hasn't listed in a snapshot are ignored.
  How many there were comes back as `unknown`, so the extension can ask the
  device for its set.
  """
  @spec record_readings(DeviceInfo.t(), [readings_report()]) :: %{
          stored: non_neg_integer(),
          unknown: non_neg_integer()
        }
  def record_readings(%DeviceInfo{} = device_info, reports) when is_list(reports) do
    stored = components_by_key(device_info.device_id, reports)
    {known, unknown} = Enum.split_with(reports, &Map.has_key?(stored, {&1.namespace, &1.serial}))

    if known != [] do
      :ok = write_latest(stored, known)
      :ok = write_readings(device_info, known, stored)
      broadcast(device_info.device_id, "components:reported")
    end

    %{stored: length(known), unknown: length(unknown)}
  end

  defp components_by_key(_device_id, []), do: %{}

  defp components_by_key(device_id, frames) do
    keys = MapSet.new(frames, &{&1.namespace, &1.serial})
    namespaces = keys |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    serials = keys |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    DeviceComponent
    |> where(device_id: ^device_id)
    |> where([c], c.namespace in ^namespaces and c.serial in ^serials)
    |> Repo.all()
    |> Enum.filter(&MapSet.member?(keys, {&1.namespace, &1.serial}))
    |> Map.new(&{{&1.namespace, &1.serial}, &1})
  end

  defp write_latest(stored, reports) do
    reports
    |> Enum.group_by(&{&1.namespace, &1.serial})
    |> Enum.flat_map(fn {key, component_reports} ->
      component = Map.fetch!(stored, key)

      case latest(component, component_reports) do
        {readings, readings_at} -> [{component.id, readings, readings_at}]
        :skip -> []
      end
    end)
    |> update_latest()
  end

  # Merged into what is stored, so a component that reports its battery less
  # often than its temperature keeps both, and a report older than the stored
  # value of a reading doesn't replace it. The most recent `@max_readings`
  # names are kept, so one that stops being reported eventually goes.
  defp latest(component, reports) do
    readings =
      reports
      |> Enum.sort_by(& &1.timestamp, DateTime)
      |> Enum.reduce(component.readings, fn report, readings ->
        Enum.reduce(report.metrics, readings, fn {name, value}, readings ->
          if newer?(report.timestamp, readings[name]),
            do: Map.put(readings, name, %{"value" => value, "at" => DateTime.to_iso8601(report.timestamp)}),
            else: readings
        end)
      end)
      |> Enum.sort_by(fn {_name, %{"at" => at}} -> at end, :desc)
      |> Enum.take(@max_readings)
      |> Map.new()

    readings_at = readings |> Enum.map(fn {_name, %{"at" => at}} -> parse_time(at) end) |> Enum.max(DateTime)

    if due?(component, readings, readings_at), do: {readings, readings_at}, else: :skip
  end

  defp due?(%DeviceComponent{readings: readings}, readings, _readings_at), do: false
  defp due?(%DeviceComponent{readings_at: nil}, _readings, _readings_at), do: true

  defp due?(%DeviceComponent{readings: stored, readings_at: stored_at}, readings, readings_at) do
    Enum.any?(Map.keys(readings), &(not Map.has_key?(stored, &1))) or
      DateTime.diff(readings_at, stored_at) >= @latest_readings_interval_seconds
  end

  defp update_latest([]), do: :ok

  # One UPDATE for every row, joined to the new values by id. An UPDATE rather
  # than an upsert, so a component forgotten meanwhile isn't brought back.
  defp update_latest(updates) do
    {ids, readings, readings_at} =
      updates
      |> Enum.map(fn {id, readings, at} -> {id, readings, DateTime.to_naive(at)} end)
      |> unzip3()

    {_count, _} =
      DeviceComponent
      |> join(
        :inner,
        [c],
        v in fragment(
          "SELECT * FROM unnest(?::bigint[], ?::jsonb[], ?::timestamp[]) AS v(id, readings, readings_at)",
          ^ids,
          ^readings,
          ^readings_at
        ),
        on: c.id == v.id
      )
      |> update([c, v], set: [readings: v.readings, readings_at: v.readings_at])
      |> Repo.update_all([])

    :ok
  end

  defp unzip3(triples) do
    {as, bs, cs} =
      Enum.reduce(triples, {[], [], []}, fn {a, b, c}, {as, bs, cs} -> {[a | as], [b | bs], [c | cs]} end)

    {Enum.reverse(as), Enum.reverse(bs), Enum.reverse(cs)}
  end

  defp newer?(_at, nil), do: true
  defp newer?(at, %{"at" => stored}), do: DateTime.compare(at, parse_time(stored)) != :lt

  defp parse_time(iso8601) do
    {:ok, at, _offset} = DateTime.from_iso8601(iso8601)
    usec(at)
  end

  defp write_readings(device_info, reports, stored) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      firmware_uuid = firmware_uuid(device_info)

      reports
      |> Enum.flat_map(fn report ->
        component = Map.fetch!(stored, {report.namespace, report.serial})

        Enum.map(report.metrics, fn {key, value} ->
          %{
            timestamp: report.timestamp,
            org_id: device_info.org_id,
            product_id: device_info.product_id,
            device_id: device_info.device_id,
            namespace: report.namespace,
            serial: report.serial,
            key: key,
            value: value,
            firmware_uuid: firmware_uuid,
            firmware_version: DeviceComponent.firmware_version(component) || ""
          }
        end)
      end)
      |> Enum.each(&Buffer.insert(DeviceComponentReading, DeviceComponentReading.changeset(&1)))
    end

    :ok
  end

  defp firmware_uuid(%DeviceInfo{firmware_metadata: %{uuid: uuid}}) when is_binary(uuid), do: uuid
  defp firmware_uuid(_device_info), do: ""

  @type state_rejection() :: :malformed | :unknown_component | :too_many_states

  @doc """
  Records a `components:state` change: the component's current state on its
  row, and the change in its history.

  Sending the value the state already has does nothing, so a device unsure
  whether a change arrived can send it again. So does a change older than the
  stored value, which a later change has already overtaken. A value a snapshot
  set is stamped with the platform's clock rather than the device's, so any
  change replaces it.
  """
  @spec record_state(DeviceInfo.t(), term(), DateTime.t()) :: :ok | {:error, state_rejection()}
  def record_state(%DeviceInfo{} = device_info, change, %DateTime{} = now \\ DateTime.utc_now()) do
    now = usec(now)

    with {:ok, change} <- parse_state(change, now),
         %DeviceComponent{} = component <-
           components_by_key(device_info.device_id, [change])[{change.namespace, change.serial}] ||
             {:error, :unknown_component},
         {:ok, state} <- put_state(component.state, change) do
      {_count, _} =
        DeviceComponent
        |> where(id: ^component.id)
        |> Repo.update_all(set: [state: state, updated_at: now])

      event =
        component
        |> event("state_changed", change.detail || "", change.changed_at)
        |> Map.merge(%{state: change.state, value: change.value})

      :ok = write_history(device_info, [event])
      broadcast(device_info.device_id, "components:reported")
    else
      :unchanged -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp parse_state(%{"namespace" => namespace, "serial" => serial, "state" => state, "value" => value} = change, now) do
    detail = change["detail"]

    if component_key?(namespace, serial) and state_name?(state) and state_value?(value) and detail?(detail) do
      {:ok,
       %{
         namespace: namespace,
         serial: serial,
         state: state,
         value: value,
         detail: if(detail != "", do: detail),
         changed_at: usec(device_time(change["changed_at"], now) || now)
       }}
    else
      {:error, :malformed}
    end
  end

  defp parse_state(_change, _now), do: {:error, :malformed}

  defp detail?(nil), do: true

  defp detail?(detail), do: is_binary(detail) and fits?(detail, @max_string_length)

  defp put_state(state, change) do
    case state[change.state] do
      %{"value" => value} when value == change.value ->
        :unchanged

      %{"snapshot" => true} ->
        {:ok, Map.put(state, change.state, stored_change(change))}

      %{"since" => since} ->
        if DateTime.before?(change.changed_at, parse_time(since)),
          do: :unchanged,
          else: {:ok, Map.put(state, change.state, stored_change(change))}

      nil when map_size(state) >= @max_states ->
        {:error, :too_many_states}

      nil ->
        {:ok, Map.put(state, change.state, stored_change(change))}
    end
  end

  defp stored_change(change),
    do: %{"value" => change.value, "since" => DateTime.to_iso8601(change.changed_at), "detail" => change.detail}

  @doc """
  Forgets one of the device's components: deletes it and records who did.

  It comes back, as a new component, if the device lists it again.
  """
  @spec forget(Device.t(), pos_integer(), String.t()) :: :ok | {:error, :not_found}
  def forget(%Device{} = device, component_id, actor_name) do
    DeviceComponent
    |> where(id: ^component_id, device_id: ^device.id)
    |> select([c], c)
    |> Repo.delete_all()
    |> case do
      {1, [component]} ->
        device_info = %{org_id: device.org_id, product_id: device.product_id, device_id: device.id}
        event = event(component, "forgotten", actor_name, usec(DateTime.utc_now()))
        :ok = write_history(device_info, [event])
        broadcast(device.id)

      {0, _} ->
        {:error, :not_found}
    end
  end

  @doc """
  Asks the device for a fresh snapshot, having checked on its components where
  it can.

  Reaches the device only if it has the extension attached.
  """
  @spec request_refresh(Device.t()) :: :ok
  def request_refresh(%Device{id: device_id}) do
    ExtensionsPubSub.send_to_extension(device_id, :components, :refresh)
  end

  # ------------------------------------------------------------------ reads

  @doc """
  The device's components, grouped by namespace in the order the device page
  shows them: missing first within each group, then by name.
  """
  @spec list_for_device(Device.t()) :: [DeviceComponent.t()]
  def list_for_device(%Device{id: device_id}) do
    DeviceComponent
    |> where(device_id: ^device_id)
    |> order_by([c],
      asc: c.namespace,
      asc: c.listed and c.reachable,
      asc_nulls_last: c.name,
      asc: c.serial
    )
    |> Repo.all()
  end

  @doc "One of the device's components, or `nil`."
  @spec get_for_device(Device.t(), term()) :: DeviceComponent.t() | nil
  def get_for_device(%Device{id: device_id}, component_id) do
    case Integer.parse(to_string(component_id)) do
      {id, ""} -> Repo.get_by(DeviceComponent, id: id, device_id: device_id)
      _ -> nil
    end
  end

  @doc "How many of the device's components are missing."
  @spec missing_count(Device.t()) :: non_neg_integer()
  def missing_count(%Device{id: device_id}) do
    DeviceComponent
    |> where(device_id: ^device_id)
    |> where([c], not (c.listed and c.reachable))
    |> Repo.aggregate(:count)
  end

  @doc """
  When the device last said anything about its components, or `nil` when
  nothing says.

  That's when it last sent the whole set, changed or not, or the last change or
  reading of one of `components`, the device's own, if that's later. A reading
  goes by the device's clock, so one from ahead of ours counts as now.
  """
  @spec reported_at(Device.t(), [DeviceComponent.t()], DateTime.t()) :: DateTime.t() | nil
  def reported_at(%Device{id: device_id}, components, now \\ DateTime.utc_now()) do
    snapshot =
      DeviceConnection
      |> where(device_id: ^device_id)
      |> select([c], c.components_reported_at)
      |> Repo.one()

    [snapshot | Enum.flat_map(components, &[&1.updated_at, &1.readings_at])]
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
    |> case do
      nil -> nil
      at -> Enum.min([at, now], DateTime)
    end
  end

  @doc """
  The component's recent changes, newest first, from ClickHouse. Empty where
  analytics are off.

  Read under the component's current product, as the table is ordered, so a
  device moved to another product shows only what happened after the move,
  as its metrics do.
  """
  @spec history(DeviceComponent.t(), pos_integer()) :: [DeviceComponentHistory.t()]
  def history(%DeviceComponent{} = component, limit \\ 10) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      DeviceComponentHistory
      |> where(product_id: ^component.product_id, device_id: ^component.device_id)
      |> where(namespace: ^component.namespace, serial: ^component.serial)
      |> order_by(desc: :timestamp)
      |> limit(^limit)
      |> AnalyticsRepo.all()
    else
      []
    end
  end

  @typedoc """
  A component's readings over a window, for the sparklines on its panel:
  each reading's averages, oldest first, and which window they cover.
  """
  @type readings_history() :: %{
          window: :six_hours | :fourteen_days,
          series: %{String.t() => [{DateTime.t(), float()}]}
        }

  @doc """
  The component's readings over the last six hours, averaged in five-minute
  steps. A component that reports too rarely to draw a line in six hours, such
  as a lock's battery, gets the last fourteen days in four-hour steps instead.
  Empty where analytics are off.
  """
  @spec readings_history(DeviceComponent.t(), DateTime.t()) :: readings_history()
  def readings_history(%DeviceComponent{} = component, %DateTime{} = now \\ DateTime.utc_now()) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      six_hours = readings_series(component, :six_hours, DateTime.add(now, -6, :hour))

      if Enum.any?(six_hours, fn {_key, points} -> length(points) > 1 end),
        do: %{window: :six_hours, series: six_hours},
        else: %{
          window: :fourteen_days,
          series: readings_series(component, :fourteen_days, DateTime.add(now, -14, :day))
        }
    else
      %{window: :six_hours, series: %{}}
    end
  end

  defp readings_series(component, window, since) do
    component
    |> readings_since(since)
    |> bucketed(window)
    |> AnalyticsRepo.all()
    |> Enum.group_by(& &1.key, &{to_utc_datetime(&1.at), &1.value})
    |> Map.new(fn {key, points} -> {key, Enum.sort_by(points, &elem(&1, 0), DateTime)} end)
  end

  defp readings_since(component, since) do
    DeviceComponentReading
    |> where(product_id: ^component.product_id, device_id: ^component.device_id)
    |> where(namespace: ^component.namespace, serial: ^component.serial)
    |> where([r], r.timestamp >= ^since)
  end

  # Separate clauses because the interval has to be written into the SQL: a
  # bound parameter in the select wouldn't match the one in the GROUP BY.
  defp bucketed(query, :six_hours) do
    query
    |> group_by([r], [r.key, fragment("toStartOfFiveMinutes(?)", r.timestamp)])
    |> select([r], %{key: r.key, at: fragment("toStartOfFiveMinutes(?)", r.timestamp), value: avg(r.value)})
  end

  defp bucketed(query, :fourteen_days) do
    query
    |> group_by([r], [r.key, fragment("toStartOfInterval(?, INTERVAL 4 HOUR)", r.timestamp)])
    |> select([r], %{
      key: r.key,
      at: fragment("toStartOfInterval(?, INTERVAL 4 HOUR)", r.timestamp),
      value: avg(r.value)
    })
  end

  # Bucketing functions come back as a naive datetime or a datetime, depending
  # on the column type; both name the same instant in UTC.
  defp to_utc_datetime(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
  defp to_utc_datetime(%DateTime{} = at), do: at

  @typedoc """
  How one of a component's states changed over a window: its value when the
  window began (`nil` if nothing says), and each change in it, oldest first.

  At most `@max_state_changes` changes, the latest. `truncated` says there
  were more, in which case `before` is `nil`: what the state was between the
  window opening and the first change kept isn't known.
  """
  @type state_history() :: %{
          String.t() => %{
            before: String.t() | nil,
            changes: [%{at: DateTime.t(), value: String.t(), detail: String.t()}],
            truncated: boolean()
          }
        }

  @doc """
  How each of the component's current states changed from `since` until now,
  for the timelines on its panel, as `t:state_history/0` describes. One query
  per state, since each is cut to its latest changes, and a component holds at
  most eight. Empty where analytics are off.
  """
  @spec state_history(DeviceComponent.t(), DateTime.t()) :: state_history()
  def state_history(%DeviceComponent{state: state} = component, %DateTime{} = since) when map_size(state) > 0 do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      names = Map.keys(state)

      base =
        DeviceComponentHistory
        |> where(product_id: ^component.product_id, device_id: ^component.device_id)
        |> where(namespace: ^component.namespace, serial: ^component.serial)
        |> where([h], h.event == "state_changed" and h.state in ^names)

      before =
        base
        |> where([h], h.timestamp < ^since)
        |> group_by([h], h.state)
        |> select([h], {h.state, fragment("argMax(?, ?)", h.value, h.timestamp)})
        |> AnalyticsRepo.all()
        |> Map.new()

      Map.new(names, fn name ->
        changes =
          base
          |> where([h], h.state == ^name and h.timestamp >= ^since)
          |> order_by(desc: :timestamp)
          |> limit(^(@max_state_changes + 1))
          |> select([h], %{at: h.timestamp, value: h.value, detail: h.detail})
          |> AnalyticsRepo.all()

        if length(changes) > @max_state_changes do
          kept = changes |> Enum.take(@max_state_changes) |> Enum.reverse()
          {name, %{before: nil, changes: kept, truncated: true}}
        else
          {name, %{before: before[name], changes: Enum.reverse(changes), truncated: false}}
        end
      end)
    else
      %{}
    end
  end

  def state_history(%DeviceComponent{}, _since), do: %{}

  @doc """
  The product's components counted as the Components page shows them: how
  many there are, on how many devices, and how many are missing.
  """
  @spec product_counts(Product.t()) :: %{
          components: non_neg_integer(),
          devices: non_neg_integer(),
          working: non_neg_integer(),
          missing: non_neg_integer()
        }
  def product_counts(%Product{id: product_id}) do
    DeviceComponent
    |> where(product_id: ^product_id)
    |> select([c], %{
      components: count(c.id),
      devices: count(c.device_id, :distinct),
      missing: filter(count(c.id), not (c.listed and c.reachable))
    })
    |> Repo.one()
    |> then(&Map.put(&1, :working, &1.components - &1.missing))
  end

  @doc "How many of the product's components are missing, for the sidebar."
  @spec product_missing_count(Product.t()) :: non_neg_integer()
  def product_missing_count(%Product{id: product_id}) do
    DeviceComponent
    |> where(product_id: ^product_id)
    |> where([c], not (c.listed and c.reachable))
    |> Repo.aggregate(:count)
  end

  @doc """
  The product's components by model, most common first: how many, on how many
  devices, how many are missing and on how many devices, and the versions
  they run, most common first (`nil` for those that don't say): the key
  `DeviceComponent.version_key/1` picks, so a container's `image` and
  anything else's `firmware`.

  At most `max_models/0` models: `vendor` and `model` are the device's own
  words, so a client that put something unique in them would otherwise make
  the page as long as the product's component count.
  """
  @spec models(Product.t()) :: [map()]
  def models(%Product{id: product_id}) do
    base = where(DeviceComponent, product_id: ^product_id)

    # The version is DeviceComponent.version_key/1, in SQL.
    versions =
      base
      |> select([c], %{
        namespace: c.namespace,
        vendor: c.vendor,
        model: c.model,
        version: fragment("?->>(CASE ? WHEN 'container' THEN 'image' ELSE 'firmware' END)", c.versions, c.namespace)
      })
      |> subquery()
      |> group_by([c], [c.namespace, c.vendor, c.model, c.version])
      |> select([c], {{c.namespace, c.vendor, c.model}, {c.version, count()}})
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    base
    |> group_by([c], [c.namespace, c.vendor, c.model])
    |> select([c], %{
      namespace: c.namespace,
      vendor: c.vendor,
      model: c.model,
      vendor_name: max(c.vendor_name),
      model_name: max(c.model_name),
      count: count(c.id),
      devices: count(c.device_id, :distinct),
      missing: filter(count(c.id), not (c.listed and c.reachable)),
      missing_devices: filter(count(c.device_id, :distinct), not (c.listed and c.reachable))
    })
    |> order_by([c], desc: count(c.id), asc: c.namespace, asc: c.vendor, asc: c.model)
    |> limit(@max_models)
    |> Repo.all()
    |> Enum.map(fn model ->
      key = {model.namespace, model.vendor, model.model}

      model
      |> Map.put(:working, model.count - model.missing)
      |> Map.put(:versions, versions |> Map.get(key, []) |> Enum.sort_by(&elem(&1, 1), :desc))
    end)
  end

  @doc "How many models `models/1` returns at most."
  @spec max_models() :: 200
  def max_models(), do: @max_models

  @doc "How many components a device keeps at most, listed or not."
  @spec max_stored() :: 1000
  def max_stored(), do: @max_stored

  @doc """
  One model in `product`, summed up as `models/1` sums up each: its names,
  how many there are, on how many devices, and how many are missing.

  `nil` when no device in the product reports it.
  """
  @spec model_summary(Product.t(), map()) :: map() | nil
  def model_summary(%Product{id: product_id}, %{namespace: namespace, vendor: vendor, model: model}) do
    DeviceComponent
    |> where(product_id: ^product_id, namespace: ^namespace, vendor: ^vendor, model: ^model)
    |> select([c], %{
      vendor_name: max(c.vendor_name),
      model_name: max(c.model_name),
      count: count(c.id),
      devices: count(c.device_id, :distinct),
      missing: filter(count(c.id), not (c.listed and c.reachable)),
      missing_devices: filter(count(c.device_id, :distinct), not (c.listed and c.reachable))
    })
    |> Repo.one()
    |> case do
      %{count: 0} ->
        nil

      summary ->
        summary
        |> Map.merge(%{namespace: namespace, vendor: vendor, model: model})
        |> Map.put(:working, summary.count - summary.missing)
    end
  end

  @doc """
  The names devices in `product` give each of `models`, keyed by `{namespace, vendor, model}`.

  For labelling a model as `DeviceComponent.model_label/1` does where only its
  identifiers are at hand. A model no device reports is left out.
  """
  @spec model_names(Product.t(), [map()]) :: %{
          {String.t(), String.t(), String.t()} => %{vendor_name: String.t() | nil, model_name: String.t() | nil}
        }
  def model_names(_product, []), do: %{}

  def model_names(%Product{id: product_id}, models) do
    wanted = Enum.uniq_by(models, &{&1.namespace, &1.vendor, &1.model})

    matches =
      Enum.reduce(wanted, dynamic(false), fn model, acc ->
        dynamic(
          [c],
          ^acc or (c.namespace == ^model.namespace and c.vendor == ^model.vendor and c.model == ^model.model)
        )
      end)

    DeviceComponent
    |> where(product_id: ^product_id)
    |> where(^matches)
    |> group_by([c], [c.namespace, c.vendor, c.model])
    |> select(
      [c],
      {{c.namespace, c.vendor, c.model}, %{vendor_name: max(c.vendor_name), model_name: max(c.model_name)}}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "Whether any device in `product` reports a component of `model`."
  @spec model_reported?(Product.t(), map()) :: boolean()
  def model_reported?(%Product{id: product_id}, %{namespace: namespace, vendor: vendor, model: model}) do
    DeviceComponent
    |> where(product_id: ^product_id, namespace: ^namespace, vendor: ^vendor, model: ^model)
    |> Repo.exists?()
  end

  @doc """
  What `model`'s components in `product` run: for each `versions` key any of
  them reports, its versions and how many report each, most common first.

  At most `max_models/0` versions in all, the most common, since a version
  is whatever a device sends.
  """
  @spec model_versions(Product.t(), map()) :: %{String.t() => [{String.t(), pos_integer()}]}
  def model_versions(%Product{id: product_id}, %{namespace: namespace, vendor: vendor, model: model}) do
    DeviceComponent
    |> where(product_id: ^product_id, namespace: ^namespace, vendor: ^vendor, model: ^model)
    |> join(:inner, [c], v in fragment("jsonb_each_text(?)", c.versions), on: true)
    |> group_by([_c, v], [v.key, v.value])
    |> select([_c, v], {v.key, v.value, count()})
    |> order_by([_c, v], desc: count(), asc: v.key, asc: v.value)
    |> limit(@max_models)
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &{elem(&1, 1), elem(&1, 2)})
  end

  @typedoc "How many of a container model's components run one image, as they report it."
  @type container_image :: %{
          image: String.t() | nil,
          image_digest: String.t() | nil,
          image_id: String.t() | nil,
          count: pos_integer()
        }

  @doc """
  What a container model's components in `product` run, by the three
  versions a container reports together (docs/containers.md), most common
  first.

  `image` is for a person, and `image_digest` and `image_id` are what a
  version added for the model is checked against. At most `max_models/0`
  of them, as `model_versions/2` keeps.
  """
  @spec container_images(Product.t(), map()) :: [container_image()]
  def container_images(%Product{id: product_id}, %{namespace: "container", vendor: vendor, model: model}) do
    images =
      DeviceComponent
      |> where(product_id: ^product_id, namespace: "container", vendor: ^vendor, model: ^model)
      |> select([c], %{
        image: fragment("?->>'image'", c.versions),
        image_digest: fragment("?->>'image_digest'", c.versions),
        image_id: fragment("?->>'image_id'", c.versions)
      })

    images
    |> subquery()
    |> group_by([i], [i.image, i.image_digest, i.image_id])
    |> select([i], %{image: i.image, image_digest: i.image_digest, image_id: i.image_id, count: count()})
    |> order_by([i], desc: count(), asc: i.image, asc: i.image_digest, asc: i.image_id)
    |> limit(@max_models)
    |> Repo.all()
  end

  # ------------------------------------------------------------------ effects

  # Tells an open device page to re-read the device's components:
  # `components:updated` when the set or a status may have changed, so the
  # Components tab's dot needs working out again, and `components:reported`
  # for readings, state and a snapshot that changed nothing, which never move
  # it. How an update is going is announced by `NervesHub.ComponentUpdates`.
  defp broadcast(device_id, event \\ "components:updated") do
    ExtensionsPubSub.broadcast_report(device_id, event, %{})
  end

  # Gated explicitly, as `NervesHub.Devices.Alarms` gates its history: a
  # deployment without analytics is a decision this code made.
  defp write_history(device_info, events) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      Enum.each(events, fn event ->
        Buffer.insert(
          DeviceComponentHistory,
          DeviceComponentHistory.changeset(
            Map.merge(event, %{
              org_id: device_info.org_id,
              product_id: device_info.product_id,
              device_id: device_info.device_id
            })
          )
        )
      end)
    end

    :ok
  end

  # `insert_all` doesn't cast, and a time with no fractional seconds raises
  # against a `:utc_datetime_usec` column instead of being padded.
  defp usec(%DateTime{microsecond: {microsecond, _precision}} = at), do: %{at | microsecond: {microsecond, 6}}
end
