defmodule NervesHub.ComponentUpdates do
  @moduledoc """
  Updates to what a device's components hold, as docs/components.md lays them
  out under Updates.

  NervesHub tells a device what its deployment group's current release carries
  (`target_versions/2`) while its group is active, its updates aren't Off, and
  it runs the release's firmware. The orchestrator plays no part, so workflow
  steps wait for firmware only. The device picks the components, the order and
  the retries, and reports how each one is going (`record_status/2`). An
  `installed` component is settled by the next snapshot that lists it
  (`settle/2`).

  A person can also send one device a version by hand (`send_version/3`), which
  turns its updates Off. While they stay Off, that is all the device is sent.

  The device's page reads how they're going from `for_device/1`. Whatever may
  change that (a status, a settled install, a list being sent, a retry)
  sends the page `components:update_status`, on the topic its other component
  reports take. A device can send five statuses a second, so the page holds its
  reads rather than making one for each.
  """

  import Ecto.Query

  alias NervesHub.AuditLogs
  alias NervesHub.AuditLogs.DeploymentGroupTemplates
  alias NervesHub.AuditLogs.DeviceTemplates
  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentUpdates.ComponentStatus
  alias NervesHub.ComponentUpdates.DeviceUpdate
  alias NervesHub.DeviceEvents
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Components
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceComponent
  alias NervesHub.Devices.Updates
  alias NervesHub.Extensions.PubSub, as: ExtensionsPubSub
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.ManagedDeployments.ReleaseComponentArtifact
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.Uploads

  # The contract promises a URL works for at least 24 hours after it's sent.
  @url_lifetime_seconds 24 * 60 * 60

  @progress_statuses ~w(queued waiting downloading installing)

  @type artifact_payload() :: %{String.t() => term()}

  @doc """
  Every artifact the device's deployment group's current release carries, as
  `components:target_versions` sends them now.

  Each has the `update_id` it has on this device, made the first time it is
  sent and kept, so sending the list again names the same updates. A release
  that carries none gives an empty list, so the device drops what an earlier
  release asked for.

  A device whose updates are Off is sent what was sent to it by hand
  (`send_version/3`) instead. `:none` when the device is to be sent nothing:
  its updates are Off and nothing was sent by hand, it isn't in an active
  group, or it doesn't run its release's firmware yet.
  """
  @spec target_versions(pos_integer(), DateTime.t()) :: {:ok, [artifact_payload()]} | :none
  def target_versions(device_id, %DateTime{} = now \\ DateTime.utc_now()) do
    release_id = current_release_id(device_id)

    sent =
      if release_id do
        artifacts = release_artifacts(release_id)
        update_ids = update_ids(device_id, release_id, artifacts, now)
        Enum.map(artifacts, &{&1, Map.fetch!(update_ids, &1.id)})
      else
        manual_updates(device_id)
      end

    if release_id || sent != [] do
      expires_at = DateTime.add(now, @url_lifetime_seconds, :second)

      # The list may be a new release's, whose updates replace the ones an
      # open page shows.
      :ok = announce(device_id)

      {:ok, Enum.map(sent, fn {artifact, update_id} -> artifact_payload(artifact, update_id, expires_at) end)}
    else
      :none
    end
  end

  defp release_artifacts(release_id) do
    ReleaseComponentArtifact
    |> where(deployment_release_id: ^release_id)
    |> join(:inner, [rca], a in assoc(rca, :component_artifact))
    |> order_by([rca], asc: rca.namespace, asc: rca.vendor, asc: rca.model, asc: rca.key)
    |> select([_rca, a], a)
    |> Repo.all()
  end

  # Each artifact sent to the device by hand, with its `update_id`. A node on an
  # earlier release changes the mode without deleting these, so only a device
  # whose updates are Off is sent them. An artifact of a product the device has
  # since left isn't sent.
  defp manual_updates(device_id) do
    DeviceUpdate
    |> where([u], u.device_id == ^device_id and is_nil(u.deployment_release_id))
    |> join(:inner, [u], d in assoc(u, :device))
    |> join(:inner, [u, d], a in assoc(u, :component_artifact), on: a.product_id == d.product_id)
    |> where([_u, d], d.update_mode == ^:off and is_nil(d.deleted_at))
    |> order_by([_u, _d, a], asc: a.namespace, asc: a.vendor, asc: a.model, asc: a.key)
    |> select([u, _d, a], {a, u.uuid})
    |> Repo.all()
  end

  # The release a device is sent the components of: its group's current one,
  # while the group is active, the device's updates aren't Off, and it runs the
  # release's firmware.
  defp current_release_id(device_id) do
    Device
    |> where([d], d.id == ^device_id and is_nil(d.deleted_at) and d.update_mode != ^:off)
    |> join(:inner, [d], dg in DeploymentGroup, on: dg.id == d.deployment_id and dg.product_id == d.product_id)
    |> where([_d, dg], dg.is_active)
    |> join(:inner, [_d, dg], r in DeploymentRelease, on: r.id == dg.current_deployment_release_id)
    |> join(:inner, [_d, _dg, r], f in Firmware, on: f.id == r.firmware_id)
    |> where([d, _dg, _r, f], f.uuid == fragment("?->>'uuid'", d.firmware_metadata))
    |> select([_d, _dg, r], r.id)
    |> Repo.one()
  end

  # Makes each artifact's update on this device the first time it is sent, and
  # reads back the latest of each (a retry is a later one).
  defp update_ids(_device_id, _release_id, [], _now), do: %{}

  defp update_ids(device_id, release_id, artifacts, now) do
    rows =
      Enum.map(artifacts, fn artifact ->
        %{
          uuid: Ecto.UUID.generate(),
          device_id: device_id,
          deployment_release_id: release_id,
          component_artifact_id: artifact.id,
          retry: 0,
          inserted_at: now
        }
      end)

    _ =
      Repo.insert_all(DeviceUpdate, rows,
        on_conflict: :nothing,
        conflict_target: [:device_id, :deployment_release_id, :component_artifact_id, :retry]
      )

    DeviceUpdate
    |> where(device_id: ^device_id, deployment_release_id: ^release_id)
    |> where([u], u.component_artifact_id in ^Enum.map(artifacts, & &1.id))
    |> distinct([u], u.component_artifact_id)
    |> order_by([u], asc: u.component_artifact_id, desc: u.retry)
    |> select([u], {u.component_artifact_id, u.uuid})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Sends `artifact` to one device by hand.

  The device's updates are turned Off, and while they stay Off it is sent only
  what was sent by hand, one artifact per model (`target_versions/2`). That
  includes a device that manages its own updates, since it would be sent its
  release's list too.

  The updates its releases sent are deleted: the device cancels them and never
  tries their `update_id`s again, so the release has to go out under new ones.

  `{:error, :no_component}` when the device has no component of the artifact's
  model.
  """
  @spec send_version(Device.t(), ComponentArtifact.t(), AuditLogs.actor()) ::
          {:ok, Device.t()} | {:error, :no_component}
  def send_version(
        %Device{product_id: product_id, deleted_at: nil} = device,
        %ComponentArtifact{product_id: product_id} = artifact,
        actor
      ) do
    model = artifact |> Map.take([:namespace, :vendor, :model]) |> Map.to_list()

    if DeviceComponent |> where(device_id: ^device.id) |> where(^model) |> Repo.exists?() do
      {:ok, device} =
        Repo.transact(fn ->
          # Two sends at once would otherwise each miss the other's update, and
          # `device` may have been read before its mode last changed.
          mode =
            Device
            |> where(id: ^device.id)
            |> select([d], d.update_mode)
            |> lock("FOR NO KEY UPDATE")
            |> Repo.one!()

          device = %{device | update_mode: mode}

          {:ok, device} =
            if device.update_mode == :off, do: {:ok, device}, else: Updates.save_update_mode(device, :off, actor)

          _ =
            DeviceUpdate
            |> where(device_id: ^device.id)
            |> where(
              [u],
              not is_nil(u.deployment_release_id) or
                u.component_artifact_id in subquery(ComponentArtifact |> where(^model) |> select([a], a.id))
            )
            |> Repo.delete_all()

          DeviceTemplates.audit_component_version_sent(actor, device, artifact)
          _ = Repo.insert!(%DeviceUpdate{device_id: device.id, component_artifact_id: artifact.id})
          {:ok, device}
        end)

      # `save_update_mode/3` announced the device before the commit, when a
      # listener could still read the old mode.
      _ = DeviceEvents.updated(device)
      :ok = ExtensionsPubSub.send_to_extension(device.id, :components, :push_target_versions)
      :ok = announce(device.id)
      {:ok, device}
    else
      {:error, :no_component}
    end
  end

  @doc """
  Deletes what was sent to a device by hand (`send_version/3`).

  Called in the transaction that changes the device's update mode, whichever way
  it changes, so nothing sent before is sent again when updates next go Off.
  Any update its release has goes with them: a list made as the version was sent
  can have added one after `send_version/3` deleted them, and the device
  cancelled it.
  """
  @spec delete_manual_updates(pos_integer()) :: :ok
  def delete_manual_updates(device_id) do
    updates = where(DeviceUpdate, device_id: ^device_id)
    _ = if updates |> where([u], is_nil(u.deployment_release_id)) |> Repo.exists?(), do: Repo.delete_all(updates)

    :ok
  end

  @doc """
  Called once a device's new update mode is committed.

  A device whose updates are on is sent its release's list. Either way the
  updates its page shows may have changed, which is announced.
  """
  @spec update_mode_changed(Device.t()) :: :ok
  def update_mode_changed(%Device{id: device_id, update_mode: mode}) do
    if mode != :off, do: :ok = ExtensionsPubSub.send_to_extension(device_id, :components, :send_target_versions)

    announce(device_id)
  end

  defp artifact_payload(%ComponentArtifact{} = artifact, update_id, expires_at) do
    %{
      "update_id" => update_id,
      "namespace" => artifact.namespace,
      "vendor" => artifact.vendor,
      "model" => artifact.model,
      "key" => artifact.key,
      "version" => artifact.version,
      "label" => artifact.label,
      "format" => Atom.to_string(artifact.format)
    }
    |> Map.merge(format_payload(artifact, expires_at))
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  # A registry image names the image, pinned by digest, and every other
  # format is a file to download, which for an image archive also gives the
  # platform it holds and the digest its `index.json` points to.
  defp format_payload(%ComponentArtifact{format: :image_reference, details: details}, _expires_at) do
    %{
      "reference" => details["reference"],
      "tag" => details["tag"],
      "manifest_digests" => if(details["manifest_digests"] != [], do: details["manifest_digests"])
    }
  end

  defp format_payload(%ComponentArtifact{format: :docker_archive, details: details} = artifact, expires_at) do
    artifact
    |> file_payload(expires_at)
    |> Map.merge(%{"platform" => details["platform"], "index_digest" => details["index_digest"]})
  end

  defp format_payload(%ComponentArtifact{} = artifact, expires_at), do: file_payload(artifact, expires_at)

  defp file_payload(artifact, expires_at) do
    %{
      "url" => Uploads.url(artifact.storage_key, signed: [expires_in: @url_lifetime_seconds]),
      "size" => artifact.size,
      "sha256" => artifact.sha256,
      "expires_at" => DateTime.to_iso8601(DateTime.truncate(expires_at, :second))
    }
  end

  @doc """
  Whether a `components:update_status` only says how far an update has got.

  The contract lets a device drop progress over its rate limit, but never
  `installed`, `retrying` or `failed`, so those are limited apart from it.
  """
  @spec progress?(map()) :: boolean()
  def progress?(%{"status" => status}) when status in @progress_statuses, do: true
  def progress?(_payload), do: false

  @doc """
  Records a `components:update_status` from the device.

  `:ignored` for an `update_id` that isn't one of this device's, or a serial
  that isn't a component of the artifact's model on the device, as the
  contract says. `{:error, reason}` for a report that doesn't follow it.
  """
  @spec record_status(DeviceInfo.t(), map()) :: :ok | :ignored | {:error, atom()}
  def record_status(%DeviceInfo{device_id: device_id}, payload) when is_map(payload) do
    with {:ok, report} <- parse_status(payload),
         {:ok, update_id, component_id} <- find_component(device_id, report) do
      now = DateTime.utc_now()

      row = %{
        device_component_update_id: update_id,
        device_component_id: component_id,
        device_id: device_id,
        status: report.status,
        progress: report.progress,
        attempt: report.attempt,
        reason: report.reason,
        detail: report.detail,
        outcome: if(report.status == :failed, do: :failed),
        reported_version: nil,
        started_at: if(report.status not in [:queued, :waiting], do: now),
        status_since: now,
        inserted_at: now,
        updated_at: now
      }

      _ =
        Repo.insert_all(ComponentStatus, [row],
          on_conflict: status_conflict_update(),
          conflict_target: [:device_component_update_id, :device_component_id]
        )

      announce(device_id)
    end
  end

  def record_status(_device_info, _payload), do: {:error, :malformed}

  # The latest report replaces the one before it. A status sent again, as a
  # device does with its latest whenever it's sent its list, isn't a new one:
  # it keeps when the component got to it, and an `installed` keeps what a
  # snapshot settled it as. An update that had ended and is going again, on a
  # device that forgot it had, starts afresh.
  defp status_conflict_update() do
    from(s in ComponentStatus,
      update: [
        set: [
          status: fragment("EXCLUDED.status"),
          progress: fragment("EXCLUDED.progress"),
          attempt: fragment("EXCLUDED.attempt"),
          reason: fragment("EXCLUDED.reason"),
          detail: fragment("EXCLUDED.detail"),
          outcome:
            fragment(
              "CASE WHEN EXCLUDED.status = 'installed' AND ? = 'installed' THEN ? ELSE EXCLUDED.outcome END",
              s.status,
              s.outcome
            ),
          reported_version:
            fragment(
              "CASE WHEN EXCLUDED.status = 'installed' AND ? = 'installed' THEN ? ELSE EXCLUDED.reported_version END",
              s.status,
              s.reported_version
            ),
          started_at:
            fragment(
              "CASE WHEN ? IS NULL OR EXCLUDED.status = ? THEN coalesce(?, EXCLUDED.started_at) ELSE EXCLUDED.started_at END",
              s.outcome,
              s.status,
              s.started_at
            ),
          status_since:
            fragment(
              "CASE WHEN EXCLUDED.status = ? THEN ? ELSE EXCLUDED.status_since END",
              s.status,
              s.status_since
            ),
          updated_at: fragment("EXCLUDED.updated_at")
        ]
      ]
    )
  end

  defp find_component(device_id, report) do
    DeviceUpdate
    |> where(device_id: ^device_id, uuid: ^report.update_id)
    |> join(:inner, [u], a in assoc(u, :component_artifact))
    |> join(:inner, [u, a], c in DeviceComponent,
      on:
        c.device_id == u.device_id and c.namespace == a.namespace and c.serial == ^report.serial and
          c.vendor == a.vendor and c.model == a.model
    )
    |> select([u, _a, c], {u.id, c.id})
    |> Repo.one()
    |> case do
      {update_id, component_id} -> {:ok, update_id, component_id}
      nil -> :ignored
    end
  end

  defp parse_status(payload) do
    with {:ok, update_id} <- update_id(payload["update_id"]),
         {:ok, serial} <- serial(payload["serial"]),
         {:ok, status} <- enum(payload["status"], ComponentStatus.statuses()),
         {:ok, reason} <- reason(status, payload["reason"]),
         {:ok, progress} <- optional_integer(payload["progress"], 0..100),
         {:ok, attempt} <- optional_integer(payload["attempt"], 1..1_000_000),
         {:ok, detail} <- detail(payload["detail"]) do
      {:ok,
       %{
         update_id: update_id,
         serial: serial,
         status: status,
         reason: reason,
         progress: progress,
         attempt: attempt,
         detail: detail
       }}
    end
  end

  defp update_id(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :bad_update_id}
    end
  end

  defp update_id(_value), do: {:error, :bad_update_id}

  # A serial is checked against the stored components, which kept it at
  # most this long.
  defp serial(value) when is_binary(value) and byte_size(value) in 1..255 do
    if String.valid?(value) and not String.contains?(value, <<0>>), do: {:ok, value}, else: {:error, :bad_serial}
  end

  defp serial(_value), do: {:error, :bad_serial}

  defp enum(value, allowed) when is_binary(value) do
    case Enum.find(allowed, &(Atom.to_string(&1) == value)) do
      nil -> {:error, :bad_status}
      atom -> {:ok, atom}
    end
  end

  defp enum(_value, _allowed), do: {:error, :bad_status}

  # `retrying` and `failed` say why; the other statuses have no reason.
  defp reason(status, value) when status in [:retrying, :failed] do
    case enum(value, ComponentStatus.reasons()) do
      {:ok, reason} -> {:ok, reason}
      {:error, _} -> {:error, :bad_reason}
    end
  end

  defp reason(_status, _value), do: {:ok, nil}

  defp optional_integer(nil, _range), do: {:ok, nil}

  defp optional_integer(value, range) when is_integer(value),
    do: if(value in range, do: {:ok, value}, else: {:error, :out_of_range})

  defp optional_integer(_value, _range), do: {:error, :not_an_integer}

  defp detail(nil), do: {:ok, nil}

  # Cut by code points, as the column counts them: a grapheme can be several.
  # Postgres won't store a NUL.
  defp detail(value) when is_binary(value) do
    if String.valid?(value) and not String.contains?(value, <<0>>) do
      value
      |> String.trim()
      |> String.codepoints()
      |> Enum.take(ComponentStatus.max_detail_length())
      |> Enum.join()
      |> case do
        "" -> {:ok, nil}
        detail -> {:ok, detail}
      end
    else
      {:error, :bad_detail}
    end
  end

  defp detail(_value), do: {:error, :bad_detail}

  @doc """
  Settles each of the device's `installed` updates that `entries`, a parsed
  snapshot, lists as reachable.

  Done when the component reports the artifact's version, or one of its
  alternate versions, under its key, can't confirm when it has never
  reported the key, failed otherwise. One the snapshot leaves out, or lists
  as unreachable, waits for the next. Only an `installed` update gets an
  outcome here: a component that reports the version without one is done by
  its versions, which the rollout reads.
  """
  @spec settle(DeviceInfo.t(), [Components.entry()]) :: :ok
  def settle(%DeviceInfo{device_id: device_id}, entries) when is_list(entries) do
    entries = Map.new(entries, &{{&1.namespace, &1.serial}, &1})

    settled =
      ComponentStatus
      |> where(device_id: ^device_id, status: :installed)
      |> where([s], is_nil(s.outcome))
      |> join(:inner, [s], c in assoc(s, :device_component))
      |> join(:inner, [s], u in assoc(s, :device_component_update))
      |> join(:inner, [_s, _c, u], a in assoc(u, :component_artifact))
      |> select([s, c, _u, a], {s.id, c.namespace, c.serial, a.key, a.version, a.alternate_versions})
      |> Repo.all()
      |> Enum.count(&settle_one(&1, entries, DateTime.utc_now()))

    if settled > 0, do: announce(device_id), else: :ok
  end

  # Whether the snapshot listed the component as reachable, which settles it.
  defp settle_one({id, namespace, serial, key, version, alternates}, entries, now) do
    case Map.get(entries, {namespace, serial}) do
      %{reachable: true, versions: versions} ->
        {outcome, reported} = outcome(Map.get(versions, key), [version | alternates])

        {_count, _} =
          ComponentStatus
          |> where(id: ^id, status: :installed)
          |> where([s], is_nil(s.outcome))
          |> Repo.update_all(set: [outcome: outcome, reported_version: reported, status_since: now, updated_at: now])

        true

      _missing ->
        false
    end
  end

  defp outcome(nil, _versions), do: {:unconfirmed, nil}

  defp outcome(reported, versions) do
    if reported in versions, do: {:done, nil}, else: {:failed, reported}
  end

  @typedoc """
  An update on one of a device's components, as the device's page shows it.

  `state` is how it's going, or what it came to: `:failed`, whether the device
  said so or the component still reports another version, and `:unconfirmed`
  when it was installed on a component that has never reported the key.
  `release` is the version of the release that sent it, and
  `deployment_group` its group's name, both `nil` for one sent by hand.
  """
  @type component_update() :: %{
          state: ComponentStatus.status() | :unconfirmed,
          status: ComponentStatus.t(),
          artifact: ComponentArtifact.t(),
          deployment_group: String.t() | nil,
          release: String.t() | nil
        }

  # Which of a component's updates its page shows where it has room for one:
  # one that needs a person, then what the device is doing now, then what it
  # has yet to do.
  @shown_order [:failed, :retrying, :installing, :downloading, :installed, :waiting, :queued, :unconfirmed]

  @doc """
  The updates on each of the device's components, by component id, for its
  page. A component with none has no entry.

  Only the ones its deployment group's current release sent, or a person sent
  by hand, and the newest retry of each. One that's done isn't here: the
  component reports the artifact's version, whatever its update last said. Nor
  is one that was done on a component that has reported another version since,
  which the rollout counts as pending again.

  A component can have an update for each of its `versions` keys. The one to
  show where there's room for one is first.
  """
  @spec for_device(Device.t()) :: %{pos_integer() => [component_update(), ...]}
  def for_device(%Device{id: device_id}) do
    standing_query()
    |> where([status: s], s.device_id == ^device_id)
    |> where([status: s], is_nil(s.outcome) or s.outcome != :done)
    |> where([update: u, device: d, artifact: a], not is_nil(u.deployment_release_id) or a.product_id == d.product_id)
    |> join(:left, [update: u], r in DeploymentRelease, on: r.id == u.deployment_release_id, as: :release)
    |> join(:left, [release: r], f in Firmware, on: f.id == r.firmware_id, as: :firmware)
    |> select([status: s, artifact: a, group: dg, firmware: f], %{
      status: s,
      artifact: a,
      deployment_group: dg.name,
      release: f.version
    })
    |> Repo.all()
    |> Enum.map(&Map.put(&1, :state, state(&1.status)))
    |> Enum.sort_by(&{Enum.find_index(@shown_order, fn state -> state == &1.state end), &1.artifact.key})
    |> Enum.group_by(& &1.status.device_component_id)
  end

  defp state(%ComponentStatus{outcome: nil, status: status}), do: status
  defp state(%ComponentStatus{outcome: outcome}), do: outcome

  @doc """
  What the device's page shows of its components: each one, the updates on
  each (`for_device/1`), and when the device last said anything about either,
  or `nil` when nothing says.
  """
  @spec device_components(Device.t()) :: %{
          components: [DeviceComponent.t()],
          updates: %{pos_integer() => [component_update(), ...]},
          reported_at: DateTime.t() | nil
        }
  def device_components(%Device{} = device) do
    case Components.list_for_device(device) do
      [] ->
        %{components: [], updates: %{}, reported_at: nil}

      components ->
        updates = for_device(device)
        %{components: components, updates: updates, reported_at: reported_at(device, components, updates)}
    end
  end

  @doc """
  The device's components and the updates each is due.

  For whatever outside NervesHub waits on them. Unlike `device_components/1`,
  that includes the updates the device hasn't said anything about yet, as
  `:pending`.
  """
  @spec progress(Device.t()) :: %{
          components: [DeviceComponent.t()],
          updates: %{pos_integer() => [%{artifact: ComponentArtifact.t(), state: atom(), status: ComponentStatus.t()}]}
        }
  def progress(%Device{id: device_id} = device) do
    components = Components.list_for_device(device)
    updates = for_device(device)

    due =
      case current_release_id(device_id) do
        nil -> for {artifact, _update_id} <- manual_updates(device_id), do: artifact
        release_id -> release_artifacts(release_id)
      end

    pending =
      for component <- components,
          artifact <- due,
          Map.take(component, [:namespace, :vendor, :model]) == Map.take(artifact, [:namespace, :vendor, :model]),
          component.versions[artifact.key] not in ComponentArtifact.versions(artifact),
          not Enum.any?(Map.get(updates, component.id, []), &(&1.artifact.id == artifact.id)) do
        {component.id, %{artifact: artifact, state: :pending, status: %ComponentStatus{}}}
      end

    pending = Enum.group_by(pending, &elem(&1, 0), &elem(&1, 1))
    %{components: components, updates: Map.merge(updates, pending, fn _id, going, due -> going ++ due end)}
  end

  defp reported_at(device, components, updates) do
    statuses = for {_component_id, updates} <- updates, update <- updates, do: update.status.updated_at

    [Components.reported_at(device, components) | statuses]
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
  end

  @doc "Whether an update `for_device/1` gave is still going, rather than failed or one nothing can confirm."
  @spec going?(component_update()) :: boolean()
  def going?(%{state: state}), do: state not in [:failed, :unconfirmed]

  @type failure() :: %{
          device: %{id: pos_integer(), identifier: String.t()},
          deployment_group: %{id: pos_integer(), name: String.t()},
          component: DeviceComponent.t(),
          artifact: ComponentArtifact.t(),
          status: ComponentStatus.t()
        }

  @doc """
  The newest `limit` components of `model` in `product` whose update failed
  and stays failed, with how many there are in all.

  A component stays failed while its latest update, from the current release
  of its device's group, ended failed and it doesn't report the artifact's
  version. These are what `retry_failures/3` sends again.
  """
  @spec failures(Product.t(), map(), pos_integer()) :: {[failure()], non_neg_integer()}
  def failures(%Product{} = product, model, limit) do
    query = failures_query(product, model)

    rows =
      query
      |> order_by([status: s], desc: coalesce(s.status_since, s.updated_at), desc: s.id)
      |> limit(^limit)
      |> select([status: s, component: c, artifact: a, device: d, group: dg], %{
        device: %{id: d.id, identifier: d.identifier},
        deployment_group: %{id: dg.id, name: dg.name},
        component: c,
        artifact: a,
        status: s
      })
      |> Repo.all()

    {rows, Repo.aggregate(query, :count)}
  end

  @doc """
  Sends every update `failures/3` lists for `model` again, each as a new
  update with a new `update_id` (the next `retry`), and tells each device to
  ask for its list. A device on the same release sends its new update's
  status from then on; one that fails it again is listed by `failures/3` again.

  A component that shares a failed update with others on its device is
  retried along with them. `{:ok, devices}` says how many devices were
  sent one. Each deployment group's audit log records it.
  """
  @spec retry_failures(Product.t(), map(), AuditLogs.actor()) :: {:ok, non_neg_integer()}
  def retry_failures(%Product{} = product, model, actor) do
    updates =
      product
      |> failures_query(model)
      |> distinct(true)
      |> select([update: u, group: dg], %{
        device_id: u.device_id,
        deployment_release_id: u.deployment_release_id,
        component_artifact_id: u.component_artifact_id,
        retry: u.retry,
        deployment_group_id: dg.id
      })
      |> Repo.all()

    now = DateTime.utc_now()

    updates
    |> Enum.map(fn update ->
      update
      |> Map.take([:device_id, :deployment_release_id, :component_artifact_id])
      |> Map.merge(%{uuid: Ecto.UUID.generate(), retry: update.retry + 1, inserted_at: now})
    end)
    |> Enum.chunk_every(1_000)
    |> Enum.each(fn rows ->
      Repo.insert_all(DeviceUpdate, rows,
        on_conflict: :nothing,
        conflict_target: [:device_id, :deployment_release_id, :component_artifact_id, :retry]
      )
    end)

    audit_retries(actor, model, updates)

    device_ids = updates |> Enum.map(& &1.device_id) |> Enum.uniq()

    Enum.each(device_ids, fn device_id ->
      ExtensionsPubSub.send_to_extension(device_id, :components, :send_target_versions)
      # The failure is behind it now, whether or not the device is there to be
      # sent the list.
      announce(device_id)
    end)

    {:ok, length(device_ids)}
  end

  # One entry for each group, on the group, as a workflow step's retry is.
  defp audit_retries(_actor, _model, []), do: :ok

  defp audit_retries(actor, model, updates) do
    label = DeviceComponent.model_label(Map.merge(%{vendor_name: nil, model_name: nil}, model))
    counts = Enum.frequencies_by(updates, & &1.deployment_group_id)

    DeploymentGroup
    |> where([dg], dg.id in ^Map.keys(counts))
    |> Repo.all()
    |> Enum.each(fn deployment_group ->
      DeploymentGroupTemplates.audit_component_updates_retried(
        actor,
        deployment_group,
        label,
        counts[deployment_group.id]
      )
    end)
  end

  # The failed updates that still stand on `model`'s components.
  defp failures_query(%Product{id: product_id}, %{namespace: namespace, vendor: vendor, model: model}) do
    standing_query()
    |> where(
      [artifact: a],
      a.product_id == ^product_id and a.namespace == ^namespace and a.vendor == ^vendor and a.model == ^model
    )
    |> where([status: s, update: u], s.outcome == :failed and not is_nil(u.deployment_release_id))
  end

  # The statuses that still say something about a component: from the latest
  # retry of an artifact on the device, sent by the current release of the
  # device's group or by hand, on a component that doesn't report the
  # artifact's version, or one of its alternate versions, now.
  defp standing_query() do
    newer =
      DeviceUpdate
      |> where([n], n.device_id == parent_as(:update).device_id)
      |> where([n], n.deployment_release_id == parent_as(:update).deployment_release_id)
      |> where([n], n.component_artifact_id == parent_as(:update).component_artifact_id)
      |> where([n], n.retry > parent_as(:update).retry)

    ComponentStatus
    |> from(as: :status)
    |> join(:inner, [status: s], u in DeviceUpdate, on: u.id == s.device_component_update_id, as: :update)
    |> where(not exists(newer))
    |> join(:inner, [update: u], a in ComponentArtifact, on: a.id == u.component_artifact_id, as: :artifact)
    |> join(:inner, [update: u], d in Device, on: d.id == u.device_id and is_nil(d.deleted_at), as: :device)
    |> join(:left, [update: u, device: d], dg in DeploymentGroup,
      on: dg.id == d.deployment_id and dg.current_deployment_release_id == u.deployment_release_id,
      as: :group
    )
    |> where(
      [update: u, device: d, group: dg],
      not is_nil(dg.id) or (is_nil(u.deployment_release_id) and d.update_mode == ^:off)
    )
    |> join(:inner, [status: s], c in DeviceComponent, on: c.id == s.device_component_id, as: :component)
    |> where(
      [component: c, artifact: a],
      not fragment(
        "coalesce(? ->> ? = ANY(array_prepend(?, ?)), false)",
        c.versions,
        a.key,
        a.version,
        a.alternate_versions
      )
    )
  end

  # Tells an open page of the device that how its updates are going may have
  # changed. An event of its own, since the others have the page read more
  # than this changes.
  defp announce(device_id), do: ExtensionsPubSub.broadcast_report(device_id, "components:update_status", %{})
end
