defmodule NervesHub.HealthDetections.FlappingDetector do
  @moduledoc """
  Finds devices that keep dropping their connection and coming back, and
  keeps a `:flapping` detection open for each until it settles.

  `NervesHub.Workers.CheckFlapping` checks each product every five minutes
  (`check/2`), with the numbers its members set (`FlappingSettings`):

    * a device that dropped `drops` times within `window_minutes` is
      suspected (`FlappingRules.burst/2`);
    * a suspected one is confirmed if the device was still dropping when it
      was due, `confirm_minutes` after the drop that raised it
      (`FlappingRules.still_dropping?/4`), and ends `:recovered` otherwise;
    * any open one ends `:recovered` once the device has held one connection
      for `hold_hours`. A device that's offline hasn't, so its detection stays
      open;
    * a dismissed one keeps its device quiet until it settles the same way,
      at `cleared_at`.

  A drop is a connection that ended without being planned
  (`Connections.unplanned_drops/3`). Only drops after a device's last
  detection ended, or after a dismissed one cleared, count toward a new one,
  so the burst that raised one can't raise another.

  Reads ClickHouse once a check, and again only for the devices it raises,
  for how often each dropped in the week before. Writes in one transaction,
  under a share lock on the product, so a check can't open a detection in a
  product whose members have just turned flapping off
  (`HealthDetections.save_flapping/3`). Confirming or ending one works out
  its device's health status again in that transaction (`Status.update/1`),
  announced once it commits.
  """

  import Ecto.Query

  alias NervesHub.Devices.Connections
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.HealthDetections
  alias NervesHub.HealthDetections.Detection
  alias NervesHub.HealthDetections.FlappingRules
  alias NervesHub.HealthDetections.FlappingSettings
  alias NervesHub.HealthDetections.Status
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  @detector "flapping"
  @version "1"
  @key "connection"

  # How far before the window a check reads, so a burst that began just
  # before the last check is still seen whole.
  @slack_minutes 15

  # A detection keeps the times of its drops over its last day, up to this
  # many, for the tick strip on its row.
  @kept_drops 200
  @kept_seconds 86_400

  # How many days before a burst its device's usual drops are counted over.
  @usual_days 7

  # Detections per UPDATE, each taking one parameter per field, well under
  # PostgreSQL's 65,535.
  @rows_per_update 1_000

  @row_types %{
    id: :id,
    stage: :string,
    confirmed_at: :utc_datetime,
    ended_at: :utc_datetime,
    end_reason: :string,
    latest: :float,
    latest_at: :utc_datetime,
    peak: :float,
    last_outside_at: :utc_datetime,
    metadata: :map
  }

  @nothing %{raised: 0, confirmed: 0, ended: 0, updated: 0, cleared: 0}

  @type counts() :: %{
          raised: non_neg_integer(),
          confirmed: non_neg_integer(),
          ended: non_neg_integer(),
          updated: non_neg_integer(),
          cleared: non_neg_integer()
        }

  @doc "The detector's name, as its detections store it."
  @spec detector() :: String.t()
  def detector(), do: @detector

  @doc """
  Judges a product's devices for flapping connections as of `now`, and
  raises, confirms, ends and clears its detections to match.

  Returns how many it raised, confirmed, ended, updated with new drops and
  cleared. A product with flapping off is left as it is, since turning it off
  ended its detections. Returns `{:error, :not_found}` for a missing or
  deleted product, or else the error ClickHouse gave.
  """
  @spec check(pos_integer(), DateTime.t()) :: {:ok, counts()} | {:error, term()}
  def check(product_id, now \\ DateTime.utc_now()) do
    now = DateTime.truncate(now, :second)

    case HealthDetections.get_product(product_id) do
      {:ok, %Product{flapping: %FlappingSettings{enabled: true}} = product} -> judge(product, now)
      {:ok, _off} -> {:ok, @nothing}
      error -> error
    end
  end

  defp judge(product, now) do
    settings = product.flapping
    from = DateTime.add(now, -(settings.window_minutes + @slack_minutes), :minute)

    open = product |> flapping() |> where([f], is_nil(f.ended_at)) |> Repo.all()

    quiet =
      product
      |> flapping()
      |> where([f], f.end_reason == :dismissed and is_nil(f.cleared_at))
      |> Repo.all()

    judged = MapSet.new(open ++ quiet, & &1.device_id)

    with {:ok, drops} <- read_drops(product, from, now),
         candidates =
           drops
           |> Map.reject(fn {device_id, _read} -> MapSet.member?(judged, device_id) end)
           |> bursts(product, from, settings),
         {:ok, usual} <- usual_drops(product, candidates, from) do
      connections = latest_connections(Enum.map(open ++ quiet, & &1.device_id))

      outcomes =
        Enum.map(open, &{&1.device_id, judge_open(&1, Map.get(drops, &1.device_id), connections, settings, now)})

      cleared = for detection <- quiet, settled?(connections, detection.device_id, settings, now), do: detection.id

      Repo.transact(fn -> write(product, outcomes, cleared, raise_rows(product, candidates, usual, now), now) end)
      |> announced()
    end
  end

  defp announced({:ok, {counts, changes}}) do
    :ok = Status.announce(changes)
    {:ok, counts}
  end

  defp announced(error), do: error

  defp flapping(%Product{id: product_id}) do
    where(Detection, [f], f.product_id == ^product_id and f.kind == :flapping and f.detector == @detector)
  end

  defp read_drops(product, from, now) do
    {:ok, Connections.unplanned_drops(product, from, now)}
  rescue
    error in [Ch.Error, DBConnection.ConnectionError] -> {:error, error}
  end

  # Each device's connection as it is now, from PostgreSQL, which knows
  # whether it's still connected.
  defp latest_connections([]), do: %{}

  defp latest_connections(device_ids) do
    DeviceConnection
    |> where([c], c.device_id in ^Enum.uniq(device_ids))
    |> select([c], {c.device_id, %{status: c.status, established_at: c.established_at}})
    |> Repo.all()
    |> Map.new()
  end

  defp settled?(connections, device_id, %FlappingSettings{hold_hours: hours}, now) do
    case Map.get(connections, device_id) do
      %{status: :connected, established_at: %DateTime{} = at} -> DateTime.diff(now, at) >= hours * 3_600
      _offline -> false
    end
  end

  ## Open detections

  # What a check does to an open detection: `{:write, row, event}` with its
  # fields as they'll be, or `:same` when nothing changed.
  defp judge_open(detection, read, connections, settings, now) do
    {row, drops, new} = updated_row(detection, read, settings, now)
    raising = DateTime.to_unix(detection.detected_at)
    due? = DateTime.to_unix(now) >= FlappingRules.confirms_at(raising, settings)

    cond do
      settled?(connections, detection.device_id, settings, now) ->
        {:write, %{row | ended_at: now, end_reason: "recovered"}, :ended}

      detection.stage == :suspected and due? ->
        if FlappingRules.still_dropping?(drops, raising, settings, DateTime.to_unix(now)) do
          {:write, %{row | stage: "confirmed", confirmed_at: now}, :confirmed}
        else
          {:write, %{row | ended_at: now, end_reason: "recovered"}, :ended}
        end

      new != [] ->
        {:write, row, :updated}

      true ->
        :same
    end
  end

  # The detection's fields with the drops read since its last one counted
  # in, the drops it keeps, and the new ones.
  defp updated_row(detection, read, settings, now) do
    new = new_drops(read, DateTime.to_unix(detection.last_outside_at))
    drops = keep(Enum.map(Detection.drops(detection), &DateTime.to_unix/1) ++ new, now)

    row = %{
      id: detection.id,
      stage: Atom.to_string(detection.stage),
      confirmed_at: detection.confirmed_at,
      ended_at: nil,
      end_reason: nil,
      latest: detection.latest + length(new),
      latest_at: now,
      peak: max(detection.peak, FlappingRules.most_in_window(drops, settings.window_minutes) / 1),
      last_outside_at: last_drop(new, detection.last_outside_at),
      metadata:
        Map.merge(detection.metadata, %{
          "drops" => drops,
          "interface" => interface(read, detection.metadata["interface"])
        })
    }

    {row, drops, new}
  end

  defp new_drops(nil, _last), do: []
  defp new_drops(%{drops: drops}, last), do: Enum.filter(drops, &(&1 > last))

  defp last_drop([], was), do: was
  defp last_drop(new, _was), do: DateTime.from_unix!(List.last(new))

  # The drops of the last day, up to `@kept_drops`.
  defp keep(drops, now) do
    from = DateTime.to_unix(now) - @kept_seconds

    drops
    |> Enum.filter(&(&1 >= from))
    |> Enum.take(-@kept_drops)
  end

  defp interface(%{interface: interface}, _was) when interface not in ["", nil], do: interface
  defp interface(_read, was), do: was

  ## New detections

  # The devices whose drops make a burst, counting only drops after their
  # last flapping detection ended.
  defp bursts(drops, _product, _from, _settings) when map_size(drops) == 0, do: []

  defp bursts(drops, product, from, settings) do
    floors = floors(product, Map.keys(drops), from)

    Enum.flat_map(drops, fn {device_id, read} ->
      floor = Map.get(floors, device_id, 0)
      times = Enum.filter(read.drops, &(&1 > floor))

      case FlappingRules.burst(times, settings) do
        {first, raising} ->
          [
            %{
              device_id: device_id,
              first: first,
              raising: raising,
              drops: Enum.filter(times, &(&1 >= first)),
              interface: interface(read, nil)
            }
          ]

        nil ->
          []
      end
    end)
  end

  # When each device's last flapping detection that ended since `from` let
  # go of it, as Unix seconds: when it ended, or for a dismissed one, when it
  # cleared.
  defp floors(product, device_ids, from) do
    product
    |> flapping()
    |> where([f], f.device_id in ^device_ids)
    |> where([f], fragment("coalesce(?, ?)", f.cleared_at, f.ended_at) >= type(^from, :utc_datetime))
    |> group_by([f], f.device_id)
    |> select([f], {f.device_id, type(max(fragment("coalesce(?, ?)", f.cleared_at, f.ended_at)), :utc_datetime)})
    |> Repo.all()
    |> Map.new(fn {device_id, at} -> {device_id, DateTime.to_unix(at)} end)
  end

  # How many times a day each candidate dropped over the week before the
  # read.
  defp usual_drops(_product, [], _from), do: {:ok, %{}}

  defp usual_drops(product, candidates, from) do
    counts =
      Connections.unplanned_drop_counts(
        product,
        Enum.map(candidates, & &1.device_id),
        DateTime.add(from, -@usual_days, :day),
        from
      )

    {:ok, Map.new(counts, fn {device_id, count} -> {device_id, Float.round(count / @usual_days, 1)} end)}
  rescue
    error in [Ch.Error, DBConnection.ConnectionError] -> {:error, error}
  end

  defp raise_rows(product, candidates, usual, now) do
    timestamp = DateTime.to_naive(now)

    Enum.map(candidates, fn candidate ->
      typical = Map.get(usual, candidate.device_id, 0.0)

      %{
        org_id: product.org_id,
        product_id: product.id,
        device_id: candidate.device_id,
        kind: :flapping,
        key: @key,
        direction: :up,
        detector: @detector,
        detector_version: @version,
        stage: :suspected,
        started_at: DateTime.from_unix!(candidate.first),
        detected_at: DateTime.from_unix!(candidate.raising),
        usual_low: 0.0,
        typical: typical,
        usual_high: typical,
        latest: length(candidate.drops) / 1,
        latest_at: now,
        peak: FlappingRules.most_in_window(candidate.drops, product.flapping.window_minutes) / 1,
        last_outside_at: DateTime.from_unix!(List.last(candidate.drops)),
        metadata: %{"drops" => keep(candidate.drops, now), "interface" => candidate.interface},
        inserted_at: timestamp,
        updated_at: timestamp
      }
    end)
  end

  ## Writing

  # Under a share lock on the product, which waits out a save under way
  # (`HealthDetections.save_flapping/3`), and with nothing written once it
  # has turned flapping off.
  #
  # One confirmed or ended can change its device's status, which is worked
  # out again in the same transaction, so those devices' health rows are
  # locked before any detection (`Status.lock_all/1`). Raising one, adding
  # drops or clearing a dismissed one changes nothing that counts.
  defp write(product, outcomes, cleared, raises, now) do
    case lock_product(product) do
      {:ok, %Product{flapping: %FlappingSettings{enabled: true}}} ->
        writes = for {device_id, {:write, row, event}} <- outcomes, do: {device_id, row, event}
        :ok = Status.lock_all(for {device_id, _row, event} <- writes, event != :updated, do: device_id)
        written = write_rows(Enum.map(writes, &elem(&1, 1)))
        events = for {device_id, row, event} <- writes, MapSet.member?(written, row.id), do: {device_id, event}

        counts = %{
          raised: insert(product, raises),
          confirmed: Enum.count(events, &match?({_device_id, :confirmed}, &1)),
          ended: Enum.count(events, &match?({_device_id, :ended}, &1)),
          updated: Enum.count(events, &match?({_device_id, :updated}, &1)),
          cleared: clear(cleared, now)
        }

        {:ok, {counts, Status.update(for {device_id, event} <- events, event != :updated, do: device_id)}}

      _off_or_gone ->
        {:ok, {@nothing, []}}
    end
  end

  defp lock_product(%Product{id: product_id}) do
    Product
    |> where([p], p.id == ^product_id and is_nil(p.deleted_at))
    |> lock("FOR SHARE")
    |> Repo.fetch()
  end

  # One UPDATE per `@rows_per_update` detections from a list of values. The
  # `ended_at` guard leaves one a person dismissed since the check read it as
  # the dismissal left it. Returns the IDs it wrote.
  defp write_rows([]), do: MapSet.new()

  defp write_rows(rows) do
    now = NaiveDateTime.utc_now(:second)

    rows
    |> Enum.chunk_every(@rows_per_update)
    |> Enum.flat_map(fn chunk ->
      {_count, ids} =
        Repo.update_all(
          from(f in Detection,
            join: v in values(chunk, @row_types),
            on: f.id == v.id,
            where: is_nil(f.ended_at),
            update: [
              set: [
                stage: v.stage,
                confirmed_at: v.confirmed_at,
                ended_at: v.ended_at,
                end_reason: v.end_reason,
                latest: v.latest,
                latest_at: v.latest_at,
                peak: v.peak,
                last_outside_at: v.last_outside_at,
                metadata: v.metadata,
                updated_at: ^now
              ]
            ],
            select: f.id
          ),
          []
        )

      ids
    end)
    |> MapSet.new()
  end

  # Only for devices still in the product, and never beside one opened since
  # the check read them.
  defp insert(_product, []), do: 0

  defp insert(product, rows) do
    staying =
      Device
      |> where([d], d.product_id == ^product.id and is_nil(d.deleted_at))
      |> where([d], d.id in ^Enum.map(rows, & &1.device_id))
      |> select([d], d.id)
      |> Repo.all()
      |> MapSet.new()

    {count, _rows} =
      Repo.insert_all(Detection, Enum.filter(rows, &MapSet.member?(staying, &1.device_id)),
        on_conflict: :nothing,
        conflict_target: {:unsafe_fragment, "(device_id, key, detector) WHERE ended_at IS NULL"}
      )

    count
  end

  defp clear([], _now), do: 0

  defp clear(ids, now) do
    {count, _rows} =
      Detection
      |> where([f], f.id in ^ids and is_nil(f.cleared_at))
      |> Repo.update_all(set: [cleared_at: now, updated_at: DateTime.to_naive(now)])

    count
  end
end
