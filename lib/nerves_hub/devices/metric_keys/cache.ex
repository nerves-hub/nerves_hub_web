defmodule NervesHub.Devices.MetricKeys.Cache do
  @moduledoc """
  Each product's metric names, as `NervesHub.Devices.MetricKeys` last read or
  wrote them on this node, keyed by product id.

  A product's devices are handled on every node, so each node keeps its own
  entry for a product and none of them is the whole truth for long: another
  node may admit a name after this one read the table. `MetricKeys` allows for
  that, settling any name an entry lacks against the table under a lock, so an
  entry only ever saves a query, never decides one wrongly. Reading the table
  is then something a product costs a node about once an hour rather than once
  a report.

  An entry lasts an hour from when it was last written. That bounds how long a
  node goes without reading names another node admitted, and a swept table
  keeps only the products the node has heard from lately. Entries are read
  straight out of ETS by the calling process, so a read costs no message and
  serialises against nothing.

  Nothing here has to survive a restart: an entry is derivable from the table
  at any moment, so an empty cache costs a query per product.
  """

  use GenServer

  @table __MODULE__
  @ttl_ms to_timeout(hour: 1)
  @sweep_interval_ms to_timeout(minute: 5)

  @typedoc "Each name the product holds, with the day a device last reported it."
  @type names() :: %{optional(String.t()) => Date.t()}

  @doc """
  The cached names for `product_id`, or `fun.()`, stored under it and returned.
  """
  @spec fetch(pos_integer(), (-> names())) :: names()
  def fetch(product_id, fun) do
    now = System.monotonic_time(:millisecond)

    case lookup(product_id) do
      [{^product_id, names, expires_at}] when expires_at > now ->
        names

      _miss_or_expired ->
        names = fun.()
        :ok = put(product_id, names)
        names
    end
  end

  @doc "Store `names` for `product_id`, for another hour."
  @spec put(pos_integer(), names()) :: :ok
  def put(product_id, names) do
    true = :ets.insert(@table, {product_id, names, System.monotonic_time(:millisecond) + @ttl_ms})
    :ok
  rescue
    # The table exists only once the cache has started. Without it every read
    # is a miss, which is a slower answer rather than a wrong one.
    ArgumentError -> :ok
  end

  @doc """
  Forget `product_id`, so its next report reads the table.

  For tests, which stand in for another node: one that has never seen the
  product, or one whose entry is behind the table.
  """
  @spec delete(pos_integer()) :: :ok
  def delete(product_id) do
    true = :ets.delete(@table, product_id)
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

  defp lookup(product_id) do
    :ets.lookup(@table, product_id)
  rescue
    ArgumentError -> []
  end

  defp schedule_sweep(), do: Process.send_after(self(), :sweep, @sweep_interval_ms)
end
