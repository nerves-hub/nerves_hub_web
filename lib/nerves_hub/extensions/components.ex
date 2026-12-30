defmodule NervesHub.Extensions.Components do
  @moduledoc """
  The things a device is connected to, sent by the device as one set, and
  what they measure and what state they're in.

      server -> device   components:sync      %{} | %{"refresh" => true}
      device -> server   components:snapshot  %{"components" => [
                           %{"namespace" => "zigbee", "vendor" => "1286", "model" => "SNZB-02D",
                             "serial" => "00:12:4b:00:2a:3f:91:c7", ..},
                           ..
                         ]}

  and, for the components that have them, readings and state changes. A
  snapshot entry may carry `"state" => %{name => value}` too:

      device -> server   components:readings  %{"reports" => [
                           %{"namespace" => "zigbee", "serial" => "..", "timestamp" => "..",
                             "metrics" => %{"temperature" => -18.9}},
                           ..
                         ]}
      device -> server   components:state     %{"namespace" => "zwave", "serial" => "..",
                                                "state" => "lock", "value" => "unlocked", ..}

  and updates to what components hold:

      server -> device   components:target_versions          %{"artifacts" => [..]}
      device -> server   components:update_status            %{"update_id" => "..", "serial" => "..",
                                                               "status" => "installing", ..}
      device -> server   components:request_target_versions  %{}

  docs/components.md is the contract for client authors,
  `NervesHub.Devices.Components` is where a snapshot is read and stored, and
  `NervesHub.ComponentUpdates` decides what a device is sent and keeps how
  its updates are going.

  ## When the list is sent

  As the extension attaches (at most three times a minute, however often the
  device joins), when the device asks (at most once a minute), and at once when
  a person sends it a version by hand. Also when its deployment group gets a
  release without new firmware or is resumed, and when its updates are turned
  back on. Those can reach many devices at once, so each waits up to
  `target_versions_window_ms/0` first, as health checks after a deploy do
  (`NervesHub.Extensions.Jitter`).

  ## Why only a set

  The inventory has no per-component events. Components change rarely, a
  set is cheap to send whole, and a set can't drift: a missed "removed" event
  would leave a component listed for ever. The platform asks for the set when
  the extension attaches, and the device sends it again whenever anything in
  it changes.

  ## Rate limit

  One snapshot every ten seconds, with a burst of three, in a bucket of its
  own. A snapshot can be 500 rows to compare.

  A dropped snapshot can't simply be forgotten, since the next one may be a
  long way off. So a denied snapshot schedules a `sync`, and the device's answer
  carries whatever the dropped one said. One is scheduled however many are
  denied.

  Readings have a bucket of their own, a message a second with a burst of
  five, as `NervesHub.Extensions.Metrics` does: a dropped message is a gap in
  a chart, and the next one carries on. State changes have another, five a
  second with a burst of twenty. A dropped change would leave the wrong state
  shown, so it schedules the same `sync` a dropped snapshot does, and the
  snapshot carries the state.

  Progress in `components:update_status` has a bucket of five a second, with a
  burst of twenty, and is dropped over it. `installed`, `retrying` and
  `failed`, which the device is told never to drop, have a bucket of their
  own, ten a second with a burst as big as the most components a device can
  have stored, so a device sending each once never reaches it.

  ## Components the platform hasn't been told about

  A reading or state change for a component no snapshot has listed is
  ignored, and the platform asks for the set, at most once every thirty
  seconds, so the next one is stored.
  """

  @behaviour NervesHub.Extensions

  alias NervesHub.ComponentUpdates
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Components, as: Store
  alias NervesHub.Extensions.Jitter
  alias NervesHub.Extensions.State
  alias NervesHub.RateLimit.Components, as: RateLimit

  require Logger

  # Hammer refills whole tokens per second, so ten seconds a snapshot is a
  # token a second at ten tokens a snapshot, and a burst of three is thirty.
  @rate_limit_tokens_per_sec 1
  @rate_limit_max_capacity 30
  @rate_limit_token_cost 10

  @readings_tokens_per_sec 1
  @readings_max_capacity 5

  @state_tokens_per_sec 5
  @state_max_capacity 20

  @progress_tokens_per_sec 5
  @progress_max_capacity 20

  # Statuses a device never drops; the burst is `Store.max_stored/0`.
  @kept_status_tokens_per_sec 10

  # Three lists a minute as the extension attaches, a token a second at twenty
  # a list. Joining the channel again starts the extension's state afresh, so
  # this is counted per device, not per join.
  @attach_tokens_per_sec 1
  @attach_max_capacity 60
  @attach_token_cost 20

  # One request for the list a minute: a token a second at sixty a request.
  @request_tokens_per_sec 1
  @request_max_capacity 60
  @request_token_cost 60

  # How far a group's devices are spread out being sent their list after a
  # release or a resume.
  @target_versions_window_ms to_timeout(second: 30)

  # How often an unknown component may cost the device a sync.
  @unknown_sync_interval_ms to_timeout(second: 30)

  # Long enough for the bucket to have refilled by the time the device answers.
  @resync_delay_ms to_timeout(second: 30)

  @doc "How long after a denied snapshot the platform asks for the set again."
  def resync_delay_ms(), do: @resync_delay_ms

  @doc "How long after a release or a resume a device may wait to be sent its list."
  def target_versions_window_ms(), do: @target_versions_window_ms

  @impl NervesHub.Extensions
  def description() do
    """
    What the device is connected to, such as microcontrollers, Zigbee and Z-Wave nodes, and USB peripherals.
    """
  end

  @impl NervesHub.Extensions
  def enabled?(), do: true

  @impl NervesHub.Extensions
  def attach(state) do
    state =
      state
      |> State.assign(:resync_pending, false)
      |> State.assign(:target_versions_pending, false)

    # The list is read in `handle_info/2`, where a failure to read it is
    # caught rather than taking the channel down as it attaches.
    list = if allow_attach?(state.device_info), do: [{:tick, :push_target_versions}], else: []

    {state, [{:push, "components:sync", %{}} | list]}
  end

  @impl NervesHub.Extensions
  def detach(state) do
    state =
      state
      |> State.assign(:resync_pending, false)
      |> State.assign(:target_versions_pending, false)

    {state, [{:cancel_timer, :resync}, {:cancel_timer, :push_target_versions}]}
  end

  @impl NervesHub.Extensions
  def handle_in("snapshot", %{"components" => components}, state) do
    now = DateTime.utc_now()

    with {:ok, entries} <- Store.parse(components, now),
         true <- allow?(state.device_info) do
      :ok = Store.sync_snapshot(state.device_info, entries, now)
      :ok = ComponentUpdates.settle(state.device_info, entries)

      # The device has just said everything a scheduled sync would ask for.
      cancel_resync(state)
    else
      {:error, reason} ->
        Logger.warning(
          "device #{state.device_info.device_id} sent a components snapshot that was rejected (#{reason}): #{inspect(components, limit: 5)}"
        )

        {state, []}

      false ->
        schedule_resync(state)
    end
  end

  def handle_in("readings", %{"reports" => reports}, state) when is_list(reports) do
    if reports != [] and allow_readings?(state.device_info) do
      %{unknown: unknown} = Store.record_readings(state.device_info, Store.parse_readings(reports))
      sync_for_unknown(state, unknown)
    else
      {state, []}
    end
  end

  def handle_in("state", change, state) when is_map(change) do
    with true <- allow_state?(state.device_info),
         :ok <- Store.record_state(state.device_info, change) do
      {state, []}
    else
      false ->
        schedule_resync(state)

      {:error, :unknown_component} ->
        sync_for_unknown(state, 1)

      {:error, reason} ->
        Logger.warning(
          "device #{state.device_info.device_id} sent a components state change that was rejected (#{reason}): #{inspect(change, limit: 5)}"
        )

        {state, []}
    end
  end

  def handle_in("update_status", payload, state) when is_map(payload) do
    if allow_status?(state.device_info, payload) do
      case ComponentUpdates.record_status(state.device_info, payload) do
        {:error, reason} ->
          Logger.warning(
            "device #{state.device_info.device_id} sent a components update status that was rejected (#{reason}): #{inspect(payload, limit: 5)}"
          )

        _recorded_or_ignored ->
          :ok
      end
    end

    {state, []}
  end

  def handle_in("request_target_versions", _payload, state) do
    if allow_request?(state.device_info) do
      {state, target_versions(state)}
    else
      {state, []}
    end
  end

  # Something the contract doesn't have. Worth a log line and not worth a
  # crash, and not worth a token either: nothing was going to be written.
  def handle_in(event, payload, state) do
    Logger.warning(
      "device #{state.device_info.device_id} sent components #{event}, which the contract doesn't define: #{inspect(payload, limit: 5)}"
    )

    {state, []}
  end

  @impl NervesHub.Extensions
  def handle_info(:resync, state) do
    # The timer is an interval under the hood; this is its only firing.
    {State.assign(state, :resync_pending, false), [{:cancel_timer, :resync}, {:push, "components:sync", %{}}]}
  end

  # A person asked, from the web UI, for the device to look again.
  def handle_info(:refresh, state) do
    {state, [{:push, "components:sync", %{"refresh" => true}}]}
  end

  # The device's deployment group got a release without new firmware or was
  # resumed, its updates were turned back on, or a person retried its failed
  # updates. Many devices hear it at once, so each waits a moment, and one wait
  # covers however many arrive meanwhile.
  def handle_info(:send_target_versions, state) do
    if State.get(state, :target_versions_pending) do
      {state, []}
    else
      delay = Jitter.first_check_delay(@target_versions_window_ms)
      {State.assign(state, :target_versions_pending, true), [{:send_after, :push_target_versions, delay}]}
    end
  end

  # That wait is over, or a person sent the device a version by hand.
  def handle_info(:push_target_versions, state) do
    {State.assign(state, :target_versions_pending, false), target_versions(state)}
  end

  def handle_info(_msg, state), do: {state, []}

  defp target_versions(state) do
    case ComponentUpdates.target_versions(state.device_info.device_id) do
      {:ok, artifacts} -> [{:push, "components:target_versions", %{"artifacts" => artifacts}}]
      :none -> []
    end
  end

  @doc "Whether this device may send a snapshot now."
  @spec allow?(DeviceInfo.t()) :: boolean()
  def allow?(%DeviceInfo{} = device_info) do
    case RateLimit.hit(
           "components_device_#{device_info.device_id}",
           @rate_limit_tokens_per_sec,
           @rate_limit_max_capacity,
           @rate_limit_token_cost
         ) do
      {:allow, _count} -> true
      {:deny, _ms} -> false
    end
  end

  @doc "Whether this device may send a `components:readings` message now."
  @spec allow_readings?(DeviceInfo.t()) :: boolean()
  def allow_readings?(%DeviceInfo{} = device_info) do
    hit("components_readings_device_#{device_info.device_id}", @readings_tokens_per_sec, @readings_max_capacity)
  end

  @doc "Whether this device may send a `components:state` change now."
  @spec allow_state?(DeviceInfo.t()) :: boolean()
  def allow_state?(%DeviceInfo{} = device_info) do
    hit("components_state_device_#{device_info.device_id}", @state_tokens_per_sec, @state_max_capacity)
  end

  @doc """
  Whether this device's `components:update_status` is recorded now, from the
  bucket for progress or the one for the statuses a device never drops.
  """
  @spec allow_status?(DeviceInfo.t(), map()) :: boolean()
  def allow_status?(%DeviceInfo{} = device_info, payload) do
    if ComponentUpdates.progress?(payload) do
      hit("components_status_device_#{device_info.device_id}", @progress_tokens_per_sec, @progress_max_capacity)
    else
      hit("components_kept_status_device_#{device_info.device_id}", @kept_status_tokens_per_sec, Store.max_stored())
    end
  end

  @doc "Whether this device is sent its list as the extension attaches now."
  @spec allow_attach?(DeviceInfo.t()) :: boolean()
  def allow_attach?(%DeviceInfo{} = device_info) do
    hit(
      "components_attach_device_#{device_info.device_id}",
      @attach_tokens_per_sec,
      @attach_max_capacity,
      @attach_token_cost
    )
  end

  @doc "Whether this device's `components:request_target_versions` is answered now."
  @spec allow_request?(DeviceInfo.t()) :: boolean()
  def allow_request?(%DeviceInfo{} = device_info) do
    hit(
      "components_request_device_#{device_info.device_id}",
      @request_tokens_per_sec,
      @request_max_capacity,
      @request_token_cost
    )
  end

  defp hit(key, tokens_per_sec, max_capacity, cost \\ 1) do
    case RateLimit.hit(key, tokens_per_sec, max_capacity, cost) do
      {:allow, _count} -> true
      {:deny, _ms} -> false
    end
  end

  # Asks for the set straight away, unless it was asked for in the last thirty
  # seconds: a device sending readings every second for a component it forgot
  # to list shouldn't be asked every second.
  defp sync_for_unknown(state, 0), do: {state, []}

  defp sync_for_unknown(state, _unknown) do
    now = System.monotonic_time(:millisecond)
    last = State.get(state, :unknown_synced_at)

    if last && now - last < @unknown_sync_interval_ms do
      {state, []}
    else
      {State.assign(state, :unknown_synced_at, now), [{:push, "components:sync", %{}}]}
    end
  end

  defp schedule_resync(state) do
    if State.get(state, :resync_pending) do
      {state, []}
    else
      {State.assign(state, :resync_pending, true), [{:start_timer, :resync, @resync_delay_ms}]}
    end
  end

  defp cancel_resync(state) do
    if State.get(state, :resync_pending) do
      {State.assign(state, :resync_pending, false), [{:cancel_timer, :resync}]}
    else
      {state, []}
    end
  end
end
