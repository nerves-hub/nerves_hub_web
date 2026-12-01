defmodule NervesHub.Repo.Migrations.CopyUpdateHistoryFromClickhouse do
  @moduledoc """
  Copies the update outcomes ClickHouse kept from before
  `device_update_attempts` did, so the pages that read the update history
  show the year `device_update_history` holds rather than starting now.

  The table keeps every attempt from when
  `RenameInflightUpdatesToDeviceUpdateAttempts` ran, so only what ended before
  then is copied, and only as far back as `UPDATE_ATTEMPTS_DAYS_TO_KEEP`, since
  retention would delete anything older.

  It leaves out what nodes still on the previous release record during the
  rolling deploy. Those nodes delete a succeeded, expired or abandoned attempt
  through `inflight_updates` and write its outcome only to ClickHouse, after
  the point this copies until. Copying those would take a pass after the last
  old node stops, and a migration can't count on running then. A failed,
  ignored or rescheduled attempt stays on its row, without `ended_at` until
  the migration that drops the view sets it.

  There is nothing to copy when analytics is off, or on a new install, whose
  history is empty. A new install may not even have `device_update_history`
  yet: `mix ecto.migrate` and `Release.Tasks.migrate` run the ClickHouse
  migrations first, but the boot migrator (`DATABASE_AUTO_MIGRATOR`) runs
  PostgreSQL's first. With analytics on, a ClickHouse that can't be reached
  fails the migration rather than leave a gap nothing fills.

  It copies a day at a time, and each insert commits on its own rather than in
  one transaction. A copy's `uuid` is made from the row it copies, so a run
  that is cut short skips what it copied when it runs again.

  A device that has since been deleted is left out, and a deployment group or
  firmware that's gone is left empty, as the table's own rows are when theirs
  is deleted. A copy has no duration when ClickHouse didn't have one, and its
  outcome is already recorded.

  It reads and writes tables by name, through `NervesHub.AnalyticsRepo` and
  this migration's repo, and uses no other application module, so it keeps
  working as the code changes.
  """
  use Ecto.Migration

  import Ecto.Query

  alias NervesHub.AnalyticsRepo

  require Logger

  @disable_ddl_transaction true

  # `RenameInflightUpdatesToDeviceUpdateAttempts`, which made the table keep
  # ended attempts.
  @kept_since_version 20_261_201_110_143

  # `NervesHub.Devices.DeviceUpdateAttempt.outcomes/0`, written out so the
  # migration does not change with the code.
  @outcomes ~w(succeeded failed expired abandoned ignored rescheduled)

  # How close an outcome the table already had, from before it kept ended
  # attempts, must be to a ClickHouse row to be the same one. The release
  # before kept some outcomes on the row without deleting it, and
  # `RenameInflightUpdatesToDeviceUpdateAttempts` ended those at their last
  # update.
  @same_outcome_seconds 300

  @insert_batch_size 1000

  @timeout to_timeout(minute: 1)

  @utc_datetime "DateTime64(6, 'UTC')"

  # Every time here is UTC, and `mix ecto.migrate` doesn't start the
  # configured time zone database.
  @utc Calendar.UTCOnlyTimeZoneDatabase

  def up() do
    _ = run(repo())
    :ok
  end

  def down(), do: :ok

  @doc """
  Copies what ClickHouse kept from before `device_update_attempts` did, as far
  back as retention keeps attempts, and returns how many it copied.
  """
  @spec run(Ecto.Repo.t()) :: non_neg_integer()
  def run(repo) do
    with true <- Application.get_env(:nerves_hub, :analytics_enabled, false),
         %DateTime{} = before <- kept_since(repo) do
      since = DateTime.add(DateTime.utc_now(), -days_to_keep(), :day, @utc)
      copied = with_analytics_repo(fn -> copy(repo, since, before) end)

      Logger.info("Copied #{copied} update outcomes from ClickHouse's device_update_history")

      copied
    else
      _ -> 0
    end
  end

  @doc """
  Copies the outcomes ClickHouse holds from `since` until `before` into
  `device_update_attempts`, a day at a time, and returns how many it copied.
  """
  @spec copy(Ecto.Repo.t(), DateTime.t(), DateTime.t()) :: non_neg_integer()
  def copy(repo, %DateTime{} = since, %DateTime{} = before) do
    with true <- history_table?(),
         %DateTime{} = day <- first_day(since, before) do
      copy_days(repo, day, since, before, 0)
    else
      _ -> 0
    end
  end

  defp kept_since(repo) do
    from(m in "schema_migrations", where: m.version == ^@kept_since_version, select: m.inserted_at)
    |> repo.one()
    |> case do
      nil -> nil
      %NaiveDateTime{} = at -> DateTime.from_naive!(at, "Etc/UTC", @utc)
    end
  end

  defp days_to_keep(), do: Application.get_env(:nerves_hub, :update_attempts_days_to_keep, 365)

  # Neither the boot migrator nor `mix ecto.migrate` has the analytics repo
  # running while this repo's migrations run.
  defp with_analytics_repo(fun) do
    {:ok, _started} = AnalyticsRepo.__adapter__().ensure_all_started(AnalyticsRepo.config(), :temporary)

    case AnalyticsRepo.start_link(pool_size: 1) do
      {:ok, _pid} ->
        try do
          fun.()
        after
          AnalyticsRepo.stop()
        end

      {:error, {:already_started, _pid}} ->
        fun.()
    end
  end

  defp history_table?() do
    %{rows: [[exists]]} = AnalyticsRepo.query!("EXISTS TABLE device_update_history", [], timeout: @timeout)
    exists == 1
  end

  defp first_day(since, before) do
    %{rows: [[count, first]]} =
      AnalyticsRepo.query!(
        """
        SELECT count(), min(timestamp)
        FROM device_update_history
        WHERE timestamp >= {$0:#{@utc_datetime}} AND timestamp < {$1:#{@utc_datetime}}
        """,
        [since, before],
        timeout: @timeout
      )

    if count > 0, do: DateTime.new!(DateTime.to_date(first), ~T[00:00:00], "Etc/UTC", @utc)
  end

  defp copy_days(repo, day, since, before, copied) do
    if DateTime.before?(day, before) do
      next = DateTime.add(day, 1, :day, @utc)
      from = Enum.max([day, since], DateTime)
      until = Enum.min([next, before], DateTime)

      copy_days(repo, next, since, before, copied + copy_rows(repo, from, until))
    else
      copied
    end
  end

  defp copy_rows(repo, from, until) do
    %{rows: rows} =
      AnalyticsRepo.query!(
        """
        SELECT timestamp, product_id, device_id, deployment_id, status,
          source_firmware_uuid, target_firmware_uuid, reason, duration_seconds
        FROM device_update_history
        WHERE timestamp >= {$0:#{@utc_datetime}} AND timestamp < {$1:#{@utc_datetime}}
        ORDER BY timestamp
        """,
        [from, until],
        timeout: @timeout
      )

    rows =
      Enum.map(rows, fn [timestamp, product_id, device_id, deployment_id, status, source, target, reason, duration] ->
        %{
          timestamp: timestamp,
          product_id: product_id,
          device_id: device_id,
          deployment_id: deployment_id,
          status: status,
          source_firmware_uuid: source,
          target_firmware_uuid: target,
          reason: reason,
          duration_seconds: duration
        }
      end)

    if rows == [] do
      0
    else
      found = lookups(repo, rows, from, until)

      rows
      |> Enum.flat_map(&attempt(&1, found))
      |> skip_outcomes_already_kept(found.kept)
      |> Enum.chunk_every(@insert_batch_size)
      |> Enum.reduce(0, fn batch, inserted ->
        {count, _} =
          repo.insert_all("device_update_attempts", batch,
            on_conflict: :nothing,
            conflict_target: [:uuid],
            timeout: @timeout
          )

        inserted + count
      end)
    end
  end

  # Everything the rows name that PostgreSQL still has, in one query each.
  defp lookups(repo, rows, from, until) do
    device_ids = rows |> Enum.map(& &1.device_id) |> Enum.uniq()
    product_ids = rows |> Enum.map(& &1.product_id) |> Enum.uniq()
    deployment_ids = rows |> Enum.map(& &1.deployment_id) |> Enum.uniq()
    target_uuids = rows |> Enum.map(&uuid(&1.target_firmware_uuid)) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    %{
      devices:
        from(d in "devices", where: d.id in type(^device_ids, {:array, :integer}), select: {d.id, d.product_id})
        |> repo.all()
        |> Map.new(),
      products:
        from(p in "products", where: p.id in type(^product_ids, {:array, :integer}), select: p.id)
        |> repo.all()
        |> MapSet.new(),
      deployment_groups:
        from(g in "deployments", where: g.id in type(^deployment_ids, {:array, :integer}), select: g.id)
        |> repo.all()
        |> MapSet.new(),
      firmwares:
        from(f in "firmwares",
          where: f.uuid in type(^target_uuids, {:array, :string}),
          select: {{f.product_id, f.uuid}, f.id}
        )
        |> repo.all()
        |> Map.new(),
      kept: kept_outcomes(repo, device_ids, from, until)
    }
  end

  # The outcomes the table kept itself from before it kept ended attempts,
  # which `RenameInflightUpdatesToDeviceUpdateAttempts` ended. A copy has
  # `recorded_at`; these don't.
  defp kept_outcomes(repo, device_ids, from, until) do
    from(a in "device_update_attempts",
      where: a.device_id in type(^device_ids, {:array, :integer}),
      where: is_nil(a.recorded_at) and not is_nil(a.ended_at),
      where: a.ended_at >= ^naive(DateTime.add(from, -@same_outcome_seconds, :second, @utc)),
      where: a.ended_at < ^naive(DateTime.add(until, @same_outcome_seconds, :second, @utc)),
      select: {a.device_id, a.status, a.ended_at}
    )
    |> repo.all()
  end

  defp attempt(row, found) do
    with {:ok, device_product_id} <- Map.fetch(found.devices, row.device_id),
         true <- row.status in @outcomes do
      ended_at = naive(row.timestamp)
      product_id = if MapSet.member?(found.products, row.product_id), do: row.product_id, else: device_product_id
      target_uuid = uuid(row.target_firmware_uuid)
      source_uuid = uuid(row.source_firmware_uuid)

      [
        %{
          uuid: copy_uuid(row),
          device_id: row.device_id,
          product_id: product_id,
          deployment_id: if(MapSet.member?(found.deployment_groups, row.deployment_id), do: row.deployment_id),
          firmware_id: target_uuid && Map.get(found.firmwares, {row.product_id, target_uuid}),
          firmware_uuid: target_uuid && Ecto.UUID.dump!(target_uuid),
          source_firmware_uuid: source_uuid && Ecto.UUID.dump!(source_uuid),
          status: row.status,
          reason: if(row.reason != "", do: row.reason),
          priority_queue: false,
          ended_at: ended_at,
          recorded_at: ended_at,
          inserted_at: NaiveDateTime.add(ended_at, -row.duration_seconds),
          updated_at: ended_at
        }
      ]
    else
      _ -> []
    end
  end

  # Each outcome the table kept itself stands for one ClickHouse row of the
  # same device and status, near enough in time, which isn't copied.
  defp skip_outcomes_already_kept(attempts, []), do: attempts

  defp skip_outcomes_already_kept(attempts, kept) do
    {copies, _left} =
      Enum.flat_map_reduce(attempts, kept, fn attempt, kept ->
        case Enum.split_with(kept, &same_outcome?(&1, attempt)) do
          {[_match | others], rest} -> {[], others ++ rest}
          {[], _} -> {[attempt], kept}
        end
      end)

    copies
  end

  defp same_outcome?({device_id, status, ended_at}, attempt) do
    device_id == attempt.device_id and status == attempt.status and
      abs(NaiveDateTime.diff(ended_at, attempt.ended_at)) <= @same_outcome_seconds
  end

  # A UUIDv7 for the copy, from when the row ended, with the rest made from
  # the row itself, so copying it again gives the same one. Returned as the
  # 16 bytes PostgreSQL takes.
  defp copy_uuid(row) do
    ms = DateTime.to_unix(row.timestamp, :millisecond)

    <<a::12, b::62, _::bitstring>> =
      :crypto.hash(
        :sha256,
        "#{row.device_id}:#{DateTime.to_unix(row.timestamp, :microsecond)}:#{row.status}:#{row.target_firmware_uuid}"
      )

    <<ms::48, 7::4, a::12, 2::2, b::62>>
  end

  defp uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp naive(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_naive()
end
