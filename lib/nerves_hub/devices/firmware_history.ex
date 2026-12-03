defmodule NervesHub.Devices.FirmwareHistory do
  @moduledoc """
  A device's firmware history as one timeline, newest first, for the device
  page's Firmware History tab: every update sent to the device, and the
  firmware it ran.

  An update attempt (`NervesHub.Devices.DeviceUpdateAttempt`) is placed at the
  time it was sent. The firmware a successful one installed
  (`NervesHub.Devices.DeviceFirmware`) is shown inside it rather than as an
  entry of its own: the install its `update_id` names, or, for an install
  recorded before installs were linked to attempts, the install the device
  reported next if it's the firmware the attempt sent. Any other install, such
  as the firmware a device first connected with or one it fell back to, is an
  entry of its own.

  Three or more unsuccessful attempts in a row at the same firmware are one
  entry, a run, so a device that failed a hundred times doesn't push its
  installs off the page. A reschedule stays inside a run without counting as
  a failure, as the penalty box doesn't count it either. Anything else ends a
  run: a success, an install, an update in progress, or an attempt at other
  firmware. `run_attempts/3` lists a run's attempts.

  Only the attempts made in the device's current product are on it: a device
  moved from another product, or another organization, doesn't bring that
  product's attempts with it. Its installs follow the device, as they always
  have.

  Attempts and installs are each read in one query of a few columns, so the
  timeline can be grouped and paged as a whole, and a run's reasons and chart
  are counted from that read. Only the page's entries are then read in full,
  and one deleted in between is left off the page.
  """

  import Ecto.Query

  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceFirmware
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.Repo

  # How many unsuccessful attempts in a row, rescheduled ones aside, make a
  # run. Two take less room as entries than a run's summary does.
  @run_failures 3

  @max_page_size 100

  # A run's chart has a bar a day, or for a run longer than this many days, a
  # bar for every few days.
  @max_bars 30

  @failures DeviceUpdateAttempt.failures()
  @unsuccessful [:rescheduled | @failures]

  # The order a run counts its outcomes and lists its reasons in.
  @outcome_order [:failed, :ignored, :expired, :abandoned, :rescheduled]

  @typedoc "A firmware, with its version if this product has it, or the device reported it."
  @type firmware() :: %{uuid: String.t(), version: String.t() | nil, available?: boolean()}

  @type deployment_group() :: %{id: pos_integer(), name: String.t()}

  @typedoc """
  Firmware the device reported running. `running?` is set on the newest
  install while the device still runs it, and `reverted_after` is how many
  seconds later the device fell back from it, if it did.
  """
  @type install() :: %{
          id: Ecto.UUID.t(),
          at: DateTime.t(),
          firmware: firmware(),
          validation: :validated | :not_validated | :unknown,
          revert_detected?: boolean(),
          running?: boolean(),
          reverted_after: non_neg_integer() | nil
        }

  @typedoc """
  One update attempt. `duration` is how many seconds it took from being sent,
  when it has ended and that's known. `picked_back_up?` is set on a success
  that was recorded as having gone quiet first.
  """
  @type attempt() :: %{
          kind: :attempt,
          key: String.t(),
          at: DateTime.t(),
          ended_at: DateTime.t() | nil,
          status: atom(),
          reason: String.t() | nil,
          progress: integer() | nil,
          target: firmware() | nil,
          source: firmware() | nil,
          deployment_group: deployment_group() | nil,
          duration: non_neg_integer() | nil,
          picked_back_up?: boolean(),
          install: install() | nil
        }

  @typedoc """
  Unsuccessful attempts in a row at the same firmware. `at` is when the last
  was sent and `first_at` the first. The firmware it came from and who sent
  it are the last attempt's. `counts` is how many ended each way, in the
  order they're shown, and `bars` the attempts sent each day (or each
  `days_per_bar` days), by outcome.
  """
  @type run() :: %{
          kind: :run,
          key: String.t(),
          at: DateTime.t(),
          first_at: DateTime.t(),
          target: firmware() | nil,
          source: firmware() | nil,
          deployment_group: deployment_group() | nil,
          failures: pos_integer(),
          attempts: pos_integer(),
          counts: [{atom(), pos_integer()}],
          reasons: [reason()],
          bars: bars(),
          range: range()
        }

  @typedoc "Attempts in a run that ended the same way, for the same reason."
  @type reason() :: %{status: atom(), reason: String.t() | nil, count: pos_integer(), last_at: DateTime.t()}

  @type bars() :: %{
          first_day: Date.t(),
          last_day: Date.t(),
          days_per_bar: pos_integer(),
          bars: [%{atom() => non_neg_integer()}]
        }

  @typedoc "Which of a device's attempts a run holds: those sent from its first to its last."
  @type range() :: %{
          device_id: pos_integer(),
          product_id: pos_integer(),
          from: {NaiveDateTime.t(), pos_integer()},
          to: {NaiveDateTime.t(), pos_integer()}
        }

  @typedoc "Firmware the device reported without an update that sent it. `first?` is the device's first."
  @type install_entry() :: %{kind: :install, key: String.t(), at: DateTime.t(), install: install(), first?: boolean()}

  @type entry() :: attempt() | run() | install_entry()

  @type pager() :: %{
          current_page: pos_integer(),
          page_size: pos_integer(),
          total_count: non_neg_integer(),
          total_pages: non_neg_integer()
        }

  @type run_attempt() :: %{
          id: pos_integer(),
          at: DateTime.t(),
          status: atom(),
          reason: String.t() | nil,
          duration: non_neg_integer() | nil
        }

  @doc """
  A page of `device`'s timeline, newest first, and how many pages there are.

  A run's chart is drawn in days of `time_zone`, an IANA zone name.
  """
  @spec page(Device.t(), pos_integer(), pos_integer(), String.t()) :: {[entry()], pager()}
  def page(%Device{} = device, page, page_size, time_zone) do
    page = max(page, 1)
    page_size = page_size |> max(1) |> min(@max_page_size)

    entries = timeline(device)
    total_count = length(entries)

    shown =
      entries
      |> Enum.drop((page - 1) * page_size)
      |> Enum.take(page_size)
      |> load(device, time_zone)

    {shown,
     %{
       current_page: page,
       page_size: page_size,
       total_count: total_count,
       total_pages: div(total_count + page_size - 1, page_size)
     }}
  end

  @doc """
  A run's attempts, newest first: the first `limit` of them, and how many there are.

  With `reason` (one of the run's `reasons`), only the attempts that ended that way.
  """
  @spec run_attempts(range(), reason() | nil, pos_integer()) :: {[run_attempt()], non_neg_integer()}
  def run_attempts(range, reason, limit) do
    query = range |> in_range() |> with_reason(reason)

    rows =
      from(a in query,
        order_by: [desc: a.inserted_at, desc: a.id],
        limit: ^limit,
        select: %{id: a.id, inserted_at: a.inserted_at, ended_at: a.ended_at, status: a.status, reason: a.reason}
      )
      |> Repo.all()
      |> Enum.map(fn row ->
        at = utc(row.inserted_at)
        %{id: row.id, at: at, status: row.status, reason: row.reason, duration: duration(at, row.ended_at)}
      end)

    {rows, Repo.aggregate(query, :count)}
  end

  # Selected by outcome rather than by `ended_at`, which a node on the previous
  # release doesn't set, so the list counts what the run's summary counts.
  defp in_range(%{device_id: device_id, product_id: product_id, from: {from_at, from_id}, to: {to_at, to_id}}) do
    from(a in DeviceUpdateAttempt,
      where: a.device_id == ^device_id and a.product_id == ^product_id and a.status in ^@unsuccessful,
      where: fragment("(?, ?) >= (?, ?)", a.inserted_at, a.id, type(^from_at, :naive_datetime), type(^from_id, :id)),
      where: fragment("(?, ?) <= (?, ?)", a.inserted_at, a.id, type(^to_at, :naive_datetime), type(^to_id, :id))
    )
  end

  defp with_reason(query, nil), do: query

  defp with_reason(query, %{status: status, reason: nil}),
    do: where(query, [a], a.status == ^status and is_nil(a.reason))

  defp with_reason(query, %{status: status, reason: reason}),
    do: where(query, [a], a.status == ^status and a.reason == ^reason)

  # The whole timeline, each entry only as far as grouping and paging need.
  defp timeline(device) do
    attempts =
      from(a in DeviceUpdateAttempt,
        where: a.device_id == ^device.id and a.product_id == ^device.product_id,
        select: %{
          id: a.id,
          uuid: a.uuid,
          status: a.status,
          reason: a.reason,
          firmware_uuid: a.firmware_uuid,
          inserted_at: a.inserted_at
        }
      )
      |> Repo.all()
      |> Enum.map(&Map.merge(&1, %{kind: :attempt, at: utc(&1.inserted_at)}))

    installs =
      from(d in DeviceFirmware,
        where: d.device_id == ^device.id,
        order_by: [desc: d.inserted_at, desc: d.id],
        select: %{
          id: d.id,
          at: d.inserted_at,
          update_id: d.update_id,
          uuid: fragment("?->>'uuid'", d.firmware_metadata),
          revert?: d.firmware_auto_revert_detected
        }
      )
      |> Repo.all()
      |> mark_installs(device)

    {nested, loose} = nest_installs(attempts, installs)

    first_install_id = installs |> List.last() |> then(&(&1 && &1.id))

    attempts
    |> Enum.map(&Map.put(&1, :install, Map.get(nested, &1.id)))
    |> Enum.concat(Enum.map(loose, &Map.put(&1, :first?, &1.id == first_install_id)))
    |> Enum.sort_by(&{DateTime.to_unix(&1.at, :microsecond), &1.kind == :attempt, &1.id}, :desc)
    |> Enum.chunk_by(&chunk_key/1)
    |> Enum.flat_map(&group/1)
  end

  # Which install the device runs now, and which it fell back from and when.
  # `installs` is newest first.
  defp mark_installs(installs, device) do
    running_uuid = device.firmware_metadata && device.firmware_metadata.uuid

    newer = [nil | installs]

    installs
    |> Enum.zip(newer)
    |> Enum.with_index()
    |> Enum.map(fn {{install, newer}, index} ->
      Map.merge(install, %{
        kind: :install,
        running?: index == 0 and install.uuid == running_uuid,
        reverted_after: if(newer && newer.revert?, do: DateTime.diff(newer.at, install.at))
      })
    end)
  end

  # The install each successful attempt led to, by attempt ID, and the
  # installs left over. An install recorded before installs named their
  # attempt goes with a success only if it's the next thing in the device's
  # history and the firmware the attempt sent.
  defp nest_installs(attempts, installs) do
    linked = installs |> Enum.filter(& &1.update_id) |> Map.new(&{&1.update_id, &1})

    nested =
      for attempt <- attempts, install = Map.get(linked, attempt.uuid), into: %{} do
        {attempt.id, install}
      end

    nested_ids = MapSet.new(Map.values(nested), & &1.id)
    unlinked = Enum.reject(installs, &MapSet.member?(nested_ids, &1.id))

    nested =
      attempts
      |> Enum.concat(unlinked)
      |> Enum.sort_by(&{DateTime.to_unix(&1.at, :microsecond), &1.kind == :attempt}, :asc)
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.reduce(nested, fn
        [%{kind: :attempt, status: :succeeded} = attempt, %{update_id: nil} = install], nested ->
          if attempt.firmware_uuid == install.uuid and not Map.has_key?(nested, attempt.id),
            do: Map.put(nested, attempt.id, install),
            else: nested

        _pair, nested ->
          nested
      end)

    nested_ids = MapSet.new(Map.values(nested), & &1.id)

    {nested, Enum.reject(installs, &MapSet.member?(nested_ids, &1.id))}
  end

  # Unsuccessful attempts in a row at the same firmware share a key, and
  # everything else has its own.
  defp chunk_key(%{kind: :attempt, status: status, firmware_uuid: uuid}) when status in @unsuccessful,
    do: {:unsuccessful, uuid}

  defp chunk_key(%{kind: kind, id: id}), do: {kind, id}

  defp group([%{kind: :attempt, status: status} | _] = attempts) when status in @unsuccessful do
    if Enum.count(attempts, &(&1.status in @failures)) >= @run_failures,
      do: [%{kind: :run, attempts: attempts}],
      else: attempts
  end

  defp group(entries), do: entries

  # Reads the page's entries in full.
  defp load(entries, device, time_zone) do
    attempt_ids =
      Enum.flat_map(entries, fn
        %{kind: :attempt, id: id} -> [id]
        %{kind: :run, attempts: [last | _]} -> [last.id]
        _install -> []
      end)

    attempts =
      from(a in DeviceUpdateAttempt,
        where: a.id in ^attempt_ids,
        select:
          {a.id,
           map(a, [
             :status,
             :reason,
             :progress,
             :firmware_uuid,
             :source_firmware_uuid,
             :deployment_id,
             :ended_at,
             :recorded_at
           ])}
      )
      |> Repo.all()
      |> Map.new()

    installs =
      entries
      |> Enum.flat_map(fn
        %{kind: :attempt, install: nil} -> []
        %{kind: :attempt, install: install} -> [install]
        %{kind: :install} = install -> [install]
        _run -> []
      end)
      |> load_installs()

    firmwares =
      attempts
      |> Map.values()
      |> Enum.flat_map(&[&1.firmware_uuid, &1.source_firmware_uuid])
      |> Enum.concat(Enum.flat_map(entries, &run_target/1))
      |> firmwares(device, installs)

    groups = attempts |> Map.values() |> Enum.map(& &1.deployment_id) |> deployment_groups(device)

    entries
    |> Enum.filter(&still_there?(&1, attempts, installs))
    |> Enum.map(fn
      %{kind: :attempt} = entry ->
        attempt_entry(entry, Map.fetch!(attempts, entry.id), firmwares, groups, installs)

      %{kind: :run} = entry ->
        run_entry(entry, Map.fetch!(attempts, hd(entry.attempts).id), firmwares, groups, device, time_zone)

      %{kind: :install} = entry ->
        %{
          kind: :install,
          key: "install-#{entry.id}",
          at: entry.at,
          install: install(Map.fetch!(installs, entry.id), firmwares),
          first?: entry.first?
        }
    end)
  end

  defp run_target(%{kind: :run, attempts: [last | _]}), do: [last.firmware_uuid]
  defp run_target(_entry), do: []

  # Whether an entry's row is still there to read in full. An attempt can be
  # deleted between the timeline's read and this one: once it has been kept
  # long enough, or, for a placeholder with no firmware, when a report ends it.
  defp still_there?(%{kind: :attempt, id: id}, attempts, _installs), do: Map.has_key?(attempts, id)
  defp still_there?(%{kind: :run, attempts: [last | _]}, attempts, _installs), do: Map.has_key?(attempts, last.id)
  defp still_there?(%{kind: :install, id: id}, _attempts, installs), do: Map.has_key?(installs, id)

  defp load_installs(skeletons) do
    ids = Enum.map(skeletons, & &1.id)
    marks = Map.new(skeletons, &{&1.id, &1})

    from(d in DeviceFirmware, where: d.id in ^ids)
    |> Repo.all()
    |> Map.new(&{&1.id, {&1, Map.fetch!(marks, &1.id)}})
  end

  defp attempt_entry(entry, attempt, firmwares, groups, installs) do
    ended_at = attempt.ended_at

    %{
      kind: :attempt,
      key: "attempt-#{entry.id}",
      at: entry.at,
      ended_at: ended_at,
      status: attempt.status,
      reason: attempt.reason,
      progress: attempt.progress,
      target: firmware(attempt.firmware_uuid, firmwares),
      source: firmware(attempt.source_firmware_uuid, firmwares),
      deployment_group: Map.get(groups, attempt.deployment_id),
      duration: duration(entry.at, ended_at),
      picked_back_up?:
        attempt.status == :succeeded and not is_nil(attempt.recorded_at) and not is_nil(ended_at) and
          DateTime.before?(attempt.recorded_at, ended_at),
      install: entry.install && install(Map.get(installs, entry.install.id), firmwares)
    }
  end

  defp run_entry(%{attempts: [last | _] = attempts}, attempt, firmwares, groups, device, time_zone) do
    first = List.last(attempts)
    statuses = Enum.frequencies_by(attempts, & &1.status)

    %{
      kind: :run,
      # Keyed by its first attempt, which stays the same as new failures join
      # it, so a run left open on the page stays open.
      key: "run-#{first.id}",
      at: last.at,
      first_at: first.at,
      target: firmware(last.firmware_uuid, firmwares),
      source: firmware(attempt.source_firmware_uuid, firmwares),
      deployment_group: Map.get(groups, attempt.deployment_id),
      failures: statuses |> Map.take(@failures) |> Map.values() |> Enum.sum(),
      attempts: length(attempts),
      counts: for(status <- @outcome_order, count = Map.get(statuses, status), do: {status, count}),
      reasons: reasons(attempts),
      bars: bars(attempts, time_zone),
      range: %{
        device_id: device.id,
        product_id: device.product_id,
        from: {first.inserted_at, first.id},
        to: {last.inserted_at, last.id}
      }
    }
  end

  # How a run's attempts, newest first, ended, by reason.
  defp reasons(attempts) do
    attempts
    |> Enum.group_by(&{&1.status, &1.reason})
    |> Enum.map(fn {{status, reason}, [newest | _] = group} ->
      %{status: status, reason: reason, count: length(group), last_at: newest.at}
    end)
    |> Enum.sort_by(&{Enum.find_index(@outcome_order, fn status -> status == &1.status end), -&1.count})
  end

  # A run's chart, in days of `time_zone`, from its attempts, newest first.
  defp bars([last | _] = attempts, time_zone) do
    day = fn attempt -> attempt.at |> DateTime.shift_zone!(time_zone) |> DateTime.to_date() end

    first_day = attempts |> List.last() |> day.()
    last_day = day.(last)
    days = Date.diff(last_day, first_day) + 1
    days_per_bar = div(days + @max_bars - 1, @max_bars)

    counts =
      Enum.frequencies_by(attempts, fn attempt ->
        {div(Date.diff(day.(attempt), first_day), days_per_bar), attempt.status}
      end)

    %{
      first_day: first_day,
      last_day: last_day,
      days_per_bar: days_per_bar,
      bars:
        for index <- 0..(div(days + days_per_bar - 1, days_per_bar) - 1) do
          Map.new(@outcome_order, &{&1, Map.get(counts, {index, &1}, 0)})
        end
    }
  end

  defp install(nil, _firmwares), do: nil

  defp install({%DeviceFirmware{} = row, mark}, firmwares) do
    uuid = row.firmware_metadata.uuid

    %{
      id: row.id,
      at: row.inserted_at,
      firmware: firmwares |> Map.get(uuid, %{uuid: uuid, version: row.firmware_metadata.version, available?: false}),
      validation: row.firmware_validation_status,
      revert_detected?: row.firmware_auto_revert_detected,
      running?: mark.running?,
      reverted_after: mark.reverted_after
    }
  end

  defp firmwares(uuids, device, installs) do
    reported =
      installs
      |> Map.values()
      |> Map.new(fn {row, _mark} ->
        {row.firmware_metadata.uuid,
         %{uuid: row.firmware_metadata.uuid, version: row.firmware_metadata.version, available?: false}}
      end)

    uuids =
      uuids
      |> Enum.concat(Map.keys(reported))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    from(f in Firmware,
      where: f.product_id == ^device.product_id and f.uuid in ^uuids,
      select: {f.uuid, %{uuid: f.uuid, version: f.version, available?: is_nil(f.deleted_at)}}
    )
    |> Repo.all()
    |> Map.new()
    |> then(&Map.merge(reported, &1))
  end

  defp firmware(nil, _firmwares), do: nil
  defp firmware(uuid, firmwares), do: Map.get(firmwares, uuid, %{uuid: uuid, version: nil, available?: false})

  defp deployment_groups(ids, device) do
    ids = ids |> Enum.reject(&is_nil/1) |> Enum.uniq()

    from(g in DeploymentGroup,
      where: g.product_id == ^device.product_id and g.id in ^ids,
      select: {g.id, %{id: g.id, name: g.name}}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  defp duration(_at, nil), do: nil

  defp duration(at, ended_at) do
    case DateTime.diff(ended_at, at) do
      seconds when seconds > 0 -> seconds
      _ -> nil
    end
  end
end
