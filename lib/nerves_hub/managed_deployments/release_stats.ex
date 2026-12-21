defmodule NervesHub.ManagedDeployments.ReleaseStats do
  @moduledoc """
  How a deployment group's releases went, for the group page's Stats tab.

  Each release is judged over its window: from when it was made until the next
  release replaced it, or until now for the newest. An update counts towards a
  release when the group sent it, it was moving the device to the release's
  firmware, and it ended inside the window.

  Two tables answer different questions:

    * `update_stats` has a row for each successful update, with what it
      downloaded and what a delta saved. It was kept before the history
      below, so every release has these numbers.
    * `device_update_attempts` has how every attempt ended and how long it
      took. It keeps a year, and began after some releases went out:
      `history_began/1` says from when, and `kept?/2` whether a release's
      numbers are whole.

  A duration runs from the update being sent to the device rejoining on the new
  firmware. Delta and full updates are told apart the way `update_stats` tells
  them apart: an update from a version that had a delta built is a delta
  update.
  """

  import Ecto.Query

  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.UpdateHistory
  alias NervesHub.Devices.UpdateStat
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.Firmwares.FirmwareDelta
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.ManagedDeployments.DeploymentWorkflowStep
  alias NervesHub.Repo

  @typedoc "A release and the time its numbers are counted over. `to` is nil for the newest release."
  @type window :: %{release: DeploymentRelease.t(), from: DateTime.t(), to: DateTime.t() | nil}

  @type downloads :: %{
          updated: non_neg_integer(),
          downloaded: non_neg_integer(),
          saved: non_neg_integer(),
          first_at: DateTime.t() | nil
        }

  @type outcomes :: %{
          succeeded: non_neg_integer(),
          failed: non_neg_integer(),
          rescheduled: non_neg_integer(),
          median: non_neg_integer() | nil
        }

  @typedoc """
  Where a duration falls in the Stats tab's chart: under 2 minutes, 2 to 4, 4 to
  6, 6 to 8, 8 to 10, 10 to 15, 15 to 30, and 30 or more.
  """
  @type duration_bucket :: 0..7

  @typedoc "The lower edge of a duration bucket, in seconds. Must list `[0 | @duration_edges]`."
  @type duration_bucket_start :: 0 | 120 | 240 | 360 | 480 | 600 | 900 | 1800

  @type detail :: %{
          attempts: %{succeeded: non_neg_integer(), failed: non_neg_integer(), rescheduled: non_neg_integer()},
          failed_devices: non_neg_integer(),
          recovered_devices: non_neg_integer(),
          total_duration: non_neg_integer() | nil,
          timeline: %{
            bucket_seconds: pos_integer(),
            buckets: [{non_neg_integer(), non_neg_integer(), non_neg_integer()}]
          },
          durations: %{
            median: non_neg_integer() | nil,
            p90: non_neg_integer() | nil,
            delta_median: non_neg_integer() | nil,
            full_median: non_neg_integer() | nil,
            buckets: %{duration_bucket() => %{delta: non_neg_integer(), full: non_neg_integer()}}
          },
          reasons: [
            %{status: UpdateHistory.failure_status(), reason: String.t() | nil, count: pos_integer()}
          ],
          sources: [
            %{
              uuid: String.t() | nil,
              succeeded: non_neg_integer(),
              failed: non_neg_integer(),
              median: non_neg_integer() | nil
            }
          ]
        }

  # The upper edge of each duration bucket but the last, in seconds.
  @duration_edges [120, 240, 360, 480, 600, 900, 1800]

  # Bucket sizes for the attempts chart, smallest first. The chart takes the
  # first that fits the release's window into @max_timeline_buckets.
  @timeline_bucket_seconds [
    3600,
    2 * 3600,
    3 * 3600,
    6 * 3600,
    12 * 3600,
    86_400,
    2 * 86_400,
    7 * 86_400,
    14 * 86_400,
    30 * 86_400
  ]
  @max_timeline_buckets 48

  # Allows for the success being written to `update_stats` a moment before its
  # history row, in the same transaction.
  @kept_slack_seconds 60

  @timeout to_timeout(second: 15)

  # Later than any attempt ends.
  @far_future ~N[9999-01-01 00:00:00]

  # Seconds from the update being sent to the attempt ending. An attempt the
  # server sent is a row from that moment, so `inserted_at` is when.
  defmacrop duration(attempt) do
    quote do
      fragment("EXTRACT(EPOCH FROM (? - ?))::integer", unquote(attempt).ended_at, unquote(attempt).inserted_at)
    end
  end

  @doc """
  Each release with its window, newest first.
  """
  @spec windows([DeploymentRelease.t()]) :: [window()]
  def windows([]), do: []

  def windows(releases) do
    oldest_first = Enum.sort_by(releases, & &1.number)
    starts = Enum.map(oldest_first, &utc(&1.inserted_at))

    oldest_first
    |> Enum.zip(starts)
    |> Enum.zip(tl(starts) ++ [nil])
    |> Enum.map(fn {{release, from}, to} -> %{release: release, from: from, to: to} end)
    |> Enum.reverse()
  end

  @doc """
  How many devices each release updated, and what they downloaded, keyed by
  release id. A release no device has taken yet is left out.

  `first_at` is when its first update ended, which `kept?/2` compares with when
  the history began.
  """
  @spec downloads_by_release(DeploymentGroup.t()) :: %{pos_integer() => downloads()}
  def downloads_by_release(%DeploymentGroup{id: id}) do
    windows =
      from(r in DeploymentRelease,
        join: f in assoc(r, :firmware),
        where: r.deployment_group_id == ^id,
        select: %{
          id: r.id,
          uuid: f.uuid,
          from: r.inserted_at,
          to: over(lead(r.inserted_at), order_by: [asc: r.number])
        }
      )

    from(s in UpdateStat,
      join: w in subquery(windows),
      on:
        s.target_firmware_uuid == fragment("?::uuid", w.uuid) and s.inserted_at >= w.from and
          (is_nil(w.to) or s.inserted_at < w.to),
      where: s.deployment_id == ^id,
      group_by: w.id,
      select:
        {w.id,
         %{
           updated: fragment("count(*)"),
           downloaded: type(coalesce(sum(s.update_bytes), 0), :integer),
           saved: type(coalesce(sum(s.saved_bytes), 0), :integer),
           first_at: min(s.inserted_at)
         }}
    )
    |> Repo.all()
    |> Map.new(fn {release_id, downloads} -> {release_id, %{downloads | first_at: utc(downloads.first_at)}} end)
  end

  @doc """
  What one release's successful updates downloaded, by the version each device
  came from and whether it took a delta.

  `source_uuid` is nil for a device that came from firmware NervesHub didn't
  know.
  """
  @spec downloads_by_source(DeploymentGroup.t(), window()) :: [
          %{
            source_uuid: String.t() | nil,
            delta?: boolean(),
            updated: pos_integer(),
            downloaded: non_neg_integer(),
            saved: non_neg_integer()
          }
        ]
  def downloads_by_source(%DeploymentGroup{id: id}, %{release: release} = window) do
    target_uuid = release_firmware_uuid(release)

    from(s in UpdateStat,
      where: s.deployment_id == ^id,
      where: s.target_firmware_uuid == ^target_uuid,
      where: s.inserted_at >= ^DateTime.to_naive(window.from),
      group_by: [s.type, s.source_firmware_uuid],
      select: %{
        source_uuid: s.source_firmware_uuid,
        delta?: s.type == "fwup_delta",
        updated: fragment("count(*)"),
        downloaded: type(coalesce(sum(s.update_bytes), 0), :integer),
        saved: type(coalesce(sum(s.saved_bytes), 0), :integer)
      }
    )
    |> naive_before(window.to)
    |> Repo.all()
  end

  defp naive_before(query, nil), do: query
  defp naive_before(query, to), do: where(query, [s], s.inserted_at < ^DateTime.to_naive(to))

  @doc """
  The deltas built for a release's firmware, keyed by the uuid of the firmware
  each starts from.
  """
  @spec deltas(DeploymentRelease.t()) :: %{String.t() => %{status: atom(), size: non_neg_integer()}}
  def deltas(%DeploymentRelease{firmware_id: firmware_id}) do
    from(fd in FirmwareDelta,
      join: f in assoc(fd, :source),
      where: fd.target_id == ^firmware_id,
      select: {f.uuid, %{status: fd.status, size: fd.size}}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  The versions of the given firmware uuids in the group's product, keyed by
  uuid. A uuid the product has no firmware for is left out.
  """
  @spec versions(DeploymentGroup.t(), [String.t()]) :: %{String.t() => String.t()}
  def versions(%DeploymentGroup{product_id: product_id}, uuids) do
    from(f in Firmware,
      where: f.product_id == ^product_id and f.uuid in ^uuids,
      select: {f.uuid, f.version}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  The workflow steps of a release that have started, in order, for marking on
  its attempts chart. `stopped?` is a step that stopped on failures.
  """
  @spec started_steps(DeploymentRelease.t()) :: [%{name: String.t(), started_at: DateTime.t(), stopped?: boolean()}]
  def started_steps(%DeploymentRelease{id: release_id}) do
    from(s in DeploymentWorkflowStep,
      where: s.deployment_release_id == ^release_id and not is_nil(s.started_at),
      order_by: s.number,
      select: %{name: s.name, started_at: s.started_at, status: s.status}
    )
    |> Repo.all()
    |> Enum.map(&%{name: &1.name, started_at: utc(&1.started_at), stopped?: &1.status == :error})
  end

  @doc """
  When the update history began for the group's product: when the first
  attempt it keeps ended, and the first success with a duration, since only
  a success's duration is counted. Both are nil for a product with no ended
  attempts.

  An attempt the `CopyUpdateHistoryFromClickhouse` migration copied without a
  duration doesn't count toward `durations`.
  """
  @spec history_began(DeploymentGroup.t()) :: %{outcomes: DateTime.t() | nil, durations: DateTime.t() | nil}
  def history_began(%DeploymentGroup{product_id: product_id}) do
    first = fn query ->
      from(a in query,
        where: a.product_id == ^product_id and not is_nil(a.ended_at),
        order_by: [asc: a.ended_at],
        limit: 1,
        select: a.ended_at
      )
      |> Repo.one(timeout: @timeout)
    end

    %{
      outcomes: first.(DeviceUpdateAttempt),
      durations: first.(from(a in DeviceUpdateAttempt, where: a.status == :succeeded and a.ended_at > a.inserted_at))
    }
  end

  @doc """
  Whether a release's history is whole: its first update ended after the
  history began. A release nothing has updated yet has nothing missing.
  """
  @spec kept?(DateTime.t() | nil, downloads() | nil) :: boolean()
  def kept?(_began, nil), do: true
  def kept?(_began, %{first_at: nil}), do: true
  def kept?(nil, _downloads), do: false

  def kept?(%DateTime{} = began, %{first_at: first_at}),
    do: DateTime.compare(first_at, DateTime.add(began, -@kept_slack_seconds)) != :lt

  @doc """
  How every release's attempts ended, keyed by release id, along with the
  median duration of all the group's timed updates.
  """
  @spec outcomes_by_release(DeploymentGroup.t(), [window()]) :: %{
          releases: %{pos_integer() => outcomes()},
          median: non_neg_integer() | nil
        }
  def outcomes_by_release(_deployment_group, []), do: %{releases: %{}, median: nil}

  def outcomes_by_release(%DeploymentGroup{} = deployment_group, windows) do
    oldest_first = Enum.reverse(windows)
    uuids = oldest_first |> Enum.map(&release_firmware_uuid(&1.release)) |> Enum.uniq()
    # The end of every window but the newest, which runs until now, and then
    # one past anything, so that `width_bucket` always has an edge to compare.
    ends = for(%{to: %DateTime{} = to} <- oldest_first, do: DateTime.to_naive(to)) ++ [@far_future]
    failures = DeviceUpdateAttempt.failures()

    base = history(deployment_group, uuids, hd(oldest_first).from, nil)

    # Which window each attempt ended in, 1-based from the oldest: one more
    # than the number of windows that had ended by then.
    windowed =
      from(a in base,
        select: %{
          window: fragment("width_bucket(?, ?) + 1", a.ended_at, type(^ends, {:array, :naive_datetime})),
          uuid: a.firmware_uuid,
          status: a.status,
          duration: duration(a)
        }
      )

    rows =
      from(w in subquery(windowed),
        group_by: [w.window, w.uuid],
        select: {
          w.window,
          w.uuid,
          filter(count(), w.status == :succeeded),
          filter(count(), w.status in ^failures),
          filter(count(), w.status == :rescheduled),
          fragment(
            "percentile_disc(0.5) WITHIN GROUP (ORDER BY ?) FILTER (WHERE ? = 'succeeded' AND ? > 0)",
            w.duration,
            w.status,
            w.duration
          )
        }
      )
      |> Repo.all(timeout: @timeout)

    %{releases: by_release(rows, oldest_first), median: overall_median(base)}
  end

  # A row whose firmware isn't its window's release's went to a release the
  # group had before or after, a required one, and isn't counted.
  defp by_release(rows, oldest_first) do
    by_window = oldest_first |> Enum.with_index(1) |> Map.new(fn {window, index} -> {index, window.release} end)

    for {index, uuid, succeeded, failed, rescheduled, median} <- rows,
        release = by_window[index],
        release && release_firmware_uuid(release) == uuid,
        into: %{} do
      {release.id, %{succeeded: succeeded, failed: failed, rescheduled: rescheduled, median: median}}
    end
  end

  defp overall_median(base) do
    from(a in base,
      where: a.status == :succeeded and duration(a) > 0,
      select: fragment("percentile_disc(0.5) WITHIN GROUP (ORDER BY ?)", duration(a))
    )
    |> Repo.one(timeout: @timeout)
  end

  @doc """
  The bucket size, in seconds, of the attempts chart for a window ending at `to`
  (or `now`, for the newest release).
  """
  @spec timeline_bucket_seconds(window(), DateTime.t()) :: pos_integer()
  def timeline_bucket_seconds(window, now) do
    span = DateTime.diff(window.to || now, window.from)

    Enum.find(@timeline_bucket_seconds, List.last(@timeline_bucket_seconds), &(span / &1 <= @max_timeline_buckets))
  end

  @doc """
  Everything the Stats tab shows of one release from the update history: how
  its attempts ended, over time and by the version devices came from, how long
  they took, and why they failed.

  `delta_sources` are the uuids of the versions devices took a delta from (see
  `downloads_by_source/2`), which split the durations into delta and full.
  """
  @spec release_detail(DeploymentGroup.t(), window(), [String.t()], DateTime.t()) :: detail()
  def release_detail(%DeploymentGroup{} = deployment_group, window, delta_sources, now \\ DateTime.utc_now()) do
    failures = DeviceUpdateAttempt.failures()
    base = history(deployment_group, [release_firmware_uuid(window.release)], window.from, window.to)

    stats = devices(base, failures)

    %{
      attempts: attempts(base, failures),
      timeline: timeline(base, failures, window, now),
      failed_devices: stats.failed_devices,
      recovered_devices: stats.recovered_devices,
      total_duration: stats.total_duration,
      durations: durations(base, delta_sources),
      reasons: reasons(base, failures),
      sources: sources(base, failures)
    }
  end

  # The group's attempts at `uuids` that ended from `from` until `to`. An
  # attempt that ended `:expired` or `:abandoned` is counted as soon as it
  # ends, though a late report may still reopen it, and is then counted as it
  # ends the second time.
  defp history(deployment_group, uuids, from, to) do
    query =
      from(a in DeviceUpdateAttempt,
        where: a.deployment_id == ^deployment_group.id,
        where: a.firmware_uuid in ^uuids,
        where: a.ended_at >= ^from
      )

    if to, do: where(query, [a], a.ended_at < ^to), else: query
  end

  defp attempts(base, failures) do
    counts =
      from(a in base, group_by: a.status, select: {a.status, count()})
      |> Repo.all(timeout: @timeout)
      |> Map.new()

    failed = Enum.sum(for status <- failures, do: Map.get(counts, status, 0))

    %{
      succeeded: Map.get(counts, :succeeded, 0),
      failed: failed,
      rescheduled: Map.get(counts, :rescheduled, 0)
    }
  end

  # Devices that failed at least once, and of those, how many went on to take
  # the firmware.
  defp devices(base, failures) do
    per_device =
      from(a in base,
        group_by: a.device_id,
        select: %{
          failed: filter(count(), a.status in ^failures),
          first_start: min(a.inserted_at),
          first_failure: filter(min(a.ended_at), a.status in ^failures),
          last_success: filter(max(a.ended_at), a.status == :succeeded),
          succeeded: filter(count(), a.status == :succeeded)
        }
      )

    {failed, recovered, first_start, last_success} =
      from(d in subquery(per_device),
        select: {
          filter(count(), d.failed > 0),
          filter(count(), d.failed > 0 and d.succeeded > 0 and d.last_success > d.first_failure),
          min(d.first_start),
          max(d.last_success)
        }
      )
      |> Repo.one(timeout: @timeout)

    %{
      failed_devices: failed,
      recovered_devices: recovered,
      total_duration: total_duration(utc(first_start), utc(last_success))
    }
  end

  defp total_duration(nil, _last_success), do: nil
  defp total_duration(_first_start, nil), do: nil

  defp total_duration(first_start, last_success) do
    seconds = DateTime.diff(last_success, first_start)
    if seconds > 0, do: seconds
  end

  defp timeline(base, failures, window, now) do
    bucket_seconds = timeline_bucket_seconds(window, now)

    bucketed =
      from(a in base,
        select: %{
          bucket:
            fragment(
              "floor(EXTRACT(EPOCH FROM (? - ?)) / ?)::integer",
              a.ended_at,
              type(^DateTime.to_naive(window.from), :naive_datetime),
              ^bucket_seconds
            ),
          status: a.status
        }
      )

    buckets =
      from(b in subquery(bucketed),
        group_by: b.bucket,
        order_by: b.bucket,
        select: {b.bucket, filter(count(), b.status == :succeeded), filter(count(), b.status in ^failures)}
      )
      |> Repo.all(timeout: @timeout)

    %{bucket_seconds: bucket_seconds, buckets: buckets}
  end

  defp durations(base, delta_sources) do
    # `width_bucket` counts the edges at or below the duration, which is the
    # bucket's index: 0 under the first, and one past the last edge for 30
    # minutes or more.
    timed =
      from(a in base,
        where: a.status == :succeeded and duration(a) > 0,
        select: %{
          duration: duration(a),
          bucket: fragment("width_bucket(?, ?)", duration(a), type(^@duration_edges, {:array, :integer})),
          delta: coalesce(a.source_firmware_uuid in ^delta_sources, false)
        }
      )

    buckets =
      from(t in subquery(timed), group_by: [t.bucket, t.delta], select: {t.bucket, t.delta, count()})
      |> Repo.all(timeout: @timeout)
      |> Enum.reduce(%{}, fn {bucket, delta?, count}, acc ->
        kind = if delta?, do: :delta, else: :full

        acc
        |> Map.put_new(bucket, %{delta: 0, full: 0})
        |> update_in([bucket, kind], &(&1 + count))
      end)

    {median, p90} =
      from(t in subquery(timed),
        select: {
          fragment("percentile_disc(0.5) WITHIN GROUP (ORDER BY ?)", t.duration),
          fragment("percentile_disc(0.9) WITHIN GROUP (ORDER BY ?)", t.duration)
        }
      )
      |> Repo.one(timeout: @timeout)

    by_kind =
      from(t in subquery(timed),
        group_by: t.delta,
        select: {t.delta, fragment("percentile_disc(0.5) WITHIN GROUP (ORDER BY ?)", t.duration)}
      )
      |> Repo.all(timeout: @timeout)
      |> Map.new()

    %{
      median: median,
      p90: p90,
      delta_median: by_kind[true],
      full_median: by_kind[false],
      buckets: buckets
    }
  end

  defp reasons(base, failures) do
    from(a in base,
      where: a.status in ^failures,
      group_by: [a.status, a.reason],
      order_by: [desc: count()],
      select: %{status: a.status, reason: a.reason, count: count()}
    )
    |> Repo.all(timeout: @timeout)
  end

  defp sources(base, failures) do
    from(a in base,
      group_by: a.source_firmware_uuid,
      select: %{
        uuid: a.source_firmware_uuid,
        succeeded: filter(count(), a.status == :succeeded),
        failed: filter(count(), a.status in ^failures),
        median:
          fragment(
            "percentile_disc(0.5) WITHIN GROUP (ORDER BY ?) FILTER (WHERE ? = 'succeeded' AND ? > 0)",
            duration(a),
            a.status,
            duration(a)
          )
      }
    )
    |> Repo.all(timeout: @timeout)
  end

  @doc """
  The lower edge of each duration bucket, in seconds.
  """
  @spec duration_bucket_starts() :: [duration_bucket_start(), ...]
  def duration_bucket_starts(), do: [0 | @duration_edges]

  defp release_firmware_uuid(%DeploymentRelease{firmware: %Firmware{uuid: uuid}}), do: uuid

  defp release_firmware_uuid(%DeploymentRelease{firmware_id: firmware_id}),
    do: Repo.one!(from(f in Firmware, where: f.id == ^firmware_id, select: f.uuid))

  defp utc(nil), do: nil
  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
  defp utc(%DateTime{} = at), do: at
end
