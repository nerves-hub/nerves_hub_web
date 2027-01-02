defmodule NervesHub.Devices.RefusedAttempts do
  @moduledoc """
  When connections as a device were refused, and why, for the Connection row
  of its Health tab.

  Read from ClickHouse's `device_connection_refusal_history`
  (`NervesHub.Devices.DeviceConnectionRefusalHistory`). Attempts less than 10
  minutes apart are one stretch, and a stretch is `lasting?` once it has gone
  on for 10 minutes, as long as `NervesHub.Devices.ConnectionRefusals` waits
  before it tells anyone. A shorter one is normal: a device whose clock is
  behind is often refused once, then corrects it and connects.

  Whoever holds a product's secret can sign as any of its devices, so these
  are connections refused *as* the device, which needn't have been the device.
  """

  import Ecto.Query

  alias NervesHub.Accounts.Scope
  alias NervesHub.AnalyticsRepo
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceConnectionRefusalHistory
  alias NervesHub.Devices.Visibility
  alias NervesHub.Products.Notification
  alias NervesHub.Repo

  @apart_seconds 10 * 60
  @lasting_seconds 10 * 60

  # Attempts are read counted together over a length of time, so a device
  # refused every few seconds all week doesn't put each attempt in memory. At
  # most 5 minutes, so attempts counted together are always in one stretch.
  @most_buckets 2_000
  @shortest_bucket_seconds 10
  @longest_bucket_seconds 5 * 60

  # A stretch that began before the time asked for is read an hour at a time
  # back to its start, which can be 90 days.
  @earlier_bucket_seconds 60 * 60

  @kinds Map.new(Notification.refusal_kinds(), &{Atom.to_string(&1), &1})

  @typedoc """
  Attempts refused for one reason, close together: how many, and when the
  first and last were.

  `kind` is nil for one this release doesn't know. `key` is the start of the
  secret's key and `key_identifier` the device that key belongs to, each empty
  for a kind without one.
  """
  @type attempts() :: %{
          from: DateTime.t(),
          until: DateTime.t(),
          count: pos_integer(),
          kind: Notification.refusal_kind() | nil,
          key: String.t(),
          key_identifier: String.t(),
          clock_offset_seconds: integer() | nil
        }

  @type stretch() :: %{
          from: DateTime.t(),
          until: DateTime.t(),
          lasting?: boolean(),
          attempts: [attempts(), ...]
        }

  @doc """
  The attempts refused between `from` and `until`, oldest first, and the
  earlier ones of a stretch that was under way at `from`.

  Callers check that analytics is enabled first.
  """
  @spec load(Device.t(), DateTime.t(), DateTime.t()) :: [attempts()]
  def load(%Device{} = device, from, until) do
    attempts = read(device, from, until, bucket_seconds(from, until))

    earlier =
      with [first | _] <- attempts,
           true <- close?(from, first.from),
           {began_at, last_at} <- stretch_before(device, from),
           true <- close?(last_at, first.from) do
        read(device, began_at, from, @earlier_bucket_seconds)
      else
        _ -> []
      end

    earlier ++ attempts
  end

  @doc """
  Empties the `key_identifier` of attempts made with the secret of a device the
  member can't see, so its name isn't given away.

  Only a member who sees some of the devices has any to hide. A name that no
  device in the organization has any more is hidden from them too.
  """
  @spec hide_unseen_owners([attempts()], Scope.t(), Device.t()) :: [attempts()]
  def hide_unseen_owners(attempts, %Scope{} = scope, %Device{org_id: org_id}) do
    owners = for %{key_identifier: owner} when owner != "" <- attempts, uniq: true, do: owner

    if owners != [] and Scope.devices_limited?(scope) do
      seen =
        Device
        |> where([d], d.org_id == ^org_id and d.identifier in ^owners)
        |> Visibility.where_visible(scope)
        |> select([d], d.identifier)
        |> Repo.all()

      Enum.map(attempts, &if(&1.key_identifier in seen, do: &1, else: %{&1 | key_identifier: ""}))
    else
      attempts
    end
  end

  @doc """
  Groups attempts into stretches, oldest first.
  """
  @spec stretches([attempts()]) :: [stretch()]
  def stretches(attempts) do
    attempts
    |> Enum.sort_by(& &1.from, DateTime)
    |> Enum.chunk_while(
      nil,
      fn
        attempts, nil ->
          {:cont, {attempts.until, [attempts]}}

        attempts, {until, stretch} ->
          if close?(until, attempts.from),
            do: {:cont, {latest(until, attempts.until), [attempts | stretch]}},
            else: {:cont, stretch(stretch), {attempts.until, [attempts]}}
      end,
      fn
        nil -> {:cont, nil}
        {_until, stretch} -> {:cont, stretch(stretch), nil}
      end
    )
  end

  @doc """
  The part of each stretch whose attempts began from `from` until `until`,
  either of which can be nil for no limit.

  Each keeps the `lasting?` of the whole stretch it was cut from.
  """
  @spec between([stretch()], DateTime.t() | nil, DateTime.t() | nil) :: [stretch()]
  def between(stretches, from, until) do
    for %{lasting?: lasting?, attempts: attempts} <- stretches,
        [_ | _] = inside <- [Enum.filter(attempts, &began_within?(&1, from, until))] do
      %{extent(inside) | lasting?: lasting?}
    end
  end

  @doc """
  The reasons attempts were refused for, in the order each began, with how
  many were refused for it in all.

  The clock's offset is the latest, since a clock drifts.
  """
  @spec reasons([stretch()]) :: [attempts()]
  def reasons(stretches) do
    stretches
    |> Enum.flat_map(& &1.attempts)
    |> Enum.group_by(&{&1.kind, &1.key, &1.key_identifier})
    |> Enum.map(fn {_reason, attempts} ->
      last = Enum.max_by(attempts, & &1.until, DateTime)
      %{last | from: extent(attempts).from, count: Enum.sum_by(attempts, & &1.count)}
    end)
    |> Enum.sort_by(& &1.from, DateTime)
  end

  @doc """
  A stretch cut where its reason changed, each part running up to the next.

  Reasons that were refused side by side, as when two devices use one
  identifier, can't be told apart along the stretch, so they stay one part.
  """
  @spec parts(stretch()) :: [{DateTime.t(), DateTime.t()}, ...]
  def parts(stretch) do
    [stretch]
    |> reasons()
    |> Enum.reduce([], fn
      %{from: from, until: until}, [{part_from, part_until} | parts] ->
        if DateTime.after?(from, part_until),
          do: [{from, until}, {part_from, from} | parts],
          else: [{part_from, latest(part_until, until)} | parts]

      %{from: from, until: until}, [] ->
        [{from, until}]
    end)
    |> Enum.reverse()
  end

  @doc """
  Whether two attempts, or an attempt and another moment, are close enough
  together that nothing in between counts as quiet.
  """
  @spec close?(DateTime.t(), DateTime.t()) :: boolean()
  def close?(earlier, later), do: DateTime.diff(later, earlier) < @apart_seconds

  defp stretch(attempts) do
    stretch = extent(attempts)
    %{stretch | lasting?: DateTime.diff(stretch.until, stretch.from) >= @lasting_seconds}
  end

  defp extent(attempts) do
    %{
      from: attempts |> Enum.map(& &1.from) |> Enum.min(DateTime),
      until: attempts |> Enum.map(& &1.until) |> Enum.max(DateTime),
      lasting?: false,
      attempts: Enum.sort_by(attempts, & &1.from, DateTime)
    }
  end

  defp began_within?(%{from: at}, from, until) do
    (is_nil(from) or not DateTime.before?(at, from)) and (is_nil(until) or DateTime.before?(at, until))
  end

  defp latest(a, b), do: if(DateTime.after?(a, b), do: a, else: b)

  defp bucket_seconds(from, until) do
    until
    |> DateTime.diff(from)
    |> div(@most_buckets)
    |> max(@shortest_bucket_seconds)
    |> min(@longest_bucket_seconds)
  end

  defp read(device, from, until, bucket_seconds) do
    device
    |> history()
    |> where([r], r.timestamp >= ^from and r.timestamp < ^until)
    |> group_by([r], [
      fragment("intDiv(toUnixTimestamp(?), ?)", r.timestamp, ^bucket_seconds),
      r.kind,
      r.key,
      r.key_identifier
    ])
    |> order_by([r], min(r.timestamp))
    |> select([r], %{
      from: min(r.timestamp),
      until: max(r.timestamp),
      count: count(),
      kind: r.kind,
      key: r.key,
      key_identifier: r.key_identifier,
      clock_offset_seconds: fragment("argMax(?, ?)", r.clock_offset_seconds, r.timestamp)
    })
    |> AnalyticsRepo.all()
    |> Enum.map(&%{&1 | kind: @kinds[&1.kind]})
  end

  # When the last stretch before `at` began, and its last attempt: the latest
  # attempt with none in the 10 minutes before it. The first attempt of all has
  # 1970 for the one before, which is what `lagInFrame` gives for none.
  defp stretch_before(device, at) do
    attempts =
      device
      |> history()
      |> where([r], r.timestamp < ^at)
      |> windows([r],
        in_order: [order_by: r.timestamp, frame: fragment("ROWS BETWEEN 1 PRECEDING AND CURRENT ROW")]
      )
      |> select([r], %{at: r.timestamp, previous_at: over(fragment("lagInFrame(?)", r.timestamp), :in_order)})

    from(a in subquery(attempts),
      select: {
        fragment("maxIf(?, dateDiff('second', ?, ?) >= ?)", a.at, a.previous_at, a.at, @apart_seconds),
        max(a.at)
      },
      having: count() > 0
    )
    |> AnalyticsRepo.one()
  end

  defp history(%Device{product_id: product_id, identifier: identifier}) do
    where(DeviceConnectionRefusalHistory, [r], r.product_id == ^product_id and r.identifier == ^identifier)
  end
end
