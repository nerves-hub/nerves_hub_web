defmodule NervesHub.Devices.UpdateHistoryBackfill do
  @moduledoc """
  Fills in the update history that `device_update_attempts` doesn't have, so
  the pages that read it (`NervesHub.Devices.UpdateHistory`) show the year
  ClickHouse kept rather than starting the day the table did.

  Two gaps, both left by the deploy that moved the history to PostgreSQL:

    * Attempts that ended before the table began keeping them, when the
      migration that renamed `inflight_updates` ran. Their outcomes are only
      in ClickHouse's `device_update_history`, and `copy_from_clickhouse/2`
      copies them over as ended attempts.
    * Attempts a node on an earlier release made, through the
      `inflight_updates` view, which has no `product_id`.
      `fill_products/0` gives them their device's product.

  Run by `NervesHub.Workers.BackfillUpdateAttempts`, once every node runs this
  release. Both can be run again: a copy's `uuid` is made from the row it
  copies, so a row copied before is skipped.
  """

  import Ecto.Query

  alias NervesHub.AnalyticsRepo
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.Devices.DeviceUpdateHistory
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  # The migration that made `device_update_attempts` keep ended attempts.
  @kept_since_version 20_261_201_110_143

  @insert_batch_size 1000

  # How close an outcome the table already had, from before it kept ended
  # attempts, must be to a ClickHouse row to be the same one. The previous
  # release wrote some outcomes onto the row without deleting it, and the
  # migration ended those at their last update.
  @same_outcome_seconds 300

  @timeout to_timeout(minute: 1)

  @doc """
  Gives every attempt without a product its device's.

  Returns how many it changed.
  """
  @spec fill_products() :: non_neg_integer()
  def fill_products() do
    {count, _} =
      from(a in DeviceUpdateAttempt,
        join: d in Device,
        on: d.id == a.device_id,
        where: is_nil(a.product_id),
        update: [set: [product_id: d.product_id]]
      )
      |> Repo.update_all([], timeout: @timeout)

    count
  end

  @doc """
  When `device_update_attempts` began keeping ended attempts, or nil if it
  hasn't.
  """
  @spec kept_since() :: DateTime.t() | nil
  def kept_since() do
    from(m in "schema_migrations", where: m.version == ^@kept_since_version, select: m.inserted_at)
    |> Repo.one()
    |> case do
      nil -> nil
      %NaiveDateTime{} = at -> DateTime.from_naive!(at, "Etc/UTC")
    end
  end

  @doc """
  Copies the outcomes ClickHouse holds from `since` until `before` into
  `device_update_attempts`, a day at a time, and returns how many it copied.

  A row for a device that has since been deleted is left out, and a
  deployment group or firmware that's gone is left empty, as the table's own
  rows are when theirs is deleted. A copy has no duration when ClickHouse
  didn't have one, and its outcome is already recorded.
  """
  @spec copy_from_clickhouse(DateTime.t(), DateTime.t()) :: non_neg_integer()
  def copy_from_clickhouse(%DateTime{} = since, %DateTime{} = before) do
    case first_day(since, before) do
      nil -> 0
      day -> copy_days(day, since, before, 0)
    end
  end

  defp first_day(since, before) do
    from(h in DeviceUpdateHistory,
      where: h.timestamp >= ^since and h.timestamp < ^before,
      select: fragment("min(?)", h.timestamp)
    )
    |> AnalyticsRepo.one(timeout: @timeout)
    |> case do
      # `min` of nothing is the epoch rather than NULL in ClickHouse.
      %DateTime{} = first ->
        if DateTime.compare(first, since) != :lt, do: DateTime.new!(DateTime.to_date(first), ~T[00:00:00])

      nil ->
        nil
    end
  end

  defp copy_days(day, since, before, copied) do
    if DateTime.before?(day, before) do
      next = DateTime.add(day, 1, :day)
      from = Enum.max([day, since], DateTime)
      until = Enum.min([next, before], DateTime)

      copy_days(next, since, before, copied + copy_rows(from, until))
    else
      copied
    end
  end

  defp copy_rows(from, until) do
    rows =
      from(h in DeviceUpdateHistory,
        where: h.timestamp >= ^from and h.timestamp < ^until,
        order_by: [asc: h.timestamp],
        select: %{
          timestamp: h.timestamp,
          product_id: h.product_id,
          device_id: h.device_id,
          deployment_id: h.deployment_id,
          status: h.status,
          source_firmware_uuid: h.source_firmware_uuid,
          target_firmware_uuid: h.target_firmware_uuid,
          reason: h.reason,
          duration_seconds: h.duration_seconds
        }
      )
      |> AnalyticsRepo.all(timeout: @timeout)

    if rows == [] do
      0
    else
      found = lookups(rows, from, until)

      rows
      |> Enum.flat_map(&attempt(&1, found))
      |> skip_outcomes_already_kept(found.kept)
      |> Enum.chunk_every(@insert_batch_size)
      |> insert_batches(0)
    end
  end

  # The guard is for dialyzer: `insert_all/3`'s count is untyped, so without
  # it the sum widens to `number()` and the spec's `non_neg_integer()` fails.
  defp insert_batches([], inserted) when is_integer(inserted) and inserted >= 0, do: inserted

  defp insert_batches([batch | rest], inserted) do
    {count, _} =
      Repo.insert_all(DeviceUpdateAttempt, batch,
        on_conflict: :nothing,
        conflict_target: :uuid,
        timeout: @timeout
      )

    insert_batches(rest, inserted + count)
  end

  # Everything the rows name that PostgreSQL still has, in one query each.
  defp lookups(rows, from, until) do
    device_ids = rows |> Enum.map(& &1.device_id) |> Enum.uniq()
    target_uuids = rows |> Enum.map(& &1.target_firmware_uuid) |> Enum.filter(&valid_uuid?/1) |> Enum.uniq()

    %{
      devices: Repo.all(from(d in Device, where: d.id in ^device_ids, select: {d.id, d.product_id})) |> Map.new(),
      products:
        Repo.all(from(p in Product, where: p.id in ^Enum.uniq(Enum.map(rows, & &1.product_id)), select: p.id))
        |> MapSet.new(),
      deployment_groups:
        Repo.all(
          from(g in DeploymentGroup, where: g.id in ^Enum.uniq(Enum.map(rows, & &1.deployment_id)), select: g.id)
        )
        |> MapSet.new(),
      firmwares:
        Repo.all(from(f in Firmware, where: f.uuid in ^target_uuids, select: {{f.product_id, f.uuid}, f.id}))
        |> Map.new(),
      kept: kept_outcomes(device_ids, from, until)
    }
  end

  # The outcomes the table kept itself from before it kept ended attempts,
  # which the migration ended. A copy has `recorded_at`; these don't.
  defp kept_outcomes(device_ids, from, until) do
    from(a in DeviceUpdateAttempt,
      where: a.device_id in ^device_ids,
      where: is_nil(a.recorded_at) and not is_nil(a.ended_at),
      where: a.ended_at >= ^DateTime.add(from, -@same_outcome_seconds),
      where: a.ended_at < ^DateTime.add(until, @same_outcome_seconds),
      select: {a.device_id, a.status, a.ended_at}
    )
    |> Repo.all()
  end

  defp attempt(row, found) do
    with {:ok, device_product_id} <- Map.fetch(found.devices, row.device_id),
         status when not is_nil(status) <- DeviceUpdateAttempt.outcome(row.status) do
      ended_at = DateTime.truncate(row.timestamp, :second)
      product_id = if MapSet.member?(found.products, row.product_id), do: row.product_id, else: device_product_id
      target_uuid = if valid_uuid?(row.target_firmware_uuid), do: row.target_firmware_uuid

      [
        %{
          uuid: copy_uuid(row),
          device_id: row.device_id,
          product_id: product_id,
          deployment_id: if(MapSet.member?(found.deployment_groups, row.deployment_id), do: row.deployment_id),
          firmware_id: target_uuid && Map.get(found.firmwares, {row.product_id, target_uuid}),
          firmware_uuid: target_uuid,
          source_firmware_uuid: if(valid_uuid?(row.source_firmware_uuid), do: row.source_firmware_uuid),
          status: status,
          reason: if(row.reason != "", do: row.reason),
          priority_queue: false,
          ended_at: ended_at,
          recorded_at: ended_at,
          inserted_at: ended_at |> DateTime.add(-row.duration_seconds) |> DateTime.to_naive(),
          updated_at: DateTime.to_naive(ended_at)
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
      abs(DateTime.diff(ended_at, attempt.ended_at)) <= @same_outcome_seconds
  end

  # A UUIDv7 for the copy, from when the row ended, with the rest made from
  # the row itself, so copying it again gives the same one.
  defp copy_uuid(row) do
    ms = DateTime.to_unix(row.timestamp, :millisecond)

    <<a::12, b::62, _::bitstring>> =
      :crypto.hash(
        :sha256,
        "#{row.device_id}:#{DateTime.to_unix(row.timestamp, :microsecond)}:#{row.status}:#{row.target_firmware_uuid}"
      )

    {:ok, uuid} = Ecto.UUID.load(<<ms::48, 7::4, a::12, 2::2, b::62>>)
    uuid
  end

  defp valid_uuid?(value), do: match?({:ok, _}, Ecto.UUID.cast(value))
end
