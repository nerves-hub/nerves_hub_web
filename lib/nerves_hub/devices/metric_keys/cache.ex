defmodule NervesHub.Devices.MetricKeys.Cache do
  @moduledoc """
  Each device's metric names, as `NervesHub.Devices.MetricKeys` last read or
  wrote them, keyed by device id.

  A device's messages are handled on one node at a time
  (`NervesHub.DeviceLink.Dispatcher.Remote` routes them on the device, and
  `NervesHub.DeviceLink.Dispatcher.Local` runs them where its socket is), so
  the entries on a node are those of the devices it is handling, and each is
  current for as long as the device stays. Reading the table is then something
  a device costs once an hour rather than once a report.

  An entry lasts an hour from when it was last written. That bounds how far
  behind a node can be about a device whose messages have moved elsewhere and
  come back, and a swept table keeps only the devices the node has heard from
  lately. Entries are read straight out of ETS by the calling process, so a
  read costs no message and serialises against nothing.

  Nothing here has to survive a restart or a device moving between nodes: an
  entry is derivable from the table at any moment, so an empty cache costs a
  query per device.
  """

  use GenServer

  @table __MODULE__
  @ttl_ms to_timeout(hour: 1)
  @sweep_interval_ms to_timeout(minute: 5)

  @typedoc "Each name the device holds, with the day it last reported it."
  @type names() :: %{optional(String.t()) => Date.t()}

  @doc """
  The cached names for `device_id`, or `fun.()`, stored under it and returned.
  """
  @spec fetch(pos_integer(), (-> names())) :: names()
  def fetch(device_id, fun) do
    now = System.monotonic_time(:millisecond)

    case lookup(device_id) do
      [{^device_id, names, expires_at}] when expires_at > now ->
        names

      _miss_or_expired ->
        names = fun.()
        :ok = put(device_id, names)
        names
    end
  end

  @doc "Store `names` for `device_id`, for another hour."
  @spec put(pos_integer(), names()) :: :ok
  def put(device_id, names) do
    true = :ets.insert(@table, {device_id, names, System.monotonic_time(:millisecond) + @ttl_ms})
    :ok
  rescue
    # The table exists only once the cache has started. Without it every read
    # is a miss, which is a slower answer rather than a wrong one.
    ArgumentError -> :ok
  end

  @doc """
  Forget `device_id`, so its next report reads the table.

  For tests, which stand in for a device whose messages have moved to a node
  that has never seen it.
  """
  @spec delete(pos_integer()) :: :ok
  def delete(device_id) do
    true = :ets.delete(@table, device_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(_opts) do
    _ =
      :ets.new(@table, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])

    _ = schedule_sweep()

    {:ok, %{}}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    now = System.monotonic_time(:millisecond)
    _deleted = :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}])
    _ = schedule_sweep()

    {:noreply, state}
  end

  # This process owns a table and nothing else; an unrecognised message is not
  # a reason to drop it.
  def handle_info(_message, state), do: {:noreply, state}

  defp lookup(device_id) do
    :ets.lookup(@table, device_id)
  rescue
    ArgumentError -> []
  end

  defp schedule_sweep(), do: Process.send_after(self(), :sweep, @sweep_interval_ms)
end
