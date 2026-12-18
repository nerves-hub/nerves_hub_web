defmodule NervesHub.ManagedDeployments.WorkflowPreview do
  @moduledoc """
  What a workflow would do with a set of devices as they are now, for the
  workflow builder: how many devices each step would cover, and about how
  long a release would take to walk through the steps.

  It's an estimate. Which devices a step claims is decided as the release
  reaches it, from the devices connected then (see `Workflows`), where this
  counts every device as if it were online, and takes a step's devices
  evenly from everything it matches. The devices are read once, rolled up by
  their tags and the interface each last connected over (a `fleet`), so
  working the counts out again on every edit reads nothing.

  A step covers what `Workflows` would have it cover: devices with every tag
  it lists, on one of the interfaces it lists, that an earlier step hasn't
  taken, up to its limit or its share (`Workflows.share/2`). A device that
  has never connected is matched by no update step, as a step only matches
  devices with a connection, and is left to the last one.
  """

  import Ecto.Query

  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceUpdateAttempt
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.WorkflowDraft
  alias NervesHub.ManagedDeployments.Workflows
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  @typedoc """
  Devices with the same tags on the same interface. `interface` is `nil` for
  devices that have never connected.
  """
  @type bucket :: %{tags: MapSet.t(String.t()), interface: atom() | nil, count: number()}

  @type fleet :: %{total: non_neg_integer(), buckets: [bucket()]}

  @typedoc """
  What a step would do: the devices it would cover (or for a watch, watch),
  and for an update step, the devices it matches and the devices earlier
  steps left it to match from.
  """
  @type count :: %{devices: non_neg_integer(), matching: non_neg_integer(), left: non_neg_integer()}

  # Tags are free text, so a group whose devices each carry their own could
  # have as many combinations as devices. The biggest are what decide a
  # step's count; the rest are counted, but as matching no tags.
  @bucket_limit 2_000

  # How far back updates say how long one takes now.
  @history_days 90

  # Until a group or its product has updated a device, an update is taken to
  # take this long.
  @assumed_update_seconds 5 * 60

  @doc """
  A deployment group's devices, rolled up for `counts/2`.
  """
  @spec fleet(DeploymentGroup.t()) :: fleet()
  def fleet(%DeploymentGroup{id: id}) do
    Device
    |> from(as: :device)
    |> where([device: d], d.deployment_id == ^id)
    |> rolled_up()
  end

  @doc """
  The devices a new group would start with: those in `product` that are in
  no group, report their firmware, and match as a group's conditions match a
  device when it connects (`ManagedDeployments.matching_deployment_groups/2`),
  rolled up for `counts/2`.

  Options:

    * `:match` - `:all` (the default) for devices carrying every one of
      `tags`, `:any` for those carrying one
    * `:platform` and `:architecture` - the firmware's, when it's been picked
    * `:version` - a version requirement, which a device's firmware version
      has to meet. One that doesn't parse is left out, as the form refuses it.
  """
  @spec unassigned_fleet(Product.t(), [String.t()], keyword()) :: fleet()
  def unassigned_fleet(%Product{id: product_id}, tags, opts \\ []) do
    Device
    |> from(as: :device)
    |> where([device: d], d.product_id == ^product_id and is_nil(d.deployment_id))
    |> where([device: d], not is_nil(d.firmware_metadata))
    |> where_tagged(tags, Keyword.get(opts, :match, :all))
    |> where_firmware("platform", opts[:platform])
    |> where_firmware("architecture", opts[:architecture])
    |> where_version(opts[:version])
    |> rolled_up()
  end

  defp where_firmware(query, _key, value) when value in [nil, ""], do: query

  defp where_firmware(query, key, value),
    do: where(query, [device: d], fragment("?->>?", d.firmware_metadata, ^key) == ^value)

  # Semantic versions can't be compared in SQL, so this reads the versions
  # the devices run and keeps those that meet the requirement.
  defp where_version(query, requirement) when requirement in [nil, ""], do: query

  defp where_version(query, requirement) do
    case Version.parse_requirement(requirement) do
      {:ok, requirement} ->
        versions =
          query
          |> where([device: d], is_nil(d.deleted_at))
          |> distinct(true)
          |> select([device: d], fragment("?->>'version'", d.firmware_metadata))
          |> Repo.all()
          |> Enum.filter(&meets?(&1, requirement))

        where(query, [device: d], fragment("?->>'version'", d.firmware_metadata) in ^versions)

      :error ->
        query
    end
  end

  defp meets?(version, requirement) do
    case is_binary(version) && Version.parse(version) do
      {:ok, version} -> Version.match?(version, requirement)
      _unparsed -> false
    end
  end

  defp where_tagged(query, [], _match), do: query
  defp where_tagged(query, tags, :any), do: where(query, [device: d], fragment("? && ?", d.tags, ^tags))
  defp where_tagged(query, tags, _all), do: where(query, [device: d], fragment("? @> ?", d.tags, ^tags))

  defp rolled_up(query) do
    query = where(query, [device: d], is_nil(d.deleted_at))

    rows =
      query
      |> join(:left, [device: d], lc in assoc(d, :latest_connection), as: :latest_connection)
      |> group_by([device: d, latest_connection: lc], [d.tags, lc.network_interface, is_nil(lc.id)])
      |> order_by([], desc: fragment("count(*)"))
      |> limit(@bucket_limit)
      |> select([device: d, latest_connection: lc], {d.tags, lc.network_interface, is_nil(lc.id), count()})
      |> Repo.all()

    total = Repo.aggregate(query, :count)

    buckets =
      for {tags, interface, never_connected?, count} <- rows do
        %{tags: MapSet.new(tags || []), interface: if(!never_connected?, do: interface || :unknown), count: count}
      end

    counted = buckets |> Enum.map(& &1.count) |> Enum.sum()

    rest =
      if total > counted,
        do: [%{tags: MapSet.new(), interface: :untagged, count: total - counted}],
        else: []

    %{total: total, buckets: buckets ++ rest}
  end

  @doc """
  What each step of a draft would do with `fleet`'s devices, in step order.
  """
  @spec counts([WorkflowDraft.step()], fleet()) :: [count()]
  def counts(steps, %{buckets: buckets}) do
    buckets = Enum.map(buckets, &Map.update!(&1, :count, fn count -> count * 1.0 end))

    {counts, _state} =
      Enum.map_reduce(steps, %{left: buckets, updated: []}, fn step, state ->
        count_step(WorkflowDraft.kind(step), step, state)
      end)

    counts
  end

  defp count_step(:update, step, state) do
    conditions = Map.get(step, "matching_conditions")
    {matching, others} = Enum.split_with(state.left, &matches?(&1, conditions))

    available = sum(matching)
    taken = min(cap(conditions, round(available)), available)
    ratio = if available > 0, do: (available - taken) / available, else: 1.0
    left = Enum.map(matching, &%{&1 | count: &1.count * ratio}) ++ others

    count = %{devices: round(taken), matching: round(available), left: round(sum(state.left))}
    {count, %{state | left: left, updated: state.updated ++ [round(taken)]}}
  end

  defp count_step(:monitor, step, state) do
    watched =
      if step["watch"] == "previous_step",
        do: List.last(state.updated, 0),
        else: Enum.sum(state.updated)

    {%{devices: watched, matching: watched, left: round(sum(state.left))}, state}
  end

  defp count_step(:catch_all, _step, state) do
    left = round(sum(state.left))
    {%{devices: left, matching: left, left: left}, %{state | left: Enum.map(state.left, &%{&1 | count: 0.0})}}
  end

  defp count_step(_kind, _step, state) do
    {%{devices: 0, matching: 0, left: round(sum(state.left))}, state}
  end

  defp sum(buckets), do: buckets |> Enum.map(& &1.count) |> Enum.sum()

  # Only a device with a connection matches an update step, whatever its
  # conditions, and the devices beyond the biggest combinations of tags
  # match only a step that names none.
  defp matches?(%{interface: nil}, _conditions), do: false
  defp matches?(%{interface: :untagged}, conditions), do: tags(conditions) == [] and interfaces(conditions) == []

  defp matches?(bucket, conditions) do
    MapSet.subset?(MapSet.new(tags(conditions)), bucket.tags) and
      (interfaces(conditions) == [] or to_string(bucket.interface) in interfaces(conditions))
  end

  defp tags(conditions) when is_map(conditions), do: list(conditions["tags"])
  defp tags(_conditions), do: []

  defp interfaces(conditions) when is_map(conditions), do: list(conditions["network_interfaces"])
  defp interfaces(_conditions), do: []

  defp list(value) when is_list(value), do: Enum.filter(value, &is_binary/1)
  defp list(_value), do: []

  # Conditions that say nothing of a limit get the 10 they've always had,
  # and a step without conditions covers everything it matches.
  defp cap(nil, available), do: available
  defp cap(%{"match_percent" => percent}, available) when is_integer(percent), do: Workflows.share(available, percent)
  defp cap(%{"match_limit" => limit}, _available) when is_integer(limit), do: limit
  defp cap(%{"match_limit" => nil}, available), do: available
  defp cap(conditions, _available) when is_map(conditions) and not is_map_key(conditions, "match_limit"), do: 10
  defp cap(_conditions, available), do: available

  @doc """
  About how long an update takes in `deployment_group`, in seconds, from
  being sent to the device coming back on the new firmware: the median of
  the group's successful updates in the last #{@history_days} days, or its
  product's, or an assumed #{div(@assumed_update_seconds, 60)} minutes for a
  product that has updated nothing yet. The second element says which.
  """
  @spec typical_update(DeploymentGroup.t() | Product.t()) :: {pos_integer(), :group | :product | :assumed}
  def typical_update(%DeploymentGroup{id: id, product_id: product_id}) do
    case median_update(where(DeviceUpdateAttempt, [a], a.deployment_id == ^id)) do
      nil -> typical_update(%Product{id: product_id})
      seconds -> {seconds, :group}
    end
  end

  def typical_update(%Product{id: id}) do
    case median_update(where(DeviceUpdateAttempt, [a], a.product_id == ^id)) do
      nil -> {@assumed_update_seconds, :assumed}
      seconds -> {seconds, :product}
    end
  end

  defp median_update(query) do
    since = DateTime.add(DateTime.utc_now(), -@history_days, :day)

    query
    |> where([a], a.status == :succeeded and a.ended_at >= ^since and a.ended_at > a.inserted_at)
    |> select(
      [a],
      fragment(
        "percentile_disc(0.5) WITHIN GROUP (ORDER BY EXTRACT(EPOCH FROM (? - ?))::integer)",
        a.ended_at,
        a.inserted_at
      )
    )
    |> Repo.one()
    |> case do
      seconds when is_integer(seconds) and seconds > 0 -> seconds
      _none -> nil
    end
  end

  @doc """
  About how many minutes each step of a draft would take with its `counts`,
  at `update_seconds` an update: an update step's devices in batches of
  however many it updates at once, a watch for as long as it watches. Nil for
  a step that waits on a person, whose time isn't known.
  """
  @spec step_minutes([WorkflowDraft.step()], [count()], pos_integer()) :: [non_neg_integer() | nil]
  def step_minutes(steps, counts, update_seconds) do
    steps
    |> Enum.zip(counts)
    |> Enum.map(fn {step, count} -> minutes(WorkflowDraft.kind(step), step, count, update_seconds) end)
  end

  defp minutes(kind, step, %{devices: devices}, update_seconds) when kind in [:update, :catch_all] do
    at_once = step |> Map.get("concurrent_updates", 10) |> positive(10)
    batches = div(devices + at_once - 1, at_once)

    div(batches * update_seconds + 59, 60)
  end

  defp minutes(:monitor, step, _count, _update_seconds), do: positive(step["duration_minutes"], 0)
  defp minutes(:approval, _step, _count, _update_seconds), do: nil
  defp minutes(_kind, _step, _count, _update_seconds), do: 0

  defp positive(n, _default) when is_integer(n) and n > 0, do: n
  defp positive(_n, default), do: default
end
