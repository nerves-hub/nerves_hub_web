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
  """

  import Ecto.Query

  alias NervesHub.ComponentArtifacts.ComponentArtifact
  alias NervesHub.ComponentUpdates.ComponentStatus
  alias NervesHub.ComponentUpdates.DeviceUpdate
  alias NervesHub.DeviceLink.DeviceInfo
  alias NervesHub.Devices.Components
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.DeviceComponent
  alias NervesHub.Firmwares.Firmware
  alias NervesHub.ManagedDeployments.DeploymentGroup
  alias NervesHub.ManagedDeployments.DeploymentRelease
  alias NervesHub.ManagedDeployments.ReleaseComponentArtifact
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
  release asked for. `:none` when the device is to be sent nothing: it isn't in
  an active group, its updates are Off, or it doesn't run its release's
  firmware yet.
  """
  @spec target_versions(pos_integer(), DateTime.t()) :: {:ok, [artifact_payload()]} | :none
  def target_versions(device_id, %DateTime{} = now \\ DateTime.utc_now()) do
    case current_release_id(device_id) do
      nil ->
        :none

      release_id ->
        artifacts =
          ReleaseComponentArtifact
          |> where(deployment_release_id: ^release_id)
          |> join(:inner, [rca], a in assoc(rca, :component_artifact))
          |> order_by([rca], asc: rca.namespace, asc: rca.vendor, asc: rca.model, asc: rca.key)
          |> select([_rca, a], a)
          |> Repo.all()

        update_ids = update_ids(device_id, release_id, artifacts, now)
        expires_at = DateTime.add(now, @url_lifetime_seconds, :second)

        {:ok, Enum.map(artifacts, &artifact_payload(&1, Map.fetch!(update_ids, &1.id), expires_at))}
    end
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

  defp artifact_payload(%ComponentArtifact{} = artifact, update_id, expires_at) do
    %{
      "update_id" => update_id,
      "namespace" => artifact.namespace,
      "vendor" => artifact.vendor,
      "model" => artifact.model,
      "key" => artifact.key,
      "version" => artifact.version,
      "label" => artifact.label,
      "format" => Atom.to_string(artifact.format),
      "url" => Uploads.url(artifact.storage_key, signed: [expires_in: @url_lifetime_seconds]),
      "size" => artifact.size,
      "sha256" => artifact.sha256,
      "expires_at" => DateTime.to_iso8601(DateTime.truncate(expires_at, :second))
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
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
        inserted_at: now,
        updated_at: now
      }

      _ =
        Repo.insert_all(ComponentStatus, [row],
          on_conflict: status_conflict_update(),
          conflict_target: [:device_component_update_id, :device_component_id]
        )

      :ok
    end
  end

  def record_status(_device_info, _payload), do: {:error, :malformed}

  # The latest report replaces the one before it. An `installed` sent again,
  # as a device does when it rejoins, keeps what a snapshot settled it as.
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

  Done when the component reports the artifact's version under its key, can't
  confirm when it has never reported the key, failed otherwise. One the
  snapshot leaves out, or lists as unreachable, waits for the next. Only an
  `installed` update gets an outcome here: a component that reports the
  version without one is done by its versions, which the rollout reads.
  """
  @spec settle(DeviceInfo.t(), [Components.entry()]) :: :ok
  def settle(%DeviceInfo{device_id: device_id}, entries) when is_list(entries) do
    ComponentStatus
    |> where(device_id: ^device_id, status: :installed)
    |> where([s], is_nil(s.outcome))
    |> join(:inner, [s], c in assoc(s, :device_component))
    |> join(:inner, [s], u in assoc(s, :device_component_update))
    |> join(:inner, [_s, _c, u], a in assoc(u, :component_artifact))
    |> select([s, c, _u, a], {s.id, c.namespace, c.serial, a.key, a.version})
    |> Repo.all()
    |> settle_each(Map.new(entries, &{{&1.namespace, &1.serial}, &1}))
  end

  defp settle_each([], _entries), do: :ok

  defp settle_each(undecided, entries) do
    now = DateTime.utc_now()

    Enum.each(undecided, fn {id, namespace, serial, key, version} ->
      case Map.get(entries, {namespace, serial}) do
        %{reachable: true, versions: versions} ->
          {outcome, reported} = outcome(Map.get(versions, key), version)

          ComponentStatus
          |> where(id: ^id, status: :installed)
          |> where([s], is_nil(s.outcome))
          |> Repo.update_all(set: [outcome: outcome, reported_version: reported, updated_at: now])

        _missing ->
          :ok
      end
    end)
  end

  defp outcome(version, version), do: {:done, nil}
  defp outcome(nil, _version), do: {:unconfirmed, nil}
  defp outcome(reported, _version), do: {:failed, reported}
end
