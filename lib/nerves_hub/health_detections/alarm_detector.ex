defmodule NervesHub.HealthDetections.AlarmDetector do
  @moduledoc """
  Keeps an `:alarm` detection for each alarm a device raises, from its first
  raise until the alarm has stayed clear.

  `NervesHub.Devices.Alarms` records each raise and clear here (`record/4`)
  in the transaction that changes `device_alarms`, after locking the
  device's health row (`Status.lock_all/1`), and works out the device's
  status in that transaction too. With its product's `AlarmSettings`:

    * a raise opens a detection, suspected, or confirmed already when the
      alarm was raised `confirm_minutes` ago (0 confirms it at once);
    * a raise while one is open carries it on, and its third raise confirms
      it;
    * a clear leaves it open, still counting;
    * `NervesHub.Workers.CheckAlarms` checks every minute (`check/1`),
      confirming a suspected one whose alarm has stayed raised for
      `confirm_minutes`, and ending `:recovered` one whose alarm has stayed
      clear for `clear_minutes`. A raise that comes after that, before the
      check has run, ends it first and opens a new one.

  Times are the device's own where it gave a believable one
  (`NervesHub.Extensions.Alarms`), never later than now, and no raise or
  clear is earlier than the one before it on the same row. One the check
  confirms or ends is stamped when it was due, not when the check ran.

  A dismissed one keeps its alarm quiet on that device: its raises and
  clears go on the dismissed row, and nothing new opens for it until the
  alarm has stayed clear for `clear_minutes`, when the check clears it
  (`cleared_at`).

  A device that's offline keeps the alarms it had raised, so their
  detections stay open and counting until it's back and sends its alarms.

  An alarm its product ignores (`AlarmSettings.ignored?/2`) opens nothing.
  A raise or clear of one that has a detection open ends it `:switched_off`,
  and one dismissed is cleared. So does the minute check, for the ones a
  save ignored meanwhile or a node on an earlier release opened during a
  deploy. Saving the settings ends the open ones of a name it ignores
  (`HealthDetections.save_alarms/3`), and once a name is no longer ignored,
  `open_raised/2` opens one for each device with it raised.
  """

  import Ecto.Query

  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceAlarm
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.AlarmSettings
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.Status
  alias NervesHub.ProductNotifications
  alias NervesHub.Products.Product
  alias NervesHub.RateLimit.Alarms, as: RateLimit
  alias NervesHub.Repo

  require Logger

  @detector "alarm"
  @version "1"

  # The raises and clears a detection keeps, the latest ones.
  @kept_edges 200

  # Devices settled in one transaction by the minute check.
  @devices_per_transaction 500

  # The limits `max_names_per_device/0` and `max_episodes_per_day/0` take
  # unless the instance sets its own.
  @default_max_names_per_device 10
  @default_max_episodes_per_day 48

  # A device past its names is told to its product at most once a minute:
  # one that invents names raises a new one with every message.
  @notify_tokens_per_sec 1
  @notify_max_capacity 60
  @notify_token_cost 60

  @typedoc "The device whose alarms changed."
  @type device() :: %{
          required(:device_id) => pos_integer(),
          required(:product_id) => pos_integer(),
          required(:org_id) => pos_integer(),
          optional(atom()) => any()
        }

  @typedoc "An alarm raised: its name, what the device said about it, and when."
  @type raise() :: {String.t(), String.t() | nil, DateTime.t()}

  @typedoc "An alarm cleared: its name and when."
  @type clear() :: {String.t(), DateTime.t()}

  @type counts() :: %{
          confirmed: non_neg_integer(),
          ended: non_neg_integer(),
          cleared: non_neg_integer(),
          gone: non_neg_integer(),
          ignored: non_neg_integer()
        }

  @doc "The detector's name, as its detections store it."
  @spec detector() :: String.t()
  def detector(), do: @detector

  @doc """
  The most alarm names a device holds: open, dismissed and not cleared yet,
  or made in the last day. A name its product ignores isn't held.

  Each new name opens a detection, so a device sending ever new names would
  otherwise add rows without end. A raise of a new name past this opens no
  detection, logs a warning and tells the device's product
  (`notify_refused/2`), though the alarm is still kept in `device_alarms`.
  10 unless `ALARM_DETECTIONS_MAX_NAMES_PER_DEVICE` sets it.
  """
  @spec max_names_per_device() :: pos_integer()
  def max_names_per_device() do
    :nerves_hub
    |> Application.get_env(:alarm_detections, [])
    |> Keyword.get(:max_names_per_device, @default_max_names_per_device)
  end

  @doc """
  The most episodes one alarm name opens on a device in a day.

  An alarm that keeps coming back would otherwise add a row each time it
  does. Past this, a raise carries its latest episode on. 48, an alarm
  coming back every half hour, unless `ALARM_DETECTIONS_MAX_EPISODES_PER_DAY`
  sets it.
  """
  @spec max_episodes_per_day() :: pos_integer()
  def max_episodes_per_day() do
    :nerves_hub
    |> Application.get_env(:alarm_detections, [])
    |> Keyword.get(:max_episodes_per_day, @default_max_episodes_per_day)
  end

  ## Raises and clears

  @doc """
  Records that `device` raised the alarms in `raised` and cleared those in
  `cleared`, as of `now`, on its alarm detections.

  Runs in the transaction that changed the device's alarms, after
  `Status.lock_all/1` locked its health row. The caller works out the
  device's status afterwards (`Status.update/1`). Returns the names of the
  alarms raised that opened no detection, since the device holds
  `max_names_per_device/0` names, for the caller to pass to
  `notify_refused/2` once the transaction has committed.
  """
  @spec record(device(), [raise()], [clear()], DateTime.t()) :: {:ok, [String.t()]}
  def record(_device, [], [], _now), do: {:ok, []}

  def record(device, raised, cleared, %DateTime{} = now) when is_list(raised) and is_list(cleared) do
    now = DateTime.truncate(now, :second)
    settings = settings(device.product_id)
    {open, quiet} = [device.device_id] |> read() |> split()
    ignored? = &AlarmSettings.ignored?(settings, &1)
    {ignored_raised, raised} = Enum.split_with(raised, fn {name, _description, _at} -> ignored?.(name) end)
    {ignored_cleared, cleared} = Enum.split_with(cleared, fn {name, _at} -> ignored?.(name) end)

    ignored_names =
      Enum.uniq(
        for({name, _description, _at} <- ignored_raised, do: name) ++ for({name, _at} <- ignored_cleared, do: name)
      )

    writes =
      Enum.flat_map(ignored_names, &on_ignored(&1, open, quiet, now)) ++
        Enum.flat_map(raised, fn {name, description, at} ->
          on_raise(device, name, description, clamp(at, now), open, quiet, settings, now)
        end) ++
        Enum.flat_map(cleared, fn {name, at} -> on_clear(name, clamp(at, now), open, quiet, settings) end)

    {writes, refused} = within_cap(writes, device, settings, now)
    :ok = write(writes, now)
    {:ok, refused}
  end

  @doc """
  Tells `device`'s product that the alarms in `refused` opened no detection
  because the device holds `max_names_per_device/0` names
  (`ProductNotifications.create_alarm_names_limit_notification!/4`), naming
  the first of them. For after the transaction that refused them has
  committed. At most once a minute for a device in a product, and not at
  all for an empty list.
  """
  @spec notify_refused(device(), [String.t()]) :: :ok
  def notify_refused(_device, []), do: :ok

  def notify_refused(device, [alarm | _rest]) do
    with {:allow, _count} <-
           RateLimit.hit(
             "alarm_names_limit_#{device.product_id}_#{device.device_id}",
             @notify_tokens_per_sec,
             @notify_max_capacity,
             @notify_token_cost
           ),
         identifier when is_binary(identifier) <- identifier(device) do
      _notification =
        ProductNotifications.create_alarm_names_limit_notification!(
          device.product_id,
          identifier,
          alarm,
          max_names_per_device()
        )

      :ok
    else
      _denied_or_gone -> :ok
    end
  end

  # A `DeviceInfo` from the device's connection carries its identifier.
  defp identifier(%{device_identifier: identifier}) when is_binary(identifier), do: identifier
  defp identifier(%{identifier: identifier}) when is_binary(identifier), do: identifier

  defp identifier(%{device_id: device_id}),
    do: Repo.one(from(d in Device, where: d.id == ^device_id, select: d.identifier))

  # A raise or clear of an alarm its product ignores ends the detection it
  # has open, or clears the dismissed one, and opens nothing.
  defp on_ignored(name, open, quiet, now) do
    case {Map.get(open, name), Map.get(quiet, name)} do
      {%Detection{} = detection, _quiet} -> [{:ignore, detection, now}]
      {nil, %Detection{} = detection} -> [{:clear, detection, now}]
      {nil, nil} -> []
    end
  end

  defp on_raise(device, name, description, at, open, quiet, settings, now) do
    case {Map.get(open, name), Map.get(quiet, name)} do
      {%Detection{} = detection, _quiet} ->
        if not Detection.raised?(detection) and not DateTime.after?(ends_at(detection, settings), at) do
          [
            {:end, detection, ends_at(detection, settings)},
            {:insert, new_row(device, name, description, at, settings, now)}
          ]
        else
          [{:update, detection, raise_changes(detection, description, later(at, detection.latest_at), settings, now)}]
        end

      {nil, %Detection{} = detection} ->
        if not Detection.raised?(detection) and not DateTime.after?(ends_at(detection, settings), at) do
          [
            {:clear, detection, ends_at(detection, settings)},
            {:insert, new_row(device, name, description, at, settings, now)}
          ]
        else
          at = later(at, detection.latest_at)
          [{:quiet, detection, %{latest_at: at, metadata: edge(detection.metadata, at, :raised, description)}}]
        end

      {nil, nil} ->
        [{:insert, new_row(device, name, description, at, settings, now)}]
    end
  end

  # The writes, within what the device has room for, and the names refused.
  # A raise of a name the device doesn't hold, once it holds
  # `max_names_per_device/0`, opens nothing and is refused, though its alarm
  # is still kept in `device_alarms`. A raise of a name that has opened
  # `max_episodes_per_day/0` in the last day carries its latest episode on
  # instead of opening another, reopening it if it ended recovered, so an
  # alarm that keeps coming back stays one detection. Only an episode in the
  # device's product carries on: one a move left behind stays there, and the
  # raise opens one here. A move opens one for each alarm whatever its count
  # (`episodes?` false).
  defp within_cap(writes, device, settings, now, episodes? \\ true) do
    case for({:insert, row} <- writes, do: row) do
      [] ->
        {writes, []}

      rows ->
        context = %{
          device_id: device.device_id,
          product_id: device.product_id,
          settings: settings,
          now: now,
          episodes?: episodes?,
          max_names: max_names_per_device(),
          max_episodes: max_episodes_per_day()
        }

        cap(writes, rows, held(device.device_id, settings, now), context)
    end
  end

  defp cap(writes, rows, held, %{device_id: device_id, product_id: product_id} = context) do
    # The names out of episodes: an open one ending now carries on, or else
    # the latest, if it's in this product.
    full =
      for row <- rows, context.episodes?, Map.get(held, row.key, 0) >= context.max_episodes, uniq: true, do: row.key

    ending =
      for {:end, %Detection{product_id: ^product_id} = detection, _at} <- writes,
          detection.key in full,
          into: %{},
          do: {detection.key, detection}

    latest =
      device_id
      |> latest_episodes(Enum.reject(full, &Map.has_key?(ending, &1)))
      |> Map.filter(fn {_name, detection} -> detection.product_id == product_id end)

    context = Map.merge(context, %{ending: ending, latest: latest})

    {kept, _held, refused} =
      Enum.reduce(writes, {[], held, []}, fn
        {:end, %Detection{key: key}, _at} = write, acc ->
          if Map.has_key?(ending, key), do: acc, else: keep(acc, write)

        {:insert, row} = write, acc ->
          place(write, row, acc, context)

        write, acc ->
          keep(acc, write)
      end)

    refused = Enum.reverse(refused)

    if refused != [] do
      Logger.warning(
        "device #{device_id} holds #{context.max_names} alarm names open or made in the last day; " <>
          "not opening #{length(refused)} more"
      )
    end

    {Enum.reverse(kept), refused}
  end

  # Where a new episode of `row`'s name goes: nowhere, onto the open one
  # ending or onto the latest, or into a row of its own.
  defp place(write, row, {kept, held, refused} = acc, %{ending: ending, latest: latest} = context) do
    cond do
      not Map.has_key?(held, row.key) and map_size(held) >= context.max_names ->
        {kept, held, [row.key | refused]}

      Map.has_key?(ending, row.key) ->
        keep(acc, {:update, ending[row.key], carry_on(ending[row.key], row, context)})

      match?(%Detection{end_reason: :recovered}, latest[row.key]) ->
        changes = Map.merge(carry_on(latest[row.key], row, context), %{ended_at: nil, end_reason: nil})
        keep(acc, {:reopen, latest[row.key], changes})

      true ->
        {[write | kept], Map.update(held, row.key, 1, &(&1 + 1)), refused}
    end
  end

  defp keep({kept, held, refused}, write), do: {[write | kept], held, refused}

  # The raise the device sent for `row`'s name, carrying `detection` on.
  defp carry_on(detection, row, %{settings: settings, now: now}),
    do: raise_changes(detection, row.metadata["description"], later(row.latest_at, detection.latest_at), settings, now)

  # The names `device_id` holds, each with how many episodes it opened in
  # the last day: open, dismissed and not cleared yet, or made in the last
  # day. Made, by the server's clock: a device can say it raised an alarm
  # days ago. A name its product ignores now isn't held, though it opened
  # episodes before it was ignored.
  defp held(device_id, settings, now) do
    since = now |> DateTime.add(-1, :day) |> DateTime.to_naive()

    Detection
    |> where([f], f.device_id == ^device_id and f.kind == :alarm and f.detector == @detector)
    |> where(
      [f],
      is_nil(f.ended_at) or (f.end_reason == :dismissed and is_nil(f.cleared_at)) or f.inserted_at > ^since
    )
    |> group_by([f], f.key)
    |> select([f], {f.key, filter(count(f.id), f.inserted_at > ^since)})
    |> Repo.all()
    |> Map.new()
    |> Map.reject(fn {name, _count} -> AlarmSettings.ignored?(settings, name) end)
  end

  # Each name's latest episode.
  defp latest_episodes(_device_id, []), do: %{}

  defp latest_episodes(device_id, names) do
    Detection
    |> where([f], f.device_id == ^device_id and f.kind == :alarm and f.detector == @detector and f.key in ^names)
    |> distinct([f], f.key)
    |> order_by([f], asc: f.key, desc: f.id)
    |> Repo.all()
    |> Map.new(&{&1.key, &1})
  end

  defp on_clear(name, at, open, quiet, settings) do
    case {Map.get(open, name), Map.get(quiet, name)} do
      {%Detection{} = detection, _quiet} ->
        [{:update, detection, clear_changes(detection, later(at, detection.latest_at), settings)}]

      {nil, %Detection{} = detection} ->
        [{:quiet, detection, clear_changes(detection, later(at, detection.latest_at), settings)}]

      {nil, nil} ->
        []
    end
  end

  # A clear marks it clear as of `at`. An open one still suspected that had
  # stayed raised its `confirm_minutes` by then is confirmed first, as of
  # when it was due: the minute check may not have reached it yet.
  defp clear_changes(%Detection{} = detection, at, settings) do
    changes = %{latest_at: at, metadata: edge(detection.metadata, at, :cleared, nil)}
    confirms_at = confirms_at(detection.last_outside_at, settings)

    if is_nil(detection.ended_at) and detection.stage == :suspected and Detection.raised?(detection) and
         due?(confirms_at, at),
       do: Map.merge(changes, %{stage: :confirmed, confirmed_at: confirms_at}),
       else: changes
  end

  # A raise carries the episode on, and confirms it at its third raise or
  # once it was raised `confirm_minutes` ago.
  defp raise_changes(detection, description, at, settings, now) do
    raises = round(detection.latest || 0) + 1

    changes = %{
      latest: raises / 1,
      latest_at: at,
      last_outside_at: at,
      metadata: edge(detection.metadata, at, :raised, description)
    }

    cond do
      detection.stage == :confirmed ->
        changes

      raises >= 3 ->
        Map.merge(changes, %{stage: :confirmed, confirmed_at: at})

      due?(confirms_at(at, settings), now) ->
        Map.merge(changes, %{stage: :confirmed, confirmed_at: confirms_at(at, settings)})

      true ->
        changes
    end
  end

  defp new_row(device, name, description, at, settings, now) do
    naive_now = DateTime.to_naive(now)
    confirmed? = due?(confirms_at(at, settings), now)

    %{
      org_id: device.org_id,
      product_id: device.product_id,
      device_id: device.device_id,
      kind: :alarm,
      key: name,
      direction: :up,
      detector: @detector,
      detector_version: @version,
      stage: if(confirmed?, do: :confirmed, else: :suspected),
      started_at: at,
      detected_at: at,
      confirmed_at: if(confirmed?, do: confirms_at(at, settings)),
      latest: 1.0,
      latest_at: at,
      last_outside_at: at,
      metadata: edge(%{}, at, :raised, description),
      inserted_at: naive_now,
      updated_at: naive_now
    }
  end

  # The metadata with one more raise or clear, the latest `@kept_edges`
  # kept. A raise keeps what the device said about it.
  defp edge(metadata, at, edge, description) do
    edges = Enum.take((metadata["edges"] || []) ++ [[DateTime.to_unix(at), Atom.to_string(edge)]], -@kept_edges)
    metadata = Map.merge(metadata, %{"edges" => edges, "raised" => edge == :raised})
    if edge == :raised, do: Map.put(metadata, "description", description), else: metadata
  end

  ## The minute check

  @doc """
  Confirms the suspected alarm detections whose alarm has stayed raised for
  their product's `confirm_minutes`, ends `:recovered` the open ones whose
  alarm has stayed clear for `clear_minutes`, and clears the dismissed ones
  whose alarm has stayed clear that long, as of `now`.

  One whose name its product ignores is ended `:switched_off`, or cleared
  if dismissed, as of `now` (`ignored`): a save ignored it after it opened,
  or a node on an earlier release, which doesn't know ignoring, opened it.

  A detection whose alarm is raised but no longer in `device_alarms` is
  marked clear as of `now` (`gone`), so it ends like any other: a node on an
  earlier release, during a rolling deploy, clears alarms without telling
  their detections.

  Reads what could be due without a lock, then settles the devices that
  are, a few hundred at a time, each in a transaction that locks their
  health rows first (`Status.lock_all/1`) and reads their detections again,
  as a raise or clear arriving meanwhile would have changed them. Works out
  their status again in that transaction, announced once it commits.
  """
  @spec check(DateTime.t()) :: {:ok, counts()}
  def check(%DateTime{} = now \\ DateTime.utc_now()) do
    now = DateTime.truncate(now, :second)

    counts =
      candidates()
      |> read()
      |> due(now)
      |> Enum.concat(gone())
      |> Enum.concat(ignored())
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.chunk_every(@devices_per_transaction)
      |> Enum.reduce(%{confirmed: 0, ended: 0, cleared: 0, gone: 0, ignored: 0}, fn device_ids, counts ->
        {:ok, settled} = device_ids |> settle(now) |> Status.announced()
        Map.merge(counts, settled, fn _key, a, b -> a + b end)
      end)

    {:ok, counts}
  end

  # The devices with an alarm detection that could be due: open and
  # suspected, open with its alarm clear, or dismissed and not cleared.
  defp candidates() do
    open =
      from(f in Detection,
        where: f.kind == :alarm and f.detector == @detector and is_nil(f.ended_at),
        where: f.stage == :suspected or fragment("(?->>'raised')::boolean IS NOT TRUE", f.metadata),
        select: f.device_id
      )

    quiet =
      from(f in Detection,
        where: f.kind == :alarm and f.detector == @detector,
        where: f.end_reason == :dismissed and is_nil(f.cleared_at),
        select: f.device_id
      )

    open |> union(^quiet) |> Repo.all()
  end

  # The devices with a detection whose alarm is raised but no longer in
  # `device_alarms`.
  defp gone() do
    from(f in Detection,
      as: :detection,
      where: f.kind == :alarm and f.detector == @detector,
      where: is_nil(f.ended_at) or (f.end_reason == :dismissed and is_nil(f.cleared_at)),
      where: fragment("(?->>'raised')::boolean IS TRUE", f.metadata),
      where:
        not exists(
          from(a in DeviceAlarm,
            where: a.device_id == parent_as(:detection).device_id and a.alarm == parent_as(:detection).key,
            select: 1
          )
        ),
      distinct: true,
      select: f.device_id
    )
    |> Repo.all()
  end

  # The devices with an alarm detection open or dismissed whose name its
  # product ignores. Reads the names open in each product first, which are
  # few, then the devices with the ignored ones.
  defp ignored() do
    names = changeable() |> distinct(true) |> select([f], {f.product_id, f.key}) |> Repo.all()
    settings = names |> Enum.map(&elem(&1, 0)) |> products_settings()

    names
    |> Enum.filter(fn {product_id, name} -> AlarmSettings.ignored?(settings_for(settings, product_id), name) end)
    |> devices_with()
  end

  # The devices with an alarm detection open or dismissed for one of `names`,
  # each `{product_id, name}`.
  defp devices_with([]), do: []

  defp devices_with(names) do
    {product_ids, names} = Enum.unzip(names)

    changeable()
    |> join(
      :inner,
      [f],
      i in fragment("SELECT * FROM unnest(?::bigint[], ?::text[]) AS i(product_id, key)", ^product_ids, ^names),
      on: i.product_id == f.product_id and i.key == f.key
    )
    |> distinct(true)
    |> select([f], f.device_id)
    |> Repo.all()
  end

  # Every alarm detection that can still change: open, or dismissed and not
  # cleared yet.
  defp changeable() do
    from(f in Detection,
      where: f.kind == :alarm and f.detector == @detector,
      where: is_nil(f.ended_at) or (f.end_reason == :dismissed and is_nil(f.cleared_at))
    )
  end

  # The devices with something due, from their detections.
  defp due(detections, now) do
    settings = detections |> Enum.map(& &1.product_id) |> products_settings()

    detections
    |> Enum.filter(&(settle_one(&1, settings_for(settings, &1.product_id), now) != nil))
    |> Enum.map(& &1.device_id)
  end

  defp settle(device_ids, now) do
    Repo.transact(fn ->
      :ok = Status.lock_all(device_ids)
      detections = read(device_ids)
      settings = detections |> Enum.map(& &1.product_id) |> products_settings()
      stored = stored(device_ids)

      {ignored, detections} =
        Enum.split_with(detections, &AlarmSettings.ignored?(settings_for(settings, &1.product_id), &1.key))

      {gone, rest} =
        Enum.split_with(detections, &(Detection.raised?(&1) and not MapSet.member?(stored, {&1.device_id, &1.key})))

      settled =
        rest
        |> Enum.map(&settle_one(&1, settings_for(settings, &1.product_id), now))
        |> Enum.reject(&is_nil/1)

      writes = Enum.map(gone, &cleared_now(&1, settings_for(settings, &1.product_id), now)) ++ settled
      :ok = write(Enum.map(ignored, &ignored_now(&1, now)) ++ writes, now)

      counts = %{
        confirmed: Enum.count(writes, &match?({:update, _detection, %{stage: :confirmed}}, &1)),
        ended: Enum.count(writes, &match?({:end, _detection, _at}, &1)),
        cleared: Enum.count(writes, &match?({:clear, _detection, _at}, &1)),
        gone: length(gone),
        ignored: length(ignored)
      }

      changed =
        Enum.uniq(
          for({event, detection, _} <- writes, event in [:update, :end], do: detection.device_id) ++
            for(%Detection{ended_at: nil} = detection <- ignored, do: detection.device_id)
        )

      {:ok, {counts, Status.update(changed)}}
    end)
  end

  # A detection whose name its product ignores: ended now if open, cleared
  # now if dismissed.
  defp ignored_now(%Detection{ended_at: nil} = detection, now), do: {:ignore, detection, now}
  defp ignored_now(%Detection{} = detection, now), do: {:clear, detection, now}

  # The alarms `device_ids` have raised, as {device_id, name}.
  defp stored(device_ids) do
    DeviceAlarm
    |> where([a], a.device_id in ^device_ids)
    |> select([a], {a.device_id, a.alarm})
    |> Repo.all()
    |> MapSet.new()
  end

  # A detection whose alarm has gone without a clear: cleared now.
  defp cleared_now(%Detection{} = detection, settings, now) do
    changes = clear_changes(detection, later(now, detection.latest_at), settings)
    if is_nil(detection.ended_at), do: {:update, detection, changes}, else: {:quiet, detection, changes}
  end

  # What's due for one detection as of `now`, or nil.
  defp settle_one(%Detection{ended_at: nil} = detection, settings, now) do
    raised? = Detection.raised?(detection)

    cond do
      raised? and detection.stage == :suspected and due?(confirms_at(detection.last_outside_at, settings), now) ->
        {:update, detection, %{stage: :confirmed, confirmed_at: confirms_at(detection.last_outside_at, settings)}}

      not raised? and due?(ends_at(detection, settings), now) ->
        {:end, detection, ends_at(detection, settings)}

      true ->
        nil
    end
  end

  defp settle_one(%Detection{} = detection, settings, now) do
    if not Detection.raised?(detection) and due?(ends_at(detection, settings), now),
      do: {:clear, detection, ends_at(detection, settings)}
  end

  ## Ignoring

  @doc """
  Ends `:switched_off` the open alarm detections in `product` whose name
  `settings` ignore, and clears the dismissed ones, as of `now`.

  In the transaction that saved `settings` (`HealthDetections.save_alarms/3`),
  under its lock on the product. Locks the health rows of the devices it
  ends one on before it does, and returns those devices, for the caller to
  work their status out again (`Status.update/1`).
  """
  @spec end_ignored(Product.t(), AlarmSettings.t(), DateTime.t()) :: [pos_integer()]
  def end_ignored(%Product{id: product_id}, %AlarmSettings{} = settings, %DateTime{} = now) do
    now = DateTime.truncate(now, :second)
    naive_now = DateTime.to_naive(now)
    in_product = where(Detection, [f], f.product_id == ^product_id and f.kind == :alarm and f.detector == @detector)

    names =
      in_product
      |> where([f], is_nil(f.ended_at) or (f.end_reason == :dismissed and is_nil(f.cleared_at)))
      |> distinct(true)
      |> select([f], f.key)
      |> Repo.all()
      |> Enum.filter(&AlarmSettings.ignored?(settings, &1))

    if names == [] do
      []
    else
      open = where(in_product, [f], f.key in ^names and is_nil(f.ended_at))
      :ok = open |> select([f], f.device_id) |> Repo.all() |> Status.lock_all()

      {_count, device_ids} =
        open
        |> select([f], f.device_id)
        |> Repo.update_all(set: [ended_at: now, end_reason: :switched_off, updated_at: naive_now])

      {_count, _cleared} =
        in_product
        |> where([f], f.key in ^names and f.end_reason == :dismissed and is_nil(f.cleared_at))
        |> Repo.update_all(set: [cleared_at: now, updated_at: naive_now])

      Enum.uniq(device_ids)
    end
  end

  @doc """
  Opens an alarm detection for each alarm a device in `product_id` has
  raised that has none open or dismissed, unless the product ignores it, as
  of when it was raised: one raised longer ago than `confirm_minutes` opens
  confirmed. Within `max_names_per_device/0` and `max_episodes_per_day/0`,
  as a raise is.

  For once a save stops ignoring a name (`Workers.OpenAlarmDetections`), so
  each device with it raised counts it again. Settles the devices
  `@devices_per_transaction` at a time, each batch in a transaction that
  locks their health rows first and reads again, announces what changed
  once it commits, and tells the product about the names a device had no
  room for (`notify_refused/2`). Returns how many it opened.
  """
  @spec open_raised(pos_integer(), DateTime.t()) :: {:ok, non_neg_integer()}
  def open_raised(product_id, %DateTime{} = now \\ DateTime.utc_now()) do
    now = DateTime.truncate(now, :second)

    case Repo.get(Product, product_id) do
      %Product{deleted_at: nil} = product ->
        settings = HealthDetections.alarm_settings(product)

        opened =
          product_id
          |> unkept(settings)
          |> Enum.chunk_every(@devices_per_transaction)
          |> Enum.reduce(0, fn device_ids, opened ->
            {:ok, {count, refused}} = device_ids |> open_unkept(product, settings, now) |> Status.announced()
            Enum.each(refused, fn {device, names} -> notify_refused(device, names) end)
            opened + count
          end)

        {:ok, opened}

      _deleted_or_gone ->
        {:ok, 0}
    end
  end

  # The devices in `product_id` with an alarm raised that has no detection
  # open or dismissed and that `settings` don't ignore, in order.
  defp unkept(product_id, settings) do
    from(a in DeviceAlarm,
      as: :alarm,
      join: d in Device,
      on: d.id == a.device_id and is_nil(d.deleted_at),
      where: a.product_id == ^product_id,
      where: not exists(kept_query()),
      select: {a.device_id, a.alarm}
    )
    |> Repo.all()
    |> Enum.reject(fn {_device_id, name} -> AlarmSettings.ignored?(settings, name) end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # A detection open or dismissed for the alarm in `:alarm`.
  defp kept_query() do
    from(f in Detection,
      where: f.device_id == parent_as(:alarm).device_id and f.key == parent_as(:alarm).alarm,
      where: f.kind == :alarm and f.detector == @detector,
      where: is_nil(f.ended_at) or (f.end_reason == :dismissed and is_nil(f.cleared_at)),
      select: 1
    )
  end

  # Opens what `device_ids` lack, reading their alarms and detections again
  # under their health rows' locks. Gives how many it opened and the names
  # each device had no room for, beside the status changes.
  defp open_unkept(device_ids, %Product{id: product_id}, settings, now) do
    Repo.transact(fn ->
      :ok = Status.lock_all(device_ids)

      devices =
        from(d in Device,
          where: d.id in ^device_ids and d.product_id == ^product_id and is_nil(d.deleted_at),
          order_by: d.id,
          select: %{device_id: d.id, product_id: d.product_id, org_id: d.org_id, identifier: d.identifier}
        )
        |> Repo.all()

      kept = device_ids |> read() |> MapSet.new(&{&1.device_id, &1.key})

      alarms =
        DeviceAlarm
        |> where([a], a.device_id in ^device_ids)
        |> order_by([a], asc: a.raised_at, asc: a.alarm)
        |> select([a], {a.device_id, a.alarm, a.description, a.raised_at})
        |> Repo.all()
        |> Enum.group_by(&elem(&1, 0))

      {opened, refused, changed} =
        Enum.reduce(devices, {0, [], []}, fn device, {opened, refused, changed} ->
          inserts =
            for {_device_id, name, description, raised_at} <- Map.get(alarms, device.device_id, []),
                not MapSet.member?(kept, {device.device_id, name}),
                not AlarmSettings.ignored?(settings, name),
                do: {:insert, new_row(device, name, description, clamp(raised_at, now), settings, now)}

          {writes, names} = within_cap(inserts, device, settings, now)
          :ok = write(writes, now)

          {
            opened + length(writes),
            if(names == [], do: refused, else: [{device, names} | refused]),
            if(writes == [], do: changed, else: [device.device_id | changed])
          }
        end)

      {:ok, {{opened, Enum.reverse(refused)}, Status.update(changed)}}
    end)
  end

  ## Moves

  @doc """
  Opens an alarm detection in `product` for each alarm `device` has raised
  that `product` doesn't ignore, as if raised `now`, and clears the
  dismissed ones it had, once its move
  there has ended its open ones (`HealthDetections.end_for_move/2`). In the
  move's transaction. Returns the names that opened none, as `record/4`
  does.
  """
  @spec reopen_for_move(device(), Product.t(), DateTime.t()) :: {:ok, [String.t()]}
  def reopen_for_move(device, %Product{} = product, %DateTime{} = now) do
    now = DateTime.truncate(now, :second)
    settings = HealthDetections.alarm_settings(product)
    device = %{device | product_id: product.id, org_id: product.org_id}

    {_count, _cleared} =
      Detection
      |> where([f], f.device_id == ^device.device_id and f.kind == :alarm and f.detector == @detector)
      |> where([f], f.end_reason == :dismissed and is_nil(f.cleared_at))
      |> Repo.update_all(set: [cleared_at: now, updated_at: DateTime.to_naive(now)])

    DeviceAlarm
    |> where([a], a.device_id == ^device.device_id)
    |> order_by([a], asc: a.raised_at, asc: a.alarm)
    |> select([a], {a.alarm, a.description})
    |> Repo.all()
    |> Enum.reject(fn {name, _description} -> AlarmSettings.ignored?(settings, name) end)
    |> Enum.map(fn {name, description} -> {:insert, new_row(device, name, description, now, settings, now)} end)
    |> within_cap(device, settings, now, false)
    |> then(fn {writes, refused} ->
      :ok = write(writes, now)
      {:ok, refused}
    end)
  end

  ## Reading and writing

  # The alarm detections of `device_ids` that can still change: open, or
  # dismissed and not cleared yet.
  defp read([]), do: []

  defp read(device_ids) do
    Detection
    |> where([f], f.device_id in ^device_ids and f.kind == :alarm and f.detector == @detector)
    |> where([f], is_nil(f.ended_at) or (f.end_reason == :dismissed and is_nil(f.cleared_at)))
    |> order_by([f], asc: f.id)
    |> Repo.all()
  end

  # Open by name, and dismissed by name, the latest where there's more than
  # one.
  defp split(detections) do
    {open, quiet} = Enum.split_with(detections, &is_nil(&1.ended_at))
    {Map.new(open, &{&1.key, &1}), Map.new(quiet, &{&1.key, &1})}
  end

  defp settings(product_id) do
    case Repo.get(Product, product_id) do
      %Product{} = product -> HealthDetections.alarm_settings(product)
      nil -> %AlarmSettings{}
    end
  end

  # Each product's settings, by id.
  defp products_settings(product_ids) do
    Product
    |> where([p], p.id in ^Enum.uniq(product_ids))
    |> Repo.all()
    |> Map.new(&{&1.id, HealthDetections.alarm_settings(&1)})
  end

  defp settings_for(settings, product_id), do: Map.get(settings, product_id, %AlarmSettings{})

  # Ends before opens, so a new episode can open beside the one it follows.
  # An update or an end touches a detection still open, a reopen one that
  # ended recovered, and a change to a dismissed one only while it's quiet.
  defp write(writes, now) do
    naive_now = DateTime.to_naive(now)
    {inserts, changes} = Enum.split_with(writes, &match?({:insert, _row}, &1))

    {ends, others} =
      Enum.split_with(changes, &match?({event, _detection, _} when event in [:end, :ignore, :reopen], &1))

    Enum.each(ends, &write_one(&1, naive_now))
    :ok = insert(for {:insert, row} <- inserts, do: row)
    Enum.each(others, &write_one(&1, naive_now))
  end

  defp insert([]), do: :ok

  defp insert(rows) do
    {_count, _rows} =
      Repo.insert_all(Detection, rows,
        on_conflict: :nothing,
        conflict_target: {:unsafe_fragment, "(device_id, key, detector) WHERE ended_at IS NULL"}
      )

    :ok
  end

  defp write_one({:end, detection, at}, naive_now),
    do: set(open_row(detection.id), [ended_at: at, end_reason: :recovered], naive_now)

  defp write_one({:ignore, detection, at}, naive_now),
    do: set(open_row(detection.id), [ended_at: at, end_reason: :switched_off], naive_now)

  defp write_one({:reopen, detection, changes}, naive_now), do: set(recovered_row(detection.id), changes, naive_now)

  defp write_one({:update, detection, changes}, naive_now), do: set(open_row(detection.id), changes, naive_now)
  defp write_one({:quiet, detection, changes}, naive_now), do: set(quiet_row(detection.id), changes, naive_now)
  defp write_one({:clear, detection, at}, naive_now), do: set(quiet_row(detection.id), [cleared_at: at], naive_now)

  defp set(query, changes, naive_now) do
    {_count, _rows} = Repo.update_all(query, set: Enum.to_list(changes) ++ [updated_at: naive_now])
  end

  defp open_row(id), do: where(Detection, [f], f.id == ^id and is_nil(f.ended_at))
  defp recovered_row(id), do: where(Detection, [f], f.id == ^id and f.end_reason == :recovered)

  defp quiet_row(id) do
    where(Detection, [f], f.id == ^id and f.end_reason == :dismissed and is_nil(f.cleared_at))
  end

  ## Times

  defp confirms_at(raised_at, %AlarmSettings{confirm_minutes: minutes}), do: DateTime.add(raised_at, minutes, :minute)

  defp ends_at(%Detection{latest_at: cleared_at}, %AlarmSettings{clear_minutes: minutes}),
    do: DateTime.add(cleared_at, minutes, :minute)

  defp due?(at, now), do: not DateTime.after?(at, now)

  defp clamp(at, now), do: at |> DateTime.truncate(:second) |> earlier(now)

  defp earlier(a, b), do: if(DateTime.after?(a, b), do: b, else: a)
  defp later(a, nil), do: a
  defp later(a, b), do: if(DateTime.before?(a, b), do: b, else: a)
end
