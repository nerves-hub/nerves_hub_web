defmodule NervesHub.ManagedDeployments do
  import Ecto.Query

  alias Ecto.Changeset
  alias NervesHub.Accounts.User
  alias NervesHub.Archives.Archive
  alias NervesHub.AuditLogs
  alias NervesHub.AuditLogs.DeploymentGroupTemplates
  alias NervesHub.AuditLogs.DeviceTemplates
  alias NervesHub.DeploymentOrchestratorEvents
  alias NervesHub.Devices.Deployments
  alias NervesHub.Devices.Device
  alias NervesHub.Filtering, as: CommonFiltering
  alias NervesHub.Firmwares
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.Firmwares.FirmwareDelta
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.ManagedDeployments.DeploymentWorkflowStep
  alias NervesHub.ManagedDeployments.Orchestrator
  alias NervesHub.ManagedDeployments.WorkflowEvents
  alias NervesHub.Products.ApiKey
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias Phoenix.Channel.Server, as: PhoenixChannelServer

  require Logger

  @spec should_run_orchestrator() :: [DeploymentGroup.t()]
  def should_run_orchestrator() do
    full_deployment_group_query()
    |> where(is_active: true)
    |> Repo.all()
  end

  @spec filter(Product.t(), map()) :: {[DeploymentGroup.t()], Flop.Meta.t()}
  def filter(product, opts \\ %{}) do
    base_query =
      DeploymentGroup
      |> from(as: :deployment_group)
      |> join_counts()
      |> join_current_release(true)

    CommonFiltering.filter(
      base_query,
      product,
      opts
    )
  end

  @spec get_deployment_groups_by_product(Product.t()) :: [DeploymentGroup.t()]
  def get_deployment_groups_by_product(%Product{id: product_id}) do
    DeploymentGroup
    |> from(as: :deployment_group)
    |> join(:left, [deployment_group: d], p in assoc(d, :product), as: :product)
    |> join_current_release(true)
    |> join_counts()
    |> preload([product: product], product: product)
    |> order_by(:name)
    |> where([deployment_group: d], d.product_id == ^product_id)
    |> Repo.all()
  end

  @doc """
  The active deployment groups in `product` whose tag conditions `tags`
  satisfy, ordered by name.

  Only tags are compared, for a device that hasn't connected yet: once it
  connects it still has to run firmware for the group's platform and
  architecture to join (see `matching_deployment_groups/2`). A group with no
  tag conditions, which any device satisfies, isn't listed, and nor is one
  that has locked its membership.
  """
  @spec deployment_groups_matching_tags(Product.t(), [String.t()]) :: [DeploymentGroup.t()]
  def deployment_groups_matching_tags(_product, []), do: []

  def deployment_groups_matching_tags(%Product{id: product_id}, tags) do
    DeploymentGroup
    |> where([d], d.product_id == ^product_id and d.is_active and not d.lock_device_membership)
    |> order_by(:name)
    |> Repo.all()
    |> Enum.filter(&tags_satisfy?(&1.conditions, tags))
  end

  defp tags_satisfy?(%{tags: []}, _tags), do: false
  defp tags_satisfy?(%{tag_operator: :or, tags: group_tags}, tags), do: Enum.any?(group_tags, &(&1 in tags))
  defp tags_satisfy?(%{tags: group_tags}, tags), do: Enum.all?(group_tags, &(&1 in tags))

  @doc """
  How many deployment groups each of the given products has. A product with
  none is left out of the map.
  """
  @spec count_by_product([pos_integer()]) :: %{pos_integer() => pos_integer()}
  def count_by_product([]), do: %{}

  def count_by_product(product_ids) when is_list(product_ids) do
    DeploymentGroup
    |> where([d], d.product_id in ^product_ids)
    |> group_by([d], d.product_id)
    |> select([d], {d.product_id, count(d.id)})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  The deployment group names for a product, sorted.
  """
  def deployment_group_names(product_id) do
    DeploymentGroup
    |> where([d], d.product_id == ^product_id)
    |> order_by([d], asc: d.name)
    |> select([d], d.name)
    |> Repo.all()
  end

  @doc """
  The deployment groups for a product with the given ids, sorted by name.

  Scoped to the product so an id from elsewhere resolves to nothing, and tolerant
  of ids that no longer exist: a caller holding stored ids (a script run's
  filter, say) can have outlived the groups it named.
  """
  @spec get_deployment_groups_by_ids(Product.t(), [integer()]) :: [DeploymentGroup.t()]
  def get_deployment_groups_by_ids(_product, []), do: []

  def get_deployment_groups_by_ids(%Product{id: product_id}, ids) when is_list(ids) do
    DeploymentGroup
    |> where([d], d.product_id == ^product_id)
    |> where([d], d.id in ^ids)
    |> order_by([d], asc: d.name)
    |> Repo.all()
  end

  @spec get_device_counts_by_product(Product.t()) :: %{integer() => integer()}
  def get_device_counts_by_product(%Product{id: product_id}) do
    Device
    |> select([d], {d.deployment_id, count(d.id)})
    |> where([d], d.product_id == ^product_id)
    |> group_by([d], d.deployment_id)
    |> Repo.exclude_deleted()
    |> Repo.all()
    |> Map.new()
  end

  @spec get_device_count(DeploymentGroup.t()) :: non_neg_integer()
  def get_device_count(%DeploymentGroup{id: id}) do
    Device
    |> where([d], d.deployment_id == ^id)
    |> Repo.exclude_deleted()
    |> Repo.aggregate(:count)
  end

  @spec get_deployment_group(DeploymentGroup.t() | Device.t() | integer()) ::
          {:ok, DeploymentGroup.t()} | {:error, :not_found}
  def get_deployment_group(%DeploymentGroup{id: id}), do: get_deployment_group(id)

  def get_deployment_group(%Device{deployment_id: deployment_id}), do: get_deployment_group(deployment_id)

  def get_deployment_group(deployment_id) do
    full_deployment_group_query()
    |> where([d], d.id == ^deployment_id)
    |> Repo.fetch()
  end

  defp full_deployment_group_query() do
    DeploymentGroup
    |> from(as: :deployment_group)
    |> join(:left, [deployment_group: dg], p in assoc(dg, :product), as: :product)
    |> join(:left, [deployment_group: dg], o in assoc(dg, :org), as: :org)
    |> join_current_release(true)
    |> preload([product: p, org: o], product: p, org: o)
  end

  @spec get_by_product_and_name!(Product.t(), String.t(), boolean()) :: DeploymentGroup.t()
  def get_by_product_and_name!(product, name, with_device_count \\ false)

  def get_by_product_and_name!(product, name, true) do
    product
    |> by_product_query()
    |> where(name: ^name)
    |> with_device_count()
    |> Repo.one!()
  end

  def get_by_product_and_name!(product, name, false) do
    product
    |> by_product_query()
    |> where(name: ^name)
    |> Repo.one!()
  end

  @doc """
  The group with `id` in `product`, loaded as `get_by_product_and_name!/3`
  loads it with its device count. A page with a group open reloads it this
  way, so it keeps the group when someone renames it.
  """
  @spec get_by_product_and_id!(Product.t(), pos_integer()) :: DeploymentGroup.t()
  def get_by_product_and_id!(product, id) do
    product
    |> by_product_query()
    |> where(id: ^id)
    |> with_device_count()
    |> Repo.one!()
  end

  defp with_device_count(query) do
    subquery =
      Device
      |> select([d], %{device_count: count()})
      |> Repo.exclude_deleted()
      |> where([d], d.deployment_id == parent_as(:deployment_group).id)

    query
    |> join(:left_lateral, [d], dev in subquery(subquery), on: true, as: :devices)
    |> select_merge([_f, devices: devices], %{device_count: devices.device_count})
  end

  @spec get_by_product_and_platforms(Product.t(), [binary()]) :: [DeploymentGroup.t()]
  def get_by_product_and_platforms(_product, []), do: []

  def get_by_product_and_platforms(product, platforms) when is_list(platforms) do
    DeploymentGroup
    |> from(as: :deployment_group)
    |> join_current_release(true)
    |> where(product_id: ^product.id)
    |> where([firmware: f], f.platform in ^platforms)
    |> order_by([d], asc: d.name)
    |> Repo.all()
  end

  @spec get_by_product_and_platform(Product.t(), binary()) :: [DeploymentGroup.t()]
  def get_by_product_and_platform(product, platform) do
    DeploymentGroup
    |> from(as: :deployment_group)
    |> join_current_release(true)
    |> where(product_id: ^product.id)
    |> where([firmware: f], f.platform == ^platform)
    |> order_by([d], asc: d.name)
    |> Repo.all()
  end

  @spec get_deployment_group_by_name(Product.t(), String.t()) ::
          {:ok, DeploymentGroup.t()} | {:error, :not_found}
  def get_deployment_group_by_name(product, name) do
    product
    |> by_product_query()
    |> where(name: ^name)
    |> Repo.fetch()
  end

  defp by_product_query(%Product{id: product_id}) do
    DeploymentGroup
    |> from(as: :deployment_group)
    |> where(product_id: ^product_id)
    |> join(:left, [deployment_group: d], p in assoc(d, :product), as: :product)
    |> join_current_release(true)
    |> join_counts()
    |> preload([product: p], product: p)
  end

  # The `steps` join is only added alongside its preload. `steps` is a has_many, so
  # the left join multiplies the parent rows; Ecto collapses them again when the
  # preload is expressed through the join, but a caller that only joins for
  # filtering would get one row per step for every row it selects.
  def join_current_release(query, preload_firmware \\ false) do
    query
    |> join(:inner, [deployment_group: dg], dr in assoc(dg, :current_release), as: :current_release)
    |> then(fn query ->
      if preload_firmware do
        query
        |> join(:left, [current_release: cr], f in assoc(cr, :firmware), as: :firmware)
        |> join(:left, [current_release: cr], a in assoc(cr, :archive), as: :archive)
        |> join(:left, [current_release: cr], s in assoc(cr, :steps), as: :steps)
        |> preload([current_release: cr, firmware: f, archive: a, steps: s],
          current_release: {cr, firmware: f, archive: a, steps: s}
        )
      else
        query
      end
    end)
  end

  defp join_counts(query) do
    device_count_subquery =
      Device
      |> select([d], %{device_count: count()})
      |> Repo.exclude_deleted()
      |> where([d], d.deployment_id == parent_as(:deployment_group).id)

    releases_count_subquery =
      DeploymentRelease
      |> select([d], %{releases_count: count()})
      |> where([d], d.deployment_group_id == parent_as(:deployment_group).id)

    query
    |> join(:left_lateral, [deployment_group: d], dev in subquery(device_count_subquery),
      as: :device_count,
      on: true
    )
    |> join(:left_lateral, [deployment_group: d], rel in subquery(releases_count_subquery),
      as: :releases_count,
      on: true
    )
    |> select_merge([device_count: dc, releases_count: rc], %{
      device_count: dc.device_count,
      releases_count: rc.releases_count
    })
  end

  @spec delete_deployment_group(DeploymentGroup.t()) ::
          {:ok, DeploymentGroup.t()} | {:error, :not_found}
  def delete_deployment_group(%DeploymentGroup{id: deployment_id}) do
    Repo.transact(fn ->
      deployment_group = Repo.get!(DeploymentGroup, deployment_id)

      changeset = Ecto.Changeset.change(deployment_group, current_deployment_release_id: nil)

      with {:ok, deployment_group} <- Repo.update(changeset) do
        :ok = delete_workflow_steps(deployment_group)

        Repo.delete(deployment_group)
      end
      |> case do
        {:error, _changeset} ->
          {:error, :not_found}

        {:ok, deployment_group} ->
          :ok = deployment_deleted_event(deployment_group)

          {:ok, deployment_group}
      end
    end)
  end

  # Deleting the group takes its releases with it, via the `on_delete:
  # :delete_all` on `deployment_releases`. That is a bulk delete, so nothing
  # cascades from it to the workflow steps hanging off each release, and
  # `deployment_workflow_steps` references `deployment_releases` with no action
  # of its own — which made a group with any workflow at all undeletable.
  defp delete_workflow_steps(%DeploymentGroup{id: deployment_group_id}) do
    release_ids =
      DeploymentRelease
      |> where([r], r.deployment_group_id == ^deployment_group_id)
      |> select([r], r.id)

    DeploymentWorkflowStep
    |> where([s], s.deployment_release_id in subquery(release_ids))
    |> Repo.delete_all()

    :ok
  end

  @doc """
  Update a deployment

  - Records audit logs depending on changes
  - Creates deployment release record if firmware_id or archive_id changed
  """
  @spec update_deployment_group(DeploymentGroup.t(), map, AuditLogs.actor()) ::
          {:ok, DeploymentGroup.t()} | {:error, Changeset.t()}
  def update_deployment_group(deployment_group, params, _actor) do
    changeset = DeploymentGroup.update_changeset(deployment_group, params)

    Repo.transact(fn ->
      with {:ok, deployment_group} <- Repo.update(changeset),
           :ok <- create_audit_logs!(deployment_group, changeset) do
        {:ok, deployment_group}
      end
    end)
    |> case do
      {:ok, deployment_group} ->
        # After the commit, so a failed delta can't undo the change (turning
        # delta updates on included), and before the broadcast, so the
        # orchestrator sees the releases waiting on the deltas that were queued.
        _ =
          queue_deltas_after_commit(deployment_group, changeset, fn ->
            recalculate_release_delta_statuses(deployment_group)
          end)

        deployment_group = load_current_release(deployment_group, force: true)

        :ok = broadcast(deployment_group, "deployments/update")

        if Map.has_key?(changeset.changes, :is_active) do
          if deployment_group.is_active do
            :ok = deployment_activated_event(deployment_group)
            # A paused group sent its devices nothing, so resuming sends each
            # the components its release carries.
            :ok = broadcast(deployment_group, "components/updated")
          else
            :ok = deployment_deactivated_event(deployment_group)
          end
        end

        {:ok, deployment_group}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  def load_current_release(deployment_group, opts \\ []) do
    force = Keyword.get(opts, :force, false)
    Repo.preload(deployment_group, [current_release: [:firmware, :archive, :steps]], force: force)
  end

  @doc """
  Who made a release: the user, or the product API key when one made it. Nil
  when neither is recorded, as for releases made before authors were recorded.
  """
  @spec release_author(DeploymentRelease.t()) :: User.t() | ApiKey.t() | nil
  def release_author(%DeploymentRelease{} = release) do
    case Repo.preload(release, [:created_by, :created_by_api_key]) do
      %{created_by: %User{} = user} -> user
      %{created_by_api_key: %ApiKey{} = api_key} -> api_key
      _ -> nil
    end
  end

  @doc """
  Makes a release of `firmware` (and `archive`, if any) the deployment group's
  current release, checked by `DeploymentRelease.new_changeset/6`.

  `opts`:
    * `:component_artifacts` - the component artifacts it carries, already
      found (none by default), or `:current` for those the group's current
      release carries
    * `:audit` - whether to write the audit log entry (default `true`)
    * `:broadcast` - whether to tell the group's devices and pages (default
      `true`)
  """
  @spec create_deployment_release(
          DeploymentGroup.t(),
          Firmware.t() | nil,
          Archive.t() | nil,
          User.t() | ApiKey.t() | nil,
          map(),
          keyword()
        ) :: {:ok, {DeploymentRelease.t(), DeploymentGroup.t()}} | {:error, Changeset.t() | String.t()}
  def create_deployment_release(deployment_group, firmware, archive, actor, params, opts \\ []) do
    Repo.transact(fn ->
      deployment_group = lock_current_release(deployment_group)
      component_artifacts = release_component_artifacts(deployment_group, Keyword.get(opts, :component_artifacts, []))

      dr_changeset =
        DeploymentRelease.new_changeset(deployment_group, firmware, archive, params, actor, component_artifacts)

      previous_release_id = deployment_group.current_deployment_release_id
      previous_firmware_id = get_in(deployment_group.current_release.firmware_id)

      with {:ok, release} <- Repo.insert(dr_changeset),
           :ok <- WorkflowEvents.release_replaced(previous_release_id, release),
           {:ok, deployment_group} = recalculate_current_release(deployment_group),
           deployment_group = load_current_release(deployment_group, force: true),
           :ok <- maybe_audit_new_deployment_release(actor, deployment_group, opts) do
        {:ok, {release, deployment_group, previous_firmware_id}}
      else
        {:error, _} = error -> error
        {:update_deployment, _} -> {:error, "could not update deployment group current release information"}
      end
    end)
    |> case do
      {:ok, {release, deployment_group, previous_firmware_id}} ->
        # Before the broadcast, so the orchestrator sees the release waiting on
        # the deltas that were queued. `queue_deltas_after_commit/3` says why
        # it's after the commit.
        release =
          deployment_group
          |> queue_deltas_after_commit(release, fn -> recalculate_release_delta_status(release) end)
          |> case do
            {:ok, recalculated} -> recalculated
            _ -> release
          end

        if Keyword.get(opts, :broadcast, true) do
          :ok = broadcast_new_release(deployment_group, release, previous_firmware_id)
        end

        {:ok, {release, deployment_group}}

      error ->
        error
    end
  end

  # Tells the group's devices and pages about its new release.
  defp broadcast_new_release(deployment_group, release, previous_firmware_id) do
    :ok = broadcast(deployment_group, "deployments/update")

    # Devices already run a release's firmware when it doesn't change, so
    # they're sent its components now. A release with new firmware sends them
    # as each device joins on it.
    if previous_firmware_id && release.firmware_id == previous_firmware_id do
      :ok = broadcast(deployment_group, "components/updated")
    end

    if archive = get_in(deployment_group.current_release.archive) do
      :ok = broadcast(deployment_group, "archives/updated", %{archive_id: archive.id})
    end

    :ok
  end

  # A new release is checked against the current one, which the caller's copy of
  # the deployment group can be behind on: its `current_deployment_release_id` is
  # what a preload follows. The row is locked so that two identical releases
  # created at once can't both pass the check.
  defp lock_current_release(%DeploymentGroup{id: id} = deployment_group) do
    current_deployment_release_id =
      DeploymentGroup
      |> where([dg], dg.id == ^id)
      |> lock("FOR UPDATE")
      |> select([dg], dg.current_deployment_release_id)
      |> Repo.one()

    deployment_group
    |> Map.put(:current_deployment_release_id, current_deployment_release_id)
    |> load_current_release(force: true)
  end

  # Read once the current release is locked, so they're what the release
  # being made replaces.
  defp release_component_artifacts(%DeploymentGroup{current_release: %DeploymentRelease{} = current}, :current) do
    current
    |> Repo.preload(release_component_artifacts: :component_artifact)
    |> Map.fetch!(:release_component_artifacts)
    |> Enum.map(& &1.component_artifact)
  end

  defp release_component_artifacts(_deployment_group, :current), do: []
  defp release_component_artifacts(_deployment_group, component_artifacts), do: component_artifacts

  defp maybe_audit_new_deployment_release(actor, deployment_group, opts) do
    if Keyword.get(opts, :audit, true) do
      DeploymentGroupTemplates.audit_new_deployment_release(actor, deployment_group)
    else
      :ok
    end
  end

  @doc """
  Recalculate the delta status of every release sending devices to a given firmware.

  A release is one of those while devices are headed for it, which means the
  current release of its group and any required release. A delta built for a
  required release says as much about whether its devices can move as one built
  for the current release.
  """
  @spec recalculate_release_delta_statuses_by_firmware_id(pos_integer()) :: {:ok, [DeploymentRelease.t()]}
  def recalculate_release_delta_statuses_by_firmware_id(firmware_id) do
    releases_devices_are_headed_for_query()
    |> where([release: r], r.firmware_id == ^firmware_id)
    |> Repo.all()
    |> recalculate_delta_statuses()
  end

  @doc """
  Recalculate the delta status of the releases a deployment group's devices are
  headed for: its current release, and any release marked required.
  """
  @spec recalculate_release_delta_statuses(DeploymentGroup.t()) :: {:ok, [DeploymentRelease.t()]}
  def recalculate_release_delta_statuses(%DeploymentGroup{} = deployment_group) do
    releases_devices_are_headed_for_query()
    |> where([deployment_group: dg], dg.id == ^deployment_group.id)
    |> Repo.all()
    |> recalculate_delta_statuses()
  end

  @doc """
  Recalculate every release of a deployment group that reads `:preparing`.

  A release starts `:preparing` when saving it queues deltas
  (`DeploymentRelease.hold_for_deltas/2`), and the recalculation after the
  queueing settles it. One whose recalculation never ran, because the node
  went down between the two, would hold its devices back for good, so the
  group's orchestrator calls this on its two-minute tick. A release whose
  deltas are still building stays `:preparing`, and one no device is headed
  for becomes `:ready`.

  A release changed in the last minute is left for the next tick. It may be
  one whose deltas are being queued right now, and settling it before they are
  would find nothing to wait for and send its devices whole firmware.
  """
  @spec settle_delta_statuses(DeploymentGroup.t()) :: {:ok, [DeploymentRelease.t()]}
  def settle_delta_statuses(%DeploymentGroup{id: deployment_group_id}) do
    DeploymentRelease
    |> where([r], r.deployment_group_id == ^deployment_group_id and r.delta_status == :preparing)
    |> where([r], r.updated_at < ago(1, "minute"))
    |> Repo.all()
    |> recalculate_delta_statuses()
  end

  @doc """
  The firmware a deployment group's devices are headed for.

  Every delta the group is waiting on is built towards one of these, so a page
  showing what the deltas are doing watches these firmware for build news. Deltas
  towards the firmware of a release no device is headed for say nothing about
  this group.
  """
  @spec delta_target_firmware_ids(DeploymentGroup.t()) :: [pos_integer()]
  def delta_target_firmware_ids(%DeploymentGroup{} = deployment_group) do
    releases_devices_are_headed_for_query()
    |> where([deployment_group: dg], dg.id == ^deployment_group.id)
    |> select([release: r], r.firmware_id)
    |> distinct(true)
    |> Repo.all()
  end

  # The releases a group's devices are headed for: its current release, and any
  # release marked required. Everything about deltas is scoped to these.
  defp releases_devices_are_headed_for_query() do
    DeploymentRelease
    |> from(as: :release)
    |> join(:inner, [release: r], dg in assoc(r, :deployment_group), as: :deployment_group)
    |> where([release: r, deployment_group: dg], r.required or r.id == dg.current_deployment_release_id)
  end

  # Recording where a release stands on deltas is bookkeeping about the deltas,
  # not part of the change that prompted it, so a release that won't take its new
  # status is logged and left rather than rolling back the release that was just
  # marked required or the deployment group that was just updated. Every delta
  # event recalculates again, so the next one settles it. Until then the release
  # holds whatever it last recorded, and a release still reading `:preparing`
  # holds its own devices back.
  defp recalculate_delta_statuses(releases) do
    statuses = release_delta_statuses(releases)

    {updated, failed} =
      releases
      |> Enum.map(&record_delta_status(&1, Map.get(statuses, &1.id, [])))
      |> Enum.split_with(&match?({:ok, _}, &1))

    Enum.each(failed, fn {:error, changeset} ->
      Logger.error("Could not record a release's delta status",
        deployment_release_id: changeset.data.id,
        deployment_id: changeset.data.deployment_group_id,
        errors: inspect(changeset.errors)
      )
    end)

    {:ok, Enum.map(updated, fn {:ok, release} -> release end)}
  end

  @doc """
  Recalculate and record whether the deltas a release's devices need are ready.

  The deltas that count are the ones its own devices need: from the firmware each
  device headed for this release is running, to the release's firmware. A release
  no device is headed for needs none, which counts as ready, and so does a group
  with deltas turned off.
  """
  @spec recalculate_release_delta_status(DeploymentRelease.t()) ::
          {:ok, DeploymentRelease.t()} | {:error, Changeset.t()}
  def recalculate_release_delta_status(%DeploymentRelease{} = release) do
    statuses = release_delta_statuses([release])
    record_delta_status(release, Map.get(statuses, release.id, []))
  end

  # The statuses of the deltas each release's devices need, keyed by release ID.
  # A release with none has no key.
  #
  # A delta event recalculates every release headed for its firmware, which can
  # be a dozen or more across a product's groups, so this asks for all of them
  # at once rather than once per release. Groups whose devices are all headed
  # for their current release join it directly; the rest work out each device's
  # release (`join_target_release/1`), which costs more per device, so they get
  # a query of their own.
  defp release_delta_statuses([]), do: %{}

  defp release_delta_statuses(releases) do
    release_ids = Enum.map(releases, & &1.id)
    group_ids = releases |> Enum.map(& &1.deployment_group_id) |> Enum.uniq()
    earlier_required = groups_with_earlier_required_release(group_ids)
    {per_device, current_only} = Enum.split_with(group_ids, &MapSet.member?(earlier_required, &1))

    [{current_only, &join_current_release_as_target/1}, {per_device, &join_target_release/1}]
    |> Enum.reject(fn {ids, _join_target} -> ids == [] end)
    |> Enum.flat_map(fn {ids, join_target} ->
      device_firmware_query()
      |> where([deployment_group: dg], dg.id in ^ids)
      |> join_target.()
      |> where([target_release: tr], tr.id in ^release_ids)
      |> join_release_deltas()
      |> select([target_release: tr, firmware_delta: fd], {tr.id, fd.status})
      |> Repo.all()
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp record_delta_status(%DeploymentRelease{} = release, statuses) do
    # A release's devices can be running several different firmware versions, so
    # its deltas can be in several states at once. It waits while any is still
    # being built, and reports the failures once nothing is left to wait for.
    delta_status =
      cond do
        Enum.any?(statuses, &(&1 == :processing)) -> :preparing
        Enum.any?(statuses, &(&1 in [:failed, :timed_out])) -> :failed
        true -> :ready
      end

    release
    |> DeploymentRelease.delta_status_changeset(delta_status)
    |> Repo.update()
    |> case do
      {:ok, updated} ->
        if updated.delta_status != release.delta_status do
          :ok =
            broadcast(%DeploymentGroup{id: updated.deployment_group_id}, "release/delta_status", %{
              release_id: updated.id,
              from: release.delta_status,
              to: updated.delta_status
            })
        end

        {:ok, updated}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  The deltas the devices headed for a release need, oldest source firmware first.
  """
  @spec release_deltas(DeploymentRelease.t()) :: [FirmwareDelta.t()]
  def release_deltas(%DeploymentRelease{} = release) do
    release
    |> release_deltas_query()
    |> select([firmware_delta: fd], fd)
    |> Repo.all()
    |> Repo.preload([:source, :target])
    |> Enum.sort_by(& &1.source.version, {:asc, Version})
  end

  @doc """
  How many deltas each of a group's releases is waiting on, and how many of those failed.

  Only the releases devices are headed for have any, so the map covers the
  current release and any required release with devices behind it.
  """
  @spec release_delta_counts(DeploymentGroup.t()) :: %{
          integer() => %{total: non_neg_integer(), failed: non_neg_integer()}
        }
  def release_delta_counts(%DeploymentGroup{} = deployment_group) do
    deployment_group
    |> group_device_firmware_query()
    |> join(:inner, [firmware: f, target_release: tr], fd in FirmwareDelta,
      on: fd.source_id == f.id and fd.target_id == tr.firmware_id,
      as: :firmware_delta
    )
    |> group_by([target_release: tr, firmware_delta: fd], [tr.id, fd.status])
    |> select([target_release: tr, firmware_delta: fd], {tr.id, fd.status, count(fd.id, :distinct)})
    |> Repo.all()
    |> Enum.reduce(%{}, fn {release_id, status, count}, counts ->
      counts
      |> Map.put_new(release_id, %{total: 0, failed: 0})
      |> update_in([release_id, :total], &(&1 + count))
      |> then(fn counts ->
        if status in [:failed, :timed_out] do
          update_in(counts, [release_id, :failed], &(&1 + count))
        else
          counts
        end
      end)
    end)
  end

  # The deltas belonging to one release: from the firmware its own devices run to
  # the release's firmware. A device already on that firmware needs none.
  defp release_deltas_query(%DeploymentRelease{} = release) do
    %DeploymentGroup{id: release.deployment_group_id}
    |> group_device_firmware_query()
    |> where([target_release: tr], tr.id == ^release.id)
    |> join_release_deltas()
  end

  # Joins the delta each device needs to reach the release it is headed for, as
  # `:firmware_delta`, one row per distinct result. A device already on that
  # firmware needs none.
  defp join_release_deltas(query) do
    query
    |> where([firmware: f, target_release: tr], f.id != tr.firmware_id)
    |> join(:inner, [firmware: f, target_release: tr], fd in FirmwareDelta,
      on: fd.source_id == f.id and fd.target_id == tr.firmware_id,
      as: :firmware_delta
    )
    |> distinct(true)
  end

  # Every device in the group, with the firmware it is running and the release it
  # is headed for.
  defp group_device_firmware_query(%DeploymentGroup{id: deployment_group_id}) do
    device_firmware_query()
    |> where([deployment_group: dg], dg.id == ^deployment_group_id)
    |> join_target_release(deployment_group_id)
  end

  # Every device in a deployment group, with the firmware it is running. Callers
  # narrow it to their groups and join the release each device is headed for.
  #
  # Only live firmware counts as what a device is running. A delta can only be
  # built from live firmware, so a device on deleted firmware takes the full
  # image and needs no delta. A delta left over from a deleted source would
  # otherwise keep the release waiting on a build that can never run.
  defp device_firmware_query() do
    Device
    |> from(as: :device)
    |> join(:inner, [device: d], dg in DeploymentGroup, on: dg.id == d.deployment_id, as: :deployment_group)
    |> join(:inner, [device: d], f in Firmware,
      on:
        f.product_id == d.product_id and f.uuid == fragment("?->>'uuid'", d.firmware_metadata) and
          is_nil(f.deleted_at),
      as: :firmware
    )
    |> Repo.exclude_deleted()
  end

  defp create_audit_logs!(deployment_group, changeset) do
    Enum.each(changeset.changes, fn
      {:archive_id, archive_id} ->
        # Trigger the new archive to get downloaded by devices
        payload = %{archive_id: archive_id}
        _ = broadcast(deployment_group, "archives/updated", payload)

        DeploymentGroupTemplates.audit_deployment_group_change(
          deployment_group,
          "has a new archive"
        )

      {:conditions, _new_conditions} ->
        DeploymentGroupTemplates.audit_deployment_group_change(
          deployment_group,
          "conditions changed"
        )

      {:is_active, is_active} when is_active != true ->
        DeploymentGroupTemplates.audit_deployment_group_change(deployment_group, "is inactive")

      {:delta_updatable, delta_updatable?} ->
        DeploymentGroupTemplates.audit_deployment_group_change(
          deployment_group,
          "delta updates #{(delta_updatable? && "enabled") || "disabled"}"
        )

      _ ->
        :ignore
    end)
  end

  defp maybe_trigger_delta_generation(
         %{is_active: true, delta_updatable: true} = deployment_group,
         %DeploymentRelease{} = _new_release
       ), do: trigger_delta_generation_for_deployment_group(deployment_group)

  defp maybe_trigger_delta_generation(
         %{delta_updatable: true} = deployment_group,
         %Ecto.Changeset{changes: %{firmware_id: _}} = _changeset
       ), do: trigger_delta_generation_for_deployment_group(deployment_group)

  defp maybe_trigger_delta_generation(
         %{delta_updatable: true} = deployment_group,
         %Ecto.Changeset{changes: %{is_active: true}} = _changeset
       ), do: trigger_delta_generation_for_deployment_group(deployment_group)

  defp maybe_trigger_delta_generation(
         deployment_group,
         %Ecto.Changeset{changes: %{delta_updatable: true}} = _changeset
       ), do: trigger_delta_generation_for_deployment_group(deployment_group)

  defp maybe_trigger_delta_generation(_deployment_group, _changeset), do: {:ok, :no_deltas_started}

  # Queues the deltas a change asks for, then records what they did with
  # `recalculate`, once the change has committed. Both run outside the
  # transaction, so a failure in either can't undo the change, and it mustn't
  # stop the caller either: the broadcast after this is what tells the group's
  # orchestrator about the change, and without it the orchestrator keeps
  # working from the group as it was. So a raise is logged and reported, and
  # `:error` returned. A release left `:preparing` by it is settled on the
  # orchestrator's next tick (`settle_delta_statuses/1`), and devices with no
  # delta are sent the whole firmware.
  defp queue_deltas_after_commit(deployment_group, subject, recalculate) do
    _ = maybe_trigger_delta_generation(deployment_group, subject)
    recalculate.()
  rescue
    exception ->
      Logger.error("Could not queue a deployment group's deltas: " <> Exception.message(exception),
        deployment_id: deployment_group.id
      )

      _ =
        Sentry.capture_exception(exception,
          stacktrace: __STACKTRACE__,
          tags: %{deployment_id: deployment_group.id},
          result: :none
        )

      :error
  end

  @spec trigger_delta_generation_for_deployment_group(DeploymentGroup.t()) ::
          {:ok, :deltas_started | :deltas_already_generated | :some_deltas_started | :no_delta_support}
          | {:error, :deltas_not_enabled | :delta_generation_failed}
  def trigger_delta_generation_for_deployment_group(%{delta_updatable: false}) do
    {:error, :deltas_not_enabled}
  end

  def trigger_delta_generation_for_deployment_group(deployment_group) do
    Deployments.get_device_firmware_for_delta_generation_by_deployment_group(deployment_group.id)
    |> Enum.map(fn {source_id, target_id} ->
      Firmwares.attempt_firmware_delta(source_id, target_id, false)
    end)
    |> then(fn results ->
      cond do
        Enum.any?(results, &match?({:error, _}, &1)) -> {:error, :delta_generation_failed}
        Enum.all?(results, &match?({:ok, :no_delta_support}, &1)) -> {:ok, :no_delta_support}
        Enum.all?(results, &match?({:ok, :delta_already_exists}, &1)) -> {:ok, :deltas_already_generated}
        not Enum.any?(results, &match?({:ok, :delta_already_exists}, &1)) -> {:ok, :deltas_started}
        true -> {:ok, :some_deltas_started}
      end
    end)
  end

  @spec new_deployment_group() :: Changeset.t()
  def new_deployment_group() do
    Ecto.Changeset.change(%DeploymentGroup{})
  end

  @spec create_deployment_group(map(), Product.t(), Firmware.t(), AuditLogs.actor()) ::
          {:ok, DeploymentGroup.t()} | {:error, Changeset.t()}
  def create_deployment_group(params, %Product{} = product, firmware, actor) do
    Repo.transact(fn ->
      changeset = DeploymentGroup.create_changeset(params, product, firmware, actor)

      with {:ok, deployment_group} <- Repo.insert(changeset) do
        DeploymentGroupTemplates.audit_deployment_created(actor, deployment_group)
        recalculate_current_release(deployment_group)
      end
    end)
    |> case do
      {:ok, deployment_group} ->
        deployment_group = load_current_release(deployment_group, force: true)

        deployment_created_event(deployment_group)

        {:ok, deployment_group}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  defp recalculate_current_release(%DeploymentGroup{} = deployment_group) do
    release =
      DeploymentRelease
      |> where(deployment_group_id: ^deployment_group.id)
      |> order_by(desc: :number)
      |> limit(1)
      |> Repo.one()

    Ecto.Changeset.change(deployment_group)
    |> Ecto.Changeset.put_change(:current_deployment_release_id, release.id)
    |> Repo.update()
  end

  @doc """
  Join the release each device should be updated to next, as `:target_release`.

  That is normally the deployment group's current release. A required release
  changes it for a device that has not reached it yet: the device is sent the
  earliest required release it is behind, and only moves on once it is running it.

  How far a device has got is the release it is running (see
  `join_running_release/1`). A device running firmware that belongs to no release
  in the group cannot be placed that way, so for it a required release is skipped only when
  its version is already at or beyond the release's; a version that is not
  semver cannot be compared, and the release still applies.

  The query must have `:device` and `:deployment_group` named bindings. The
  joined row carries the release's `id`, `number`, `firmware_id` and
  `delta_status`.

  This works the release out for every device row, which a query over a large
  group should only pay for when the group has a required release to consider;
  `join_target_release/2` checks that first.
  """
  @spec join_target_release(Ecto.Query.t()) :: Ecto.Query.t()
  def join_target_release(query) do
    target_release =
      DeploymentRelease
      |> join(:inner, [r], f in assoc(r, :firmware), as: :firmware)
      |> where([r], r.deployment_group_id == parent_as(:deployment_group).id)
      |> where(
        [r, firmware: f],
        r.id == parent_as(:deployment_group).current_deployment_release_id or
          (r.required and r.number > coalesce(parent_as(:running_release).number, 0) and
             (not is_nil(parent_as(:running_release).number) or
                fragment(
                  ~s|coalesce(semver_sort_key(? #>> '{"version"}') COLLATE "C" < semver_sort_key(?) COLLATE "C", true)|,
                  parent_as(:device).firmware_metadata,
                  f.version
                )))
      )
      |> order_by([r], asc: r.number)
      |> limit(1)
      |> select([r], %{id: r.id, number: r.number, firmware_id: r.firmware_id, delta_status: r.delta_status})

    query
    |> join_running_release()
    |> join(:inner_lateral, [], tr in subquery(target_release), on: true, as: :target_release)
  end

  @doc """
  Join the release each device is running, as `:running_release`.

  That is the newest release in the device's deployment group whose firmware the
  device is running. A device on firmware that belongs to no release in its group,
  or in no group at all, is running none, and the joined fields are all nil.

  The release's connecting code comes along so a caller needing it has it without
  joining the release a second time.

  The query must have `:device` and `:deployment_group` named bindings. Joining
  twice is harmless, so callers building on `join_target_release/1` can join it
  themselves.
  """
  @spec join_running_release(Ecto.Query.t()) :: Ecto.Query.t()
  def join_running_release(query) do
    if has_named_binding?(query, :running_release) do
      query
    else
      running_release =
        DeploymentRelease
        |> join(:inner, [r], f in assoc(r, :firmware), as: :firmware)
        |> where([r], r.deployment_group_id == parent_as(:deployment_group).id)
        # Paired with the uuid so the lookup can use `firmwares_product_id_uuid_all_index`
        |> where([firmware: f], f.product_id == parent_as(:device).product_id)
        |> where([firmware: f], f.uuid == fragment("? #>> '{\"uuid\"}'", parent_as(:device).firmware_metadata))
        |> order_by([r], desc: r.number)
        |> limit(1)
        |> select([r], %{
          id: r.id,
          number: r.number,
          connecting_code: r.connecting_code,
          connecting_code_mode: r.connecting_code_mode
        })

      join(query, :left_lateral, [], rr in subquery(running_release), on: true, as: :running_release)
    end
  end

  @doc """
  `join_target_release/1`, for a query over the devices of one deployment group.

  A group with no required release before its current one sends every device
  the current release, so that is joined as `:target_release` directly, without
  working it out per device.
  """
  @spec join_target_release(Ecto.Query.t(), DeploymentGroup.t() | integer()) :: Ecto.Query.t()
  def join_target_release(query, deployment_group) do
    if earlier_required_release?(deployment_group) do
      join_target_release(query)
    else
      join_current_release_as_target(query)
    end
  end

  defp join_current_release_as_target(query) do
    join(query, :inner, [deployment_group: dg], tr in DeploymentRelease,
      on: tr.id == dg.current_deployment_release_id,
      as: :target_release
    )
  end

  @doc """
  Whether a release before the deployment group's current one is marked required.

  Until one is, the current release is where every device is headed. The current
  release is read from the database rather than the struct, which the
  orchestrator holds for the life of a release and can be behind.
  """
  @spec earlier_required_release?(DeploymentGroup.t() | integer()) :: boolean()
  def earlier_required_release?(%DeploymentGroup{earlier_required_release: required?}) when is_boolean(required?),
    do: required?

  def earlier_required_release?(%DeploymentGroup{id: id}), do: earlier_required_release?(id)

  def earlier_required_release?(deployment_group_id) do
    earlier_required_releases_query()
    |> where([deployment_group: dg], dg.id == ^deployment_group_id)
    |> Repo.exists?()
  end

  # Which of these deployment groups have a required release before their
  # current one, in one query.
  defp groups_with_earlier_required_release(deployment_group_ids) do
    earlier_required_releases_query()
    |> where([deployment_group: dg], dg.id in ^deployment_group_ids)
    |> select([deployment_group: dg], dg.id)
    |> distinct(true)
    |> Repo.all()
    |> MapSet.new()
  end

  defp earlier_required_releases_query() do
    DeploymentRelease
    |> join(:inner, [r], dg in assoc(r, :deployment_group), as: :deployment_group)
    |> where([r, deployment_group: dg], r.required and r.id != dg.current_deployment_release_id)
  end

  @doc """
  Record on a deployment group whether a release before its current one is
  required, so work that runs several per-device queries asks once rather than
  once per query.

  The answer is a snapshot, and a group carrying one goes on answering from it,
  so load it for the length of one piece of work rather than onto a struct that
  is held longer. A group that has not been through here reads the database.
  """
  @spec load_earlier_required_release(DeploymentGroup.t()) :: DeploymentGroup.t()
  def load_earlier_required_release(%DeploymentGroup{} = deployment_group) do
    %{deployment_group | earlier_required_release: earlier_required_release?(deployment_group.id)}
  end

  @doc """
  The release a device should be updated to next. See `join_target_release/1`.

  Two cases skip working it out: a device already running the current release's
  firmware is up to date, and a group with no earlier required release sends
  every device the current release.
  """
  @spec target_release(DeploymentGroup.t(), Device.t()) :: DeploymentRelease.t()
  def target_release(%DeploymentGroup{} = deployment_group, %Device{} = device) do
    deployment_group = load_current_release(deployment_group)
    current_release = deployment_group.current_release

    if get_in(device.firmware_metadata.uuid) == current_release.firmware.uuid or
         not earlier_required_release?(deployment_group) do
      current_release
    else
      current_release_id = current_release.id

      Device
      |> from(as: :device)
      |> where([device: d], d.id == ^device.id)
      |> join(:inner, [], dg in DeploymentGroup, on: dg.id == ^deployment_group.id, as: :deployment_group)
      |> join_target_release()
      |> join(:inner, [target_release: tr], r in DeploymentRelease, on: r.id == tr.id, as: :release)
      |> join(:inner, [release: r], f in assoc(r, :firmware), as: :firmware)
      |> join(:left, [release: r], a in assoc(r, :archive), as: :archive)
      |> select([release: r, firmware: f, archive: a], {r, f, a})
      |> Repo.one()
      |> case do
        # The current release is already loaded, with its steps, which the query
        # above leaves out
        nil -> current_release
        {%DeploymentRelease{id: ^current_release_id}, _firmware, _archive} -> current_release
        {release, firmware, archive} -> %{release | firmware: firmware, archive: archive}
      end
    end
  end

  @doc """
  Change what can still change on a release once it's made: whether it's
  required, its connecting code, and where that code runs.

  Each change is audited on its own, and only if it changed. Marking or
  unmarking a release required changes which firmware some devices are sent
  next, so the deltas those devices need are queued, the group's status is
  recalculated against them, and the orchestrator is told to look again. A new
  connecting code reaches devices the next time they connect.

  `actor` is who made the change, a user or a product API key, and is who the
  audit log names.
  """
  @spec update_deployment_release(DeploymentRelease.t(), map(), AuditLogs.actor()) ::
          {:ok, DeploymentRelease.t()} | {:error, Changeset.t() | :not_found}
  def update_deployment_release(%DeploymentRelease{} = release, params, actor)
      when is_struct(actor, User) or is_struct(actor, ApiKey) do
    release
    |> DeploymentRelease.edit_changeset(params)
    |> save_release_changes(actor)
  end

  defp save_release_changes(%Changeset{} = changeset, actor) do
    required_changed? = Changeset.changed?(changeset, :required)

    code_changed? =
      Changeset.changed?(changeset, :connecting_code) or Changeset.changed?(changeset, :connecting_code_mode)

    Repo.transact(fn ->
      with {:ok, deployment_group} <- get_deployment_group(changeset.data.deployment_group_id),
           {:ok, release} <- changeset |> DeploymentRelease.hold_for_deltas(deployment_group) |> Repo.update() do
        if required_changed? do
          :ok = DeploymentGroupTemplates.audit_release_required_changed(actor, deployment_group, release)
        end

        if code_changed? do
          :ok = DeploymentGroupTemplates.audit_release_connecting_code_changed(actor, deployment_group, release)
        end

        {:ok, {release, deployment_group}}
      end
    end)
    |> case do
      {:ok, {release, deployment_group}} ->
        if required_changed? do
          # After the commit, so a failed delta can't undo marking it required;
          # see `queue_deltas_after_commit/3`.
          _ =
            queue_deltas_after_commit(deployment_group, release, fn ->
              recalculate_release_delta_statuses(deployment_group)
            end)

          :ok = broadcast(deployment_group, "deployments/update")
        end

        {:ok, release}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  List all deployment releases for a deployment group, ordered by most recent first.
  """
  @spec list_deployment_releases(DeploymentGroup.t()) :: [DeploymentRelease.t()]
  def list_deployment_releases(%DeploymentGroup{id: deployment_group_id}) do
    deployment_group_id
    |> releases_query()
    |> order_by([r], desc: r.inserted_at, desc: r.id)
    |> Repo.all()
  end

  @doc """
  Fetches a deployment group's release by its number, which counts up from 1
  within the group.

  Preloads the authors, the archive, and the firmware with who deleted it, the
  same as `list_deployment_releases/1`.
  """
  @spec get_deployment_release_by_number(DeploymentGroup.t(), integer()) ::
          {:ok, DeploymentRelease.t()} | {:error, :not_found}
  def get_deployment_release_by_number(%DeploymentGroup{id: deployment_group_id}, number) when is_integer(number) do
    deployment_group_id
    |> releases_query()
    |> where([r], r.number == ^number)
    |> Repo.fetch()
  end

  defp releases_query(deployment_group_id) do
    DeploymentRelease
    |> where([r], r.deployment_group_id == ^deployment_group_id)
    # `deleted_by` because release history outlives the firmware it names: a
    # deleted release firmware is badged with who retired it.
    |> preload([
      :created_by,
      :created_by_api_key,
      :archive,
      firmware: :deleted_by,
      release_component_artifacts: :component_artifact
    ])
  end

  @spec broadcast(DeploymentGroup.t() | atom(), String.t(), map()) :: :ok | {:error, term()}
  def broadcast(deployment_group, event, payload \\ %{})

  def broadcast(:none, event, payload) do
    PhoenixChannelServer.broadcast(
      NervesHub.PubSub,
      "deployment:none",
      event,
      payload
    )
  end

  def broadcast(%DeploymentGroup{id: id}, event, payload) do
    PhoenixChannelServer.broadcast(
      NervesHub.PubSub,
      "deployment:#{id}",
      event,
      payload
    )
  end

  # Check that a device version matches for a deployment's conditions
  # A deployment not having a version condition returns true
  defp version_match?(_device, %{conditions: %{version: ""}}), do: true

  defp version_match?(device, %{conditions: %{version: version}}) when not is_nil(version) do
    Version.match?(device.firmware_metadata.version, version)
  end

  defp version_match?(_device, _deployment_group), do: true

  @doc """
  If the device is missing a deployment group, find a matching deployment group

  Do nothing if a deployment group is already set
  """
  @spec set_deployment_group(Device.t()) :: Device.t()
  def set_deployment_group(%{deployment_id: nil} = device) do
    case matching_deployment_groups(device, [true]) do
      [] ->
        set_deployment_group_telemetry(:none_found, device)

        %{device | deployment_group: nil}

      [deployment] ->
        set_deployment_group_telemetry(:one_found, device, deployment)

        DeviceTemplates.audit_set_deployment(device, deployment, :one_found)

        Deployments.update_deployment_group(device, deployment)

      [deployment | _] ->
        set_deployment_group_telemetry(:multiple_found, device, deployment)

        DeviceTemplates.audit_set_deployment(device, deployment, :multiple_found)

        Deployments.update_deployment_group(device, deployment)
    end
  end

  def set_deployment_group(device), do: device

  defp set_deployment_group_telemetry(result, device, deployment_group \\ nil) do
    metadata = %{device: device}

    metadata =
      if deployment_group do
        Map.put(metadata, :deployment_group, deployment_group)
      else
        metadata
      end

    :telemetry.execute(
      [:nerves_hub, :managed_deployments, :set_deployment_group, result],
      %{count: 1},
      metadata
    )
  end

  @spec verify_deployment_group_membership(Device.t()) :: Device.t()
  def verify_deployment_group_membership(
        %Device{deployment_id: deployment_id, firmware_metadata: %{version: device_version}} = device
      )
      when not is_nil(deployment_id) do
    deployment_group =
      DeploymentGroup
      |> select([:id, :org_id, :product_id, :name, :conditions, :platform, :architecture, :lock_device_membership])
      |> where([d], d.id == ^deployment_id)
      |> Repo.one!()

    case membership_mismatch_reason(device, device_version, deployment_group) do
      nil ->
        device

      reason ->
        device =
          device
          |> Ecto.Changeset.change(%{deployment_id: nil})
          |> Repo.update!()

        DeploymentGroupTemplates.audit_deployment_mismatch(device, deployment_group, reason)

        device
    end
  end

  def verify_deployment_group_membership(device), do: device

  defp membership_mismatch_reason(device, device_version, deployment_group) do
    cond do
      # Checked ahead of the lock, which keeps devices whose firmware no longer
      # matches: a group in another product is never right. Request params
      # could once set a device's group, including to another org's, which
      # then sent the device that org's firmware.
      deployment_group.product_id != device.product_id -> "mismatched product"
      deployment_group.lock_device_membership -> nil
      version_mismatch?(device_version, deployment_group.conditions.version) -> "mismatched version"
      device.firmware_metadata.platform != deployment_group.platform -> "mismatched platform"
      device.firmware_metadata.architecture != deployment_group.architecture -> "mismatched architecture"
      true -> nil
    end
  end

  @doc """
  How many of the group's devices don't meet `version_requirement`. Were it
  the group's requirement, with membership unlocked, each would leave the
  group the next time it connects. An empty requirement matches every
  version.
  """
  @spec count_version_mismatches(DeploymentGroup.t(), String.t() | nil) :: non_neg_integer()
  def count_version_mismatches(_deployment_group, requirement) when requirement in [nil, ""], do: 0

  def count_version_mismatches(%DeploymentGroup{id: id}, version_requirement) do
    Device
    |> Repo.exclude_deleted()
    |> where([d], d.deployment_id == ^id and not is_nil(d.firmware_metadata))
    |> group_by([d], d.firmware_metadata["version"])
    |> select([d], {d.firmware_metadata["version"], count()})
    |> Repo.all()
    |> Enum.reduce(0, fn {version, count}, total ->
      if version_mismatch?(version, version_requirement), do: total + count, else: total
    end)
  end

  defp version_mismatch?(_device_version, ""), do: false

  defp version_mismatch?(device_version, version_requirement) do
    !Version.match?(device_version, version_requirement)
  rescue
    _ -> true
  end

  @doc """
  Find all potential deployment groups for a device.

  Based on the product, firmware platform, firmware architecture, and device tags.

  Returns `[]` if the device has no `firmware_metadata`.

  Filters deployment groups by:
  - Same product as the device
  - `is_active` matches the `active` argument
  - Firmware platform and architecture match the device's current firmware
  - Excludes the device's current deployment group
  - Excludes deployment groups that have enabled `lock_device_membership`
  - Tag conditions satisfy the group's `tag_operator` (`:and` requires all
    group tags present on device; `:or` requires any overlap); groups with
    no tags always match
  - Version satisfies any semver constraint in the group's conditions

  Results are sorted descending by:
  1. Firmware version (highest first)
  2. Matching tag count when versions are equal (more overlap first)
  3. Deployment group ID when tag counts are also equal (lower/older first)

  The `active` argument defaults to `[true, false]` (all groups). Pass `[true]`
  to restrict to active-only groups, as `find_eligible_deployment/1` does.
  """
  @spec matching_deployment_groups(Device.t(), [boolean()]) :: [DeploymentGroup.t()]
  def matching_deployment_groups(device, active \\ [true, false])
  def matching_deployment_groups(%Device{firmware_metadata: nil}, _active), do: []

  def matching_deployment_groups(device, active) do
    DeploymentGroup
    |> from(as: :deployment_group)
    |> join_current_release(true)
    |> where([d], d.product_id == ^device.product_id)
    |> where([d], d.is_active in ^active)
    |> ignore_same_deployment_group(device)
    |> where([d], not d.lock_device_membership)
    |> where([d, firmware: f], f.platform == ^device.firmware_metadata.platform)
    |> where([d, firmware: f], f.architecture == ^device.firmware_metadata.architecture)
    |> where(
      [d],
      fragment(
        """
        (
          COALESCE(?->>'tag_operator', 'and') = 'and'
          AND (
            ?->'tags' <@ to_jsonb(?::text[])
            OR (jsonb_array_length(?->'tags') = 0 AND ?::text[] IS NULL)
          )
        )
        OR
        (
          COALESCE(?->>'tag_operator', 'and') = 'or'
          AND (
            jsonb_array_length(?->'tags') = 0
            OR ARRAY(SELECT jsonb_array_elements_text(?->'tags')) && ?::text[]
          )
        )
        """,
        d.conditions,
        d.conditions,
        ^device.tags,
        d.conditions,
        ^device.tags,
        d.conditions,
        d.conditions,
        d.conditions,
        ^device.tags
      )
    )
    |> Repo.all()
    |> Enum.filter(&version_match?(device, &1))
    |> Enum.sort_by(
      fn deployment_group ->
        {
          deployment_group.current_release.firmware.version,
          deployment_group.id,
          length(Enum.filter(deployment_group.conditions.tags, &(&1 in device.tags)))
        }
      end,
      fn {a_vsn, a_id, a_matching_tag_count}, {b_vsn, b_id, b_matching_tag_count} ->
        case Version.compare(a_vsn, b_vsn) do
          :lt ->
            false

          # when deployment group firmware versions are the same,
          # prefer to sort by matchings tag count, then id
          :eq ->
            if (a_matching_tag_count > 0 or b_matching_tag_count > 0) and
                 a_matching_tag_count != b_matching_tag_count do
              a_matching_tag_count > b_matching_tag_count
            else
              a_id < b_id
            end

          :gt ->
            true
        end
      end
    )
  end

  defp ignore_same_deployment_group(query, %{deployment_id: nil}), do: query

  defp ignore_same_deployment_group(query, %{deployment_id: deployment_id}) do
    where(query, [d], d.id != ^deployment_id)
  end

  @doc """
  Find all eligible deployment groups for a device, based on the firmware platform,
  firmware architecture, and product.

  This is purposefully less-strict then Deployments.matching_deployment_groups/2
  and should only be used when a human is choosing the deployment for a device.
  """
  @spec eligible_deployment_groups(Device.t()) :: [DeploymentGroup.t()]
  def eligible_deployment_groups(%Device{firmware_metadata: nil}), do: []

  def eligible_deployment_groups(device) do
    DeploymentGroup
    |> from(as: :deployment_group)
    |> join_current_release(true)
    |> where([deployment_group: d], d.product_id == ^device.product_id)
    |> where([deployment_group: d, firmware: f], f.platform == ^device.firmware_metadata.platform)
    |> where([deployment_group: d, firmware: f], f.architecture == ^device.firmware_metadata.architecture)
    |> order_by([deployment_group: d], asc: d.name)
    |> Repo.all()
  end

  @spec deployment_created_event(DeploymentGroup.t()) :: :ok
  defp deployment_created_event(deployment_group) do
    _ = Orchestrator.start_orchestrator(deployment_group)

    :ok
  end

  @spec deployment_activated_event(DeploymentGroup.t()) :: :ok
  defp deployment_activated_event(deployment_group) do
    _ = Orchestrator.start_orchestrator(deployment_group)

    :ok
  end

  @spec deployment_deactivated_event(DeploymentGroup.t()) :: :ok
  def deployment_deactivated_event(deployment_group) do
    # Routed through the orchestrator-events module, which dispatches to the
    # single orchestrator via `:group` (see DeploymentOrchestratorEvents).
    DeploymentOrchestratorEvents.deployment_group_deactivated(deployment_group)
  end

  @spec deployment_deleted_event(DeploymentGroup.t()) :: :ok
  defp deployment_deleted_event(deployment_group) do
    _ = broadcast(deployment_group, "deleted")

    :ok
  end

  @doc """
  Count the number of devices that match the deployment group's conditions. Takes into account deployment
  groups with no tags and/or no version.

  When passing `in_deployment: true`, only devices from the deployment group will be considered.
  Passing `false` for the option will only consider devices outside of the deployment group.
  """
  @spec matched_devices_count(DeploymentGroup.t(), in_deployment: boolean()) :: non_neg_integer()
  def matched_devices_count(deployment_group, in_deployment: in_deployment) do
    deployment_group = load_current_release(deployment_group, force: true)

    query = matched_devices_base_query(deployment_group, in_deployment)

    do_matched_devices(deployment_group, query, :count)
  end

  @doc """
  Identical to matched_devices_count/2, but a list of device ids are returned instead.
  """
  @spec matched_device_ids(DeploymentGroup.t(), in_deployment: boolean()) :: [non_neg_integer()]
  def matched_device_ids(deployment_group, in_deployment: in_deployment) do
    deployment_group = Repo.preload(deployment_group, current_release: [:firmware])
    query = matched_devices_base_query(deployment_group, in_deployment)

    do_matched_devices(deployment_group, query, :collect_ids)
  end

  defp matched_devices_base_query(deployment_group, in_deployment) do
    base_query =
      Device
      |> Repo.exclude_deleted()
      |> where([d], d.product_id == ^deployment_group.product_id)
      |> where([d], d.firmware_metadata["platform"] == ^deployment_group.current_release.firmware.platform)
      |> where(
        [d],
        d.firmware_metadata["architecture"] == ^deployment_group.current_release.firmware.architecture
      )

    if in_deployment do
      where(base_query, [d], d.deployment_id == ^deployment_group.id)
    else
      where(base_query, [d], is_nil(d.deployment_id))
    end
  end

  # no tags, but version
  defp do_matched_devices(%DeploymentGroup{conditions: %{tags: [], version: version}}, query, work_type)
       when version != "" do
    case work_type do
      :count ->
        query
        |> select([d], d.firmware_metadata["version"])
        |> Repo.all()
        |> Enum.count(&Version.match?(&1, version))

      :collect_ids ->
        query
        |> select([d], %{id: d.id, version: d.firmware_metadata["version"]})
        |> Repo.all()
        |> Enum.filter(&Version.match?(&1.version, version))
        |> Enum.map(& &1.id)
    end
  end

  # tags but no version
  defp do_matched_devices(%DeploymentGroup{conditions: %{tags: tags, version: ""} = conditions}, query, work_type) do
    query = where_matching_tags(query, tags, conditions.tag_operator)

    case work_type do
      :count ->
        Repo.aggregate(query, :count)

      :collect_ids ->
        query
        |> select([d], d.id)
        |> Repo.all()
    end
  end

  # version and tags
  defp do_matched_devices(%DeploymentGroup{conditions: %{tags: tags, version: version} = conditions}, query, work_type) do
    query = where_matching_tags(query, tags, conditions.tag_operator)

    case work_type do
      :count ->
        query
        |> select([d], d.firmware_metadata["version"])
        |> Repo.all()
        |> Enum.count(&Version.match?(&1, version))

      :collect_ids ->
        query
        |> select([d], %{id: d.id, version: d.firmware_metadata["version"]})
        |> Repo.all()
        |> Enum.filter(&Version.match?(&1.version, version))
        |> Enum.map(& &1.id)
    end
  end

  # "Allow any": a device must have at least one of the tags
  defp where_matching_tags(query, tags, :or) do
    where(query, [d], fragment("?::text[] && tags::text[]", ^tags))
  end

  # "Require all" (default): a device must have all of the deployment group's tags
  defp where_matching_tags(query, tags, _require_all) do
    where(query, [d], fragment("?::text[] <@ tags::text[]", ^tags))
  end
end
