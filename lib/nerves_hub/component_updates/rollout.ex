defmodule NervesHub.ComponentUpdates.Rollout do
  @moduledoc """
  How the component artifacts a deployment group's current release carries
  are going, for the group's Overview.

  They're counted on the group's devices that run the release's firmware,
  since a device is only sent them then, and over components rather than
  devices: a device with three temperature probes counts three. Each
  component of an artifact's model is in exactly one of these, checked in
  this order:

    * `:done` - it reports the artifact's version under the artifact's key,
      whether or not NervesHub sent it there.
    * `:failed` - its latest update ended failed.
    * `:unconfirmed` - it was installed, but the component has never
      reported the key, so nothing can say whether it took.
    * `:waiting` - the device is waiting for the component to be reachable,
      such as a sleeping Zigbee node.
    * `:updating` - anything else the device has reported on its latest
      update, including `installed` until a snapshot settles it.
    * `:pending` - nothing yet: not sent, not started, or retried and not
      heard from since. A component that was done and has since reported
      another version is back here too.

  A component's latest update is the newest retry of the artifact on its
  device, so a retried failure stops counting as failed.
  """

  import Ecto.Query

  alias NervesHub.ComponentArtifacts
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentUpdates.ComponentStatus
  alias NervesHub.ComponentUpdates.DeviceUpdate
  alias NervesHub.Devices.Components
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceComponent
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.ManagedDeployments.ReleaseComponentArtifact
  alias NervesHub.Products.Product
  alias NervesHub.Repo

  @states [:done, :failed, :unconfirmed, :waiting, :updating, :pending]

  @type state() :: :done | :failed | :unconfirmed | :waiting | :updating | :pending

  @type row() :: %{
          required(:artifact) => ComponentArtifact.t(),
          required(:previous) => ComponentArtifact.t() | nil,
          required(:vendor) => String.t(),
          required(:model) => String.t(),
          required(:vendor_name) => String.t() | nil,
          required(:model_name) => String.t() | nil,
          required(:total) => non_neg_integer(),
          required(state()) => non_neg_integer()
        }

  @type left_out() :: %{
          namespace: String.t(),
          vendor: String.t(),
          model: String.t(),
          vendor_name: String.t() | nil,
          model_name: String.t() | nil,
          devices: non_neg_integer()
        }

  @type t() :: %{
          rows: [row()],
          left_out: [left_out()],
          previous_release: DeploymentRelease.t() | nil
        }

  @doc "Every state a component can be in, in the order they are checked."
  @spec states() :: [state(), ...]
  def states(), do: @states

  @doc """
  How each artifact the group's current release carries is going, one row
  each, by model and key; `nil` when the release carries none.

  Each row has the model's vendor and model and the names devices give them,
  so `NervesHub.Devices.DeviceComponent.model_label/1` can label it. It also
  names the artifact the release before carried for the same model and key
  (`previous`), if it carried one, so the Overview can say what changed.
  `previous_release` is that release.

  `left_out` lists the models on the group's devices that have a version
  uploaded but that the release carries nothing for, with how many of the
  group's devices have one.

  `deployment_group` needs its current release and that release's firmware
  loaded.
  """
  @spec for_group(DeploymentGroup.t()) :: t() | nil
  def for_group(%DeploymentGroup{current_release: %DeploymentRelease{} = release} = deployment_group) do
    case carried(release.id) do
      [] ->
        nil

      carried ->
        previous_release = previous_release(release)

        previous =
          Map.new(
            (previous_release && previous_release.release_component_artifacts) || [],
            &{ComponentArtifacts.slot(&1), &1}
          )

        counts = counts(deployment_group, release)
        names = Components.model_names(%Product{id: deployment_group.product_id}, carried)

        rows =
          Enum.map(carried, fn %{component_artifact: artifact} = item ->
            previous_artifact =
              previous |> Map.get(ComponentArtifacts.slot(item)) |> then(&(&1 && &1.component_artifact))

            counts
            |> Map.get(artifact.id, empty_counts())
            |> Map.merge(%{
              artifact: artifact,
              previous: previous_artifact,
              vendor: artifact.vendor,
              model: artifact.model,
              vendor_name: nil,
              model_name: nil
            })
            |> Map.merge(Map.get(names, {item.namespace, item.vendor, item.model}, %{}))
          end)

        %{rows: rows, left_out: left_out(deployment_group, carried), previous_release: previous_release}
    end
  end

  defp carried(release_id) do
    ReleaseComponentArtifact
    |> where(deployment_release_id: ^release_id)
    |> order_by([rca], asc: rca.namespace, asc: rca.vendor, asc: rca.model, asc: rca.key)
    |> preload(:component_artifact)
    |> Repo.all()
  end

  defp previous_release(release) do
    DeploymentRelease
    |> where(deployment_group_id: ^release.deployment_group_id)
    |> where([r], r.number < ^release.number)
    |> order_by(desc: :number)
    |> limit(1)
    |> preload([:firmware, release_component_artifacts: :component_artifact])
    |> Repo.one()
  end

  defp empty_counts(), do: Map.new([{:total, 0} | Enum.map(@states, &{&1, 0})])

  # One row per component of a carried model on the group's devices that run
  # the release's firmware, in the state its latest update leaves it, then
  # counted by artifact.
  defp counts(deployment_group, release) do
    latest_update =
      DeviceUpdate
      |> where([u], u.device_id == parent_as(:device).id and u.deployment_release_id == ^release.id)
      |> where([u], u.component_artifact_id == parent_as(:artifact).id)
      |> order_by(desc: :retry)
      |> limit(1)
      |> select([u], %{id: u.id})

    states =
      Device
      |> from(as: :device)
      |> where([d], d.deployment_id == ^deployment_group.id and is_nil(d.deleted_at))
      |> where([d], fragment("?->>'uuid'", d.firmware_metadata) == ^release.firmware.uuid)
      |> join(:inner, [device: d], c in DeviceComponent, on: c.device_id == d.id, as: :component)
      |> join(:inner, [component: c], rca in ReleaseComponentArtifact,
        on:
          rca.deployment_release_id == ^release.id and rca.namespace == c.namespace and rca.vendor == c.vendor and
            rca.model == c.model,
        as: :carried
      )
      |> join(:inner, [carried: rca], a in ComponentArtifact, on: a.id == rca.component_artifact_id, as: :artifact)
      |> join(:left_lateral, [], u in subquery(latest_update), on: true, as: :update)
      |> join(:left, [component: c, update: u], s in ComponentStatus,
        on: s.device_component_update_id == u.id and s.device_component_id == c.id,
        as: :status
      )
      |> select([component: c, artifact: a, status: s], %{
        artifact_id: a.id,
        state:
          fragment(
            """
            CASE
              WHEN ? ->> ? = ? THEN 'done'
              WHEN ? = 'failed' THEN 'failed'
              WHEN ? = 'unconfirmed' THEN 'unconfirmed'
              WHEN ? IS NOT NULL THEN 'pending'
              WHEN ? = 'waiting' THEN 'waiting'
              WHEN ? IS NOT NULL THEN 'updating'
              ELSE 'pending'
            END
            """,
            c.versions,
            a.key,
            a.version,
            s.outcome,
            s.outcome,
            s.outcome,
            s.status,
            s.status
          )
      })

    states
    |> subquery()
    |> group_by([s], [s.artifact_id, s.state])
    |> select([s], {s.artifact_id, s.state, count()})
    |> Repo.all()
    |> Enum.reduce(%{}, fn {artifact_id, state, count}, acc ->
      state = String.to_existing_atom(state)

      acc
      |> Map.put_new(artifact_id, empty_counts())
      |> update_in([artifact_id], &%{&1 | state => count, total: &1.total + count})
    end)
  end

  # Models on the group's devices with a version uploaded that the release
  # carries nothing for: what a release could have carried and didn't.
  defp left_out(deployment_group, carried) do
    carried_models =
      carried
      |> Enum.uniq_by(&{&1.namespace, &1.vendor, &1.model})
      |> Enum.reduce(dynamic(false), fn item, acc ->
        dynamic(
          [component: c],
          ^acc or (c.namespace == ^item.namespace and c.vendor == ^item.vendor and c.model == ^item.model)
        )
      end)

    uploaded =
      ComponentArtifact
      |> where([a], a.product_id == parent_as(:component).product_id)
      |> where([a], a.namespace == parent_as(:component).namespace and a.vendor == parent_as(:component).vendor)
      |> where([a], a.model == parent_as(:component).model)

    DeviceComponent
    |> from(as: :component)
    |> join(:inner, [component: c], d in Device, on: d.id == c.device_id)
    |> where([component: c], c.product_id == ^deployment_group.product_id)
    |> where([_c, d], d.deployment_id == ^deployment_group.id and is_nil(d.deleted_at))
    |> where(^dynamic(not (^carried_models)))
    |> where(exists(uploaded))
    |> group_by([c], [c.namespace, c.vendor, c.model])
    |> order_by([c], asc: c.namespace, asc: c.vendor, asc: c.model)
    |> select([c], %{
      namespace: c.namespace,
      vendor: c.vendor,
      model: c.model,
      vendor_name: max(c.vendor_name),
      model_name: max(c.model_name),
      devices: count(c.device_id, :distinct)
    })
    |> Repo.all()
  end
end
