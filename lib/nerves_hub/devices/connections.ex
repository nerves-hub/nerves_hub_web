defmodule NervesHub.Devices.Connections do
  @moduledoc """
  Handles connection data for devices, reported from device socket.
  """
  import Ecto.Query

  alias NervesHub.Analytics.Buffer
  alias NervesHub.AnalyticsRepo
  alias NervesHub.Devices
  alias NervesHub.Devices.ClientLibrary
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceConnection
  alias NervesHub.Devices.DeviceConnectionHistory
  alias NervesHub.Devices.DisconnectReason
  alias NervesHub.Helpers.JSONB
  alias NervesHub.Integrations
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.Tracker
  alias NervesHub.Webhooks.Payloads

  @doc """
  Whether `device` last connected before `latest_device_connections` existed.

  True when the device is provisioned, which its first connection does, and
  `connection`, its row in that table, is nil. The table started empty when it
  replaced `device_connections`, and every connection since writes a row.
  These devices count as last seen long ago (the `last_seen <` filter matches
  them) rather than as never connected, and pages show their last seen as
  unknown.
  """
  @spec last_seen_unrecorded?(Device.t(), DeviceConnection.t() | nil) :: boolean()
  def last_seen_unrecorded?(%Device{status: :provisioned}, nil), do: true
  def last_seen_unrecorded?(_device, _connection), do: false

  @doc """
  Get latest inserted connection for a device.
  """
  @spec get_latest_for_device(non_neg_integer()) :: DeviceConnection.t() | nil
  def get_latest_for_device(device_id) do
    DeviceConnection
    |> where(device_id: ^device_id)
    |> Repo.one()
  end

  @doc """
  Creates a device connection, reported from device socket

  Replaces the device's previous connection row. Nothing carries over from it:
  `ip_address` and the client library (`lib` / `lib_version`, from
  `client_library`) are recorded as unknown when left out.

  A device often reconnects before the server has noticed its old socket is
  gone. If the previous connection is still open, it is closed as of its
  `last_seen_at`, because once the row is replaced neither its socket's
  `device_disconnected/2` nor `clean_stale_connections/0` can find it. It keeps
  a reason the device already gave (it said it was going to sleep, then woke
  before its old socket closed), and is otherwise `:duplicate_connection`. Its
  `device.disconnected` event goes out only if it had reached `:connected`.
  """
  @spec device_connecting(
          pos_integer(),
          pos_integer(),
          pos_integer(),
          String.t() | nil,
          ClientLibrary.t()
        ) :: {:ok, DeviceConnection.t()} | {:error, Ecto.Changeset.t()}
  def device_connecting(
        org_id,
        product_id,
        device_id,
        ip_address \\ nil,
        client_library \\ %{lib: nil, lib_version: nil}
      ) do
    conflict_query =
      DeviceConnection
      |> update([ldc],
        set: [
          id: fragment("EXCLUDED.id"),
          org_id: fragment("EXCLUDED.org_id"),
          product_id: fragment("EXCLUDED.product_id"),
          established_at: fragment("EXCLUDED.established_at"),
          last_seen_at: fragment("EXCLUDED.last_seen_at"),
          disconnected_at: fragment("EXCLUDED.disconnected_at"),
          disconnected_reason: fragment("EXCLUDED.disconnected_reason"),
          expected_wake_at: fragment("EXCLUDED.expected_wake_at"),
          wake_missed_at: fragment("EXCLUDED.wake_missed_at"),
          metadata: fragment("EXCLUDED.metadata"),
          status: fragment("EXCLUDED.status"),
          lib: fragment("EXCLUDED.lib"),
          lib_version: fragment("EXCLUDED.lib_version"),
          network_interface: fragment("EXCLUDED.network_interface"),
          ip_address: fragment("EXCLUDED.ip_address")
        ]
      )

    changeset = DeviceConnection.connecting_changeset(org_id, product_id, device_id, ip_address, client_library)

    # The lock makes two connects for the same device take turns, so each
    # replaced connection is closed once.
    Repo.transact(fn ->
      previous =
        DeviceConnection
        |> where(device_id: ^device_id)
        |> lock("FOR UPDATE")
        |> Repo.one()

      with {:ok, device_connection} <-
             Repo.insert(changeset, on_conflict: conflict_query, conflict_target: [:device_id]) do
        {:ok, {previous, device_connection}}
      end
    end)
    |> case do
      {:ok, {previous, device_connection}} ->
        :ok = close_replaced_connection(previous)

        async_device_connection_history_insert(device_connection)

        Tracker.connecting(device_id)

        {:ok, device_connection}

      {:error, _} = error ->
        error
    end
  end

  defp close_replaced_connection(nil), do: :ok
  defp close_replaced_connection(%DeviceConnection{status: :disconnected}), do: :ok

  defp close_replaced_connection(%DeviceConnection{} = previous) do
    closed = %{
      previous
      | status: :disconnected,
        disconnected_at: previous.last_seen_at,
        disconnected_reason: previous.disconnected_reason || :duplicate_connection
    }

    async_device_connection_history_insert(closed)

    # A connection still `:connecting` never raised `device.connected`, so it
    # raises no disconnect either.
    if previous.status == :connected do
      Integrations.dispatch(closed.product_id, "device.disconnected", fn ->
        Payloads.device_disconnected(closed)
      end)
    else
      :ok
    end
  end

  @doc """
  Creates a device connection, reported from device socket
  """
  @spec device_connected(connection_id :: binary()) :: :ok | :error
  def device_connected(connection_id) do
    DeviceConnection
    |> where(id: ^connection_id)
    |> where([dc], not (dc.status == :disconnected))
    |> select([dc], dc)
    |> Repo.update_all(
      set: [
        last_seen_at: DateTime.utc_now(),
        status: :connected
      ]
    )
    |> case do
      {1, [%{device_id: device_id} = device_connection]} ->
        async_device_connection_history_insert(device_connection)

        Tracker.online(device_id)

        :ok =
          Integrations.dispatch(device_connection.product_id, "device.connected", fn ->
            Payloads.device_connected(device_connection)
          end)

      _ ->
        :error
    end
  end

  @doc """
  Updates the `last_seen_at`field for a device connection with current timestamp
  """
  @spec device_heartbeat(Ecto.UUID.t()) :: :ok | :error
  def device_heartbeat(id) do
    DeviceConnection
    |> where([dc], dc.id == ^id)
    |> where([dc], not (dc.status == :disconnected))
    |> select([dc], dc)
    |> Repo.update_all(
      set: [
        status: :connected,
        last_seen_at: DateTime.utc_now()
      ]
    )
    |> case do
      {1, [%{device_id: device_id} = device_connection]} ->
        async_device_connection_history_insert(device_connection)

        Tracker.heartbeat(device_id)

        :ok

      _ ->
        :error
    end
  end

  @doc """
  Records the reason a device gave before disconnecting, `:rebooting` or a
  sleep, and when a sleeping device said it would be back (`nil` if unknown).

  Returns `:error` when the connection row has been replaced, or already holds
  a reason that overrides the device's.

  Written to the connection now, before the socket closes, rather than when it
  does: the socket is closed from another process, which never sees the
  message, and a device that sleeps may drop its radio without closing the
  socket at all, leaving it to time out or to the stale sweep. Neither of
  those replaces a reason already written.

  The message can reach the channel after the socket has closed. A reason
  that overrides the device's (`DisconnectReason.overrides_announced?/1`) is
  kept then, so a revoked key isn't replaced by a sleep the device announced
  before it learned of it.

  The connection stays `:connected` until it closes, so whatever the device
  does in the meantime still reaches it. Listeners hear a heartbeat, which is
  what has the device page read the connection again.
  """
  @spec device_leaving(Ecto.UUID.t(), DisconnectReason.t(), DateTime.t() | nil) :: :ok | :error
  def device_leaving(ref_id, reason, expected_wake_at \\ nil) do
    DeviceConnection
    |> where(id: ^ref_id)
    |> where(
      [dc],
      is_nil(dc.disconnected_reason) or dc.disconnected_reason not in ^DisconnectReason.overriding_values()
    )
    |> select([dc], dc)
    |> Repo.update_all(
      set: [
        disconnected_reason: reason,
        expected_wake_at: expected_wake_at,
        wake_missed_at: nil
      ]
    )
    |> case do
      {1, [%{device_id: device_id} = device_connection]} ->
        async_device_connection_history_insert(device_connection)

        Tracker.heartbeat(device_id)

      _ ->
        :error
    end
  end

  @doc """
  Updates `status` and relevant timestamps for a device connection record,
  and stores the reason for disconnection if provided.

  A reason the device gave first, through `device_leaving/3`, is kept over
  `reason`: the device knows better why it went than the socket closing does.
  A revoked key is the exception (`DisconnectReason.overrides_announced?/1`).
  """
  @spec device_disconnected(Ecto.UUID.t(), DisconnectReason.t() | nil) :: :ok | {:error, any()}
  def device_disconnected(ref_id, reason \\ nil) do
    now = DateTime.utc_now()

    DeviceConnection
    |> where(id: ^ref_id)
    |> select([dc], dc)
    |> update(set: [last_seen_at: ^now, disconnected_at: ^now, status: :disconnected])
    |> set_disconnected_reason(reason)
    |> Repo.update_all([])
    |> case do
      {1, [device_connection]} ->
        async_device_connection_history_insert(device_connection)

        Tracker.offline(device_connection)

        :ok =
          Integrations.dispatch(device_connection.product_id, "device.disconnected", fn ->
            Payloads.device_disconnected(device_connection)
          end)

      res ->
        {:error, res}
    end
  end

  defp set_disconnected_reason(query, reason) do
    if DisconnectReason.overrides_announced?(reason) do
      update(query, set: [disconnected_reason: type(^reason, DisconnectReason)])
    else
      update(query, [dc], set: [disconnected_reason: coalesce(dc.disconnected_reason, type(^reason, DisconnectReason))])
    end
  end

  defp async_device_connection_history_insert(device_connections) when is_list(device_connections) do
    Enum.each(device_connections, &async_device_connection_history_insert/1)
  end

  defp async_device_connection_history_insert(%DeviceConnection{} = device_connection) do
    device_connection
    |> DeviceConnectionHistory.from_device_connection_changeset()
    |> async_device_connection_history_insert()
  end

  # Every connection event for every device lands here, so the write is batched
  # rather than sent as its own INSERT. The `ReplacingMergeTree` collapses a
  # connection's rows by `version`, not by arrival order, so it does not matter
  # which batch each one rides in.
  defp async_device_connection_history_insert(%Ecto.Changeset{data: %DeviceConnectionHistory{}} = device_connection) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      Buffer.insert(DeviceConnectionHistory, device_connection)
    else
      :ok
    end
  end

  @spec update_network_interface(binary(), atom()) :: {:ok, DeviceConnection.t()} | :error
  def update_network_interface(ref_id, network_interface) do
    humanized = DeviceConnection.humanized_network_interface_name(network_interface)

    DeviceConnection
    |> where(id: ^ref_id)
    |> select([dc], dc)
    |> update([dc], set: [network_interface: ^humanized])
    |> Repo.update_all([])
    |> case do
      {1, [device_connection]} ->
        async_device_connection_history_insert(device_connection)
        {:ok, device_connection}

      _ ->
        :error
    end
  end

  # Every key in it comes from the device.
  @max_metadata_bytes 16_384

  @doc "How large a connection's `metadata` may grow, in bytes of JSON."
  def max_metadata_bytes(), do: @max_metadata_bytes

  @doc """
  Updates the connection `metadata` by merging in new metadata.

  Much of what's merged comes from the device, so metadata `jsonb` can't hold
  (see `NervesHub.Helpers.JSONB.storable?/1`) is refused with
  `{:error, :not_storable}` rather than failing the write. A merge that would
  take the row past #{@max_metadata_bytes} bytes of JSON leaves it as it was
  and returns `{:error, :too_large}`, and `{:error, :not_found}` means no
  connection has that `ref_id`.

  Only a map: anything else cast to `jsonb` and concatenated would replace the
  column with an array.
  """
  @spec merge_update_metadata(Ecto.UUID.t(), map()) :: :ok | {:error, :not_storable | :too_large | :not_found}
  def merge_update_metadata(ref_id, new_metadata) when is_map(new_metadata) do
    if JSONB.storable?(new_metadata) do
      DeviceConnection
      |> where(id: ^ref_id)
      |> where(
        [dc],
        fragment(
          "octet_length((coalesce(?, '{}'::jsonb) || ?::jsonb)::text) <= ?",
          dc.metadata,
          ^new_metadata,
          ^@max_metadata_bytes
        )
      )
      |> update([dc], set: [metadata: fragment("? || ?::jsonb", dc.metadata, ^new_metadata)])
      |> Repo.update_all([])
      |> case do
        {1, _} ->
          :ok

        # The size check is in the same `where`, so tell the two apart after.
        {0, _} ->
          if Repo.exists?(where(DeviceConnection, id: ^ref_id)), do: {:error, :too_large}, else: {:error, :not_found}
      end
    else
      {:error, :not_storable}
    end
  end

  @doc """
  Merges metadata a device reported about itself into its connection, unless
  the connection would then hold more than `max_keys` keys other than
  `platform_keys`, or more than #{@max_metadata_bytes} bytes of JSON.

  Each report is trimmed on its own, so this is what stops a device adding new
  keys message after message until it reconnects. The size limit is the one
  `merge_update_metadata/2` keeps, so the platform's own writes still fit: a
  report within every per-key limit can still be far larger once PostgreSQL
  prints it (an escaped control character, a float written out in full).
  Returns `{:error, {:full, new_keys}}`, naming the keys of the report the
  connection doesn't hold yet, when the report would go over either limit,
  and `{:error, :not_found}` when the connection row has moved on.
  """
  @spec merge_reported_metadata(Ecto.UUID.t(), map(), non_neg_integer(), [String.t()]) ::
          :ok | {:error, {:full, [String.t()]} | :not_found}
  def merge_reported_metadata(ref_id, metadata, max_keys, platform_keys) when is_map(metadata) do
    DeviceConnection
    |> where(id: ^ref_id)
    |> where(
      [dc],
      fragment(
        "(SELECT count(*) FROM jsonb_object_keys(? || ?::jsonb) AS key WHERE key <> ALL(?)) <= ?",
        dc.metadata,
        ^metadata,
        type(^platform_keys, {:array, :string}),
        ^max_keys
      )
    )
    |> where(
      [dc],
      fragment(
        "octet_length((coalesce(?, '{}'::jsonb) || ?::jsonb)::text) <= ?",
        dc.metadata,
        ^metadata,
        ^@max_metadata_bytes
      )
    )
    |> update([dc], set: [metadata: fragment("? || ?::jsonb", dc.metadata, ^metadata)])
    |> Repo.update_all([])
    |> case do
      {1, _} ->
        :ok

      {0, _} ->
        case Repo.one(from(dc in DeviceConnection, where: dc.id == ^ref_id, select: [dc.metadata])) do
          nil ->
            {:error, :not_found}

          [stored] ->
            stored = stored || %{}
            {:error, {:full, metadata |> Map.keys() |> Enum.reject(&Map.has_key?(stored, &1))}}
        end
    end
  end

  def clean_stale_connections() do
    interval = Application.get_env(:nerves_hub, :device_last_seen_update_interval_minutes)
    jitter = Application.get_env(:nerves_hub, :device_last_seen_update_interval_jitter_seconds)
    update_limit = Application.get_env(:nerves_hub, :device_connection_update_limit)

    max_jitter = ceil(jitter / 60)
    some_time_ago = DateTime.shift(DateTime.utc_now(), minute: -(interval + max_jitter + 1))
    now = DateTime.utc_now()

    query =
      DeviceConnection
      |> where(status: :connected)
      |> where([d], d.last_seen_at < ^some_time_ago)
      |> select([dc], dc.id)
      |> limit(^update_limit)
      |> order_by(:last_seen_at)

    {update_count, _} =
      DeviceConnection
      |> where([dc], dc.id in subquery(query))
      |> select([dc], dc)
      |> update([dc],
        set: [
          status: :disconnected,
          disconnected_at: ^now,
          # A device that said it was going to sleep, then dropped its radio
          # without closing the socket, went to sleep rather than stale.
          disconnected_reason: coalesce(dc.disconnected_reason, type(^:stale_connection, DisconnectReason))
        ]
      )
      |> Repo.update_all([], timeout: 60_000)
      |> case do
        {_count, device_connections} = results ->
          async_device_connection_history_insert(device_connections)

          :ok = dispatch_stale_disconnects(device_connections)

          results
      end

    if update_count > 0 do
      :telemetry.execute([:nerves_hub, :devices, :stale_connections], %{count: update_count})
    end

    if update_count < update_limit do
      :ok
    else
      # relax stress on Ecto pool and go again
      Process.sleep(2000)
      clean_stale_connections()
    end
  end

  # A swept connection never went through `device_disconnected/2`, so this is
  # the only place its disconnect is raised. A node that crashed or was cut off
  # leaves all of its connections to this sweep, so a batch can be large: the
  # device lookups are one query per product with a subscribed integration,
  # and none for products without one.
  defp dispatch_stale_disconnects(device_connections) do
    device_connections
    |> Enum.group_by(& &1.product_id)
    |> Enum.filter(fn {product_id, _connections} -> Integrations.subscribed?(product_id, "device.disconnected") end)
    |> Enum.each(fn {product_id, connections} ->
      devices = connections |> Enum.map(& &1.device_id) |> Payloads.devices()

      Enum.each(connections, fn connection ->
        :ok =
          Integrations.dispatch(product_id, "device.disconnected", fn ->
            Payloads.device_disconnected(connection, devices)
          end)
      end)
    end)
  end

  @doc """
  Writes a disconnected history row for every connection ClickHouse still
  has open but that hasn't been seen within the stale window.

  A safety net, run hourly by `NervesHub.Workers.CleanStaleDeviceConnectionHistory`.
  `clean_stale_connections/0` already writes a history row for each
  connection it closes, and `device_connecting/5` for each one a reconnect
  replaces, so this only finds disconnects that were lost before
  reaching ClickHouse, such as rows still buffered in
  `NervesHub.Analytics.Buffer` when a node died. It is kept off the
  every-minute sweep because the query is a `FINAL` scan of the whole
  `device_connection_history` table. Does nothing unless analytics is enabled.
  """
  @spec clean_stale_connections_from_analytics() :: :ok
  def clean_stale_connections_from_analytics() do
    _ =
      if Application.get_env(:nerves_hub, :analytics_enabled) do
        interval = Application.get_env(:nerves_hub, :device_last_seen_update_interval_minutes)
        jitter = Application.get_env(:nerves_hub, :device_last_seen_update_interval_jitter_seconds)

        max_jitter = ceil(jitter / 60)
        some_time_ago = DateTime.shift(DateTime.utc_now(), minute: -(interval + max_jitter + 1))

        DeviceConnectionHistory
        |> where([dc], is_nil(dc.disconnected_at))
        |> where([d], d.last_seen_at < ^some_time_ago)
        |> select([dc], dc)
        |> NervesHub.AnalyticsRepo.all(settings: [final: 1])
        |> Enum.each(fn connection ->
          connection
          |> DeviceConnectionHistory.mark_as_stale_and_disconnected_changeset()
          |> async_device_connection_history_insert()
        end)
      end

    :ok
  end

  @doc """
  How many times the device disconnected during each of two trailing
  windows, as `{count_in_first, count_in_second}` — one query for both.

  Backs the "disconnects" built-in health profile metric (a warning and an
  alert window per judgement); callers are expected to check that analytics
  is enabled first.

  Planned disconnects (`DisconnectReason.planned_values/0`: sleep, reboots,
  reconnects someone asked for, revoked keys, server restarts) are not
  counted, since the metric is about connectivity.
  """
  @spec disconnection_counts(pos_integer(), pos_integer(), pos_integer(), {pos_integer(), pos_integer()}) ::
          {non_neg_integer(), non_neg_integer()}
  def disconnection_counts(org_id, product_id, device_id, {first_seconds, second_seconds}) do
    now = DateTime.utc_now()
    first_cutoff = DateTime.shift(now, second: -first_seconds)
    second_cutoff = DateTime.shift(now, second: -second_seconds)
    widest = if DateTime.before?(first_cutoff, second_cutoff), do: first_cutoff, else: second_cutoff

    DeviceConnectionHistory
    |> where([dc], dc.org_id == ^org_id and dc.product_id == ^product_id and dc.device_id == ^device_id)
    |> where([dc], not is_nil(dc.disconnected_at))
    |> where([dc], dc.disconnected_reason not in ^planned_reasons())
    |> where([dc], dc.disconnected_at >= ^widest)
    |> select(
      [dc],
      {fragment("countIf(disconnected_at >= ?)", ^first_cutoff),
       fragment("countIf(disconnected_at >= ?)", ^second_cutoff)}
    )
    |> AnalyticsRepo.one(settings: [final: 1])
  end

  @doc """
  The devices in a product that disconnected often enough to reach a level
  of the "disconnects" built-in health metric, as `%{device_id => level}`:
  1 warning, 2 unhealthy.

  Judged as `NervesHub.Devices.HealthEvaluation` judges one device: a
  level engages when the count over its period reaches its threshold, and
  planned disconnects aren't counted (see `disconnection_counts/4`). Every
  other device is healthy on this metric, so it's left out. For previewing a
  change to a health profile before it's saved. One query; callers are
  expected to check that analytics is enabled first.
  """
  @spec fleet_disconnection_levels(pos_integer(), pos_integer(), %{
          warning_threshold: number(),
          warning_period_seconds: pos_integer(),
          alert_threshold: number(),
          alert_period_seconds: pos_integer()
        }) :: %{optional(pos_integer()) => 1 | 2}
  def fleet_disconnection_levels(org_id, product_id, metric) do
    now = DateTime.utc_now()
    warning_cutoff = DateTime.shift(now, second: -metric.warning_period_seconds)
    alert_cutoff = DateTime.shift(now, second: -metric.alert_period_seconds)
    widest = if DateTime.before?(warning_cutoff, alert_cutoff), do: warning_cutoff, else: alert_cutoff
    warning_threshold = :erlang.float(metric.warning_threshold)
    alert_threshold = :erlang.float(metric.alert_threshold)

    DeviceConnectionHistory
    |> where([dc], dc.org_id == ^org_id and dc.product_id == ^product_id)
    |> where([dc], not is_nil(dc.disconnected_at))
    |> where([dc], dc.disconnected_reason not in ^planned_reasons())
    |> where([dc], dc.disconnected_at >= ^widest)
    |> group_by([dc], dc.device_id)
    |> select(
      [dc],
      {dc.device_id,
       fragment(
         "multiIf(countIf(disconnected_at >= ?) >= ?, 2, countIf(disconnected_at >= ?) >= ?, 1, 0)",
         ^alert_cutoff,
         ^alert_threshold,
         ^warning_cutoff,
         ^warning_threshold
       )}
    )
    |> AnalyticsRepo.all(settings: [final: 1])
    |> Map.new()
    |> Map.reject(fn {_device_id, level} -> level == 0 end)
  end

  def flapping_connections(%Product{} = product) do
    DeviceConnectionHistory
    |> where([dc], dc.org_id == ^product.org_id and dc.product_id == ^product.id)
    |> where([dc], dc.established_at >= fragment("now() - INTERVAL 1 HOUR"))
    # A device that sleeps between reports connects every time it wakes; those
    # connections end as planned, and only the rest say anything about flapping.
    |> where([dc], dc.disconnected_reason not in ^planned_reasons())
    |> select([dc], %{device_id: dc.device_id, count: fragment("count() as count")})
    |> group_by([dc], dc.device_id)
    |> having([dc], fragment("count > 10"))
    |> order_by(desc: fragment("count"))
    |> AnalyticsRepo.all(settings: [final: 1])
    |> Devices.with_counts(product)
  end

  # How long before the first drop it reads a connection can have been
  # established. `device_connection_history` is partitioned by the day a
  # connection was established and keeps every one, so reading without a
  # lower bound would read a product's whole history.
  @drop_lookback_days 7

  @doc """
  The unplanned drops of a product's devices from `from` until `until`, by
  device ID: the times of each device's drops as Unix seconds, oldest first,
  and the network interface the last connection that dropped was on, as
  connection history names it (`""` where it wasn't known).

  A drop is a connection that ended without being planned
  (`DisconnectReason.planned_values/0`). Keeps each device's latest 5,000. A
  connection that held for over a week before it dropped isn't read, which
  keeps the read to the last few days of history. One query, for the flapping
  detector and the replay on its settings page; callers are expected to check
  that analytics is enabled first.
  """
  @spec unplanned_drops(Product.t(), DateTime.t(), DateTime.t()) :: %{
          pos_integer() => %{drops: [integer()], interface: String.t()}
        }
  def unplanned_drops(%Product{} = product, %DateTime{} = from, %DateTime{} = until) do
    established_from = DateTime.add(from, -@drop_lookback_days, :day)

    DeviceConnectionHistory
    |> where([dc], dc.org_id == ^product.org_id and dc.product_id == ^product.id)
    |> where([dc], dc.established_at >= ^established_from and dc.established_at <= ^until)
    |> where([dc], not is_nil(dc.disconnected_at) and dc.disconnected_at >= ^from and dc.disconnected_at <= ^until)
    |> where([dc], dc.disconnected_reason not in ^planned_reasons())
    |> group_by([dc], dc.device_id)
    |> select(
      [dc],
      {
        dc.device_id,
        # Each device's latest 5,000.
        fragment("arraySlice(arraySort(groupArray(toUnixTimestamp(assumeNotNull(?)))), -5000)", dc.disconnected_at),
        fragment("argMax(?, ?)", dc.network_interface, dc.disconnected_at)
      }
    )
    |> AnalyticsRepo.all(settings: [final: 1])
    |> Map.new(fn {device_id, drops, interface} -> {device_id, %{drops: drops, interface: interface}} end)
  end

  @doc """
  How many unplanned drops each of `device_ids` had from `from` until
  `until`, by device ID, leaving out the devices that had none.

  Drops as `unplanned_drops/3` reads them. One query; callers are expected to
  check that analytics is enabled first.
  """
  @spec unplanned_drop_counts(Product.t(), [pos_integer()], DateTime.t(), DateTime.t()) ::
          %{pos_integer() => pos_integer()}
  def unplanned_drop_counts(_product, [], _from, _until), do: %{}

  def unplanned_drop_counts(%Product{} = product, device_ids, %DateTime{} = from, %DateTime{} = until) do
    established_from = DateTime.add(from, -@drop_lookback_days, :day)

    DeviceConnectionHistory
    |> where([dc], dc.org_id == ^product.org_id and dc.product_id == ^product.id and dc.device_id in ^device_ids)
    |> where([dc], dc.established_at >= ^established_from and dc.established_at <= ^until)
    |> where([dc], not is_nil(dc.disconnected_at) and dc.disconnected_at >= ^from and dc.disconnected_at < ^until)
    |> where([dc], dc.disconnected_reason not in ^planned_reasons())
    |> group_by([dc], dc.device_id)
    |> select([dc], {dc.device_id, count()})
    |> AnalyticsRepo.all(settings: [final: 1])
    |> Map.new()
  end

  # As `device_connection_history` stores them.
  defp planned_reasons(), do: Enum.map(DisconnectReason.planned_values(), &Atom.to_string/1)
end
