defmodule NervesHub.Devices.ConnectionRefusals do
  @moduledoc """
  Tells a product's members about devices that can't connect.

  A device that is refused is only told that it was, so the people looking
  after it have nothing to go on. `NervesHub.DeviceLink.Authentication` reports
  each refusal it can tie to a product here, and one that goes on for
  10 minutes becomes a product notification.

  The wait matters. A device whose clock is behind is normally refused once:
  NervesHubLink 2.13.0 and later reads the server's time from the refusal and
  connects on its next try, and other clients connect once NTP has set the
  clock. Every client retries within about 90 seconds, so a device still being
  refused after the wait isn't getting in by itself.

  Refusals go on until the device connects, which deletes them along with their
  notification (`clear/2`), or until there's been none for a day, after which
  the next starts again. Members are notified once while they go on, so a
  notification somebody dismisses stays dismissed.

  Some refusals name no device: the wrong secret for a product's key, or a
  deactivated secret used for a device the product doesn't have. No connection
  can show those were put right, so their notification is taken back once
  there's been no refusal for a day (`delete_ended/1`).

  A refused device retries constantly, so each node counts one a minute for
  each. Every attempt that names a device is also kept as history in ClickHouse
  (`NervesHub.Devices.DeviceConnectionRefusalHistory`) when analytics is on,
  which plays no part in any of the above.
  """

  import Ecto.Query

  alias NervesHub.Analytics.Buffer
  alias NervesHub.Devices.ConnectionRefusal
  alias NervesHub.Devices.DeviceConnectionRefusalHistory
  alias NervesHub.Helpers.JSONB
  alias NervesHub.ProductNotifications
  alias NervesHub.Products.Notification
  alias NervesHub.RateLimit.ConnectionRefusals, as: RateLimit
  alias NervesHub.Repo

  @notify_after_seconds 10 * 60
  @over_after_seconds 24 * 60 * 60

  # One a minute for each device, on each node.
  @tokens_per_sec 1
  @max_capacity 60
  @token_cost 60

  # The subject goes in the notification's event key, a `varchar(255)`, after
  # its kind.
  @max_subject_bytes 200

  @typedoc """
  A refusal to report.

  `subject` is what the refusals are counted by, `identifier` the device whose
  connecting clears them, or `nil` if it can't be named, and `metadata` what
  the notification's copy reads.
  """
  @type refusal() :: %{
          product_id: pos_integer(),
          kind: Notification.refusal_kind(),
          subject: String.t(),
          identifier: String.t() | nil,
          metadata: map()
        }

  @doc """
  Report a refused connection: keep it as history, and record it unless this
  node recorded one for the same subject in the last minute.

  A name PostgreSQL can't store, or one too long to key a notification by, is
  left out of both: it comes from the device, and the device is refused either
  way.
  """
  @spec report(refusal()) :: :ok
  def report(%{product_id: product_id, kind: kind, subject: subject, identifier: identifier} = refusal) do
    with true <- storable?(subject) and (is_nil(identifier) or storable?(identifier)),
         :ok = write_history(refusal),
         {:allow, _count} <-
           RateLimit.hit("#{product_id}-#{kind}-#{subject}", @tokens_per_sec, @max_capacity, @token_cost) do
      _ = record(refusal)
      :ok
    else
      _ -> :ok
    end
  end

  @doc """
  Record a refused connection, notifying the product's members if the device
  has been refused for long enough.

  `:waiting` while it hasn't, `:notified` as it raises the notification, and
  from then on `:repeated`, or `:dismissed` once somebody has dismissed it.
  `report/1` is this with a limit on how often.
  """
  @spec record(refusal(), DateTime.t()) :: :waiting | :notified | :repeated | :dismissed
  def record(%{product_id: product_id} = refusal, at \\ DateTime.utc_now()) do
    at = DateTime.truncate(at, :second)

    # The upsert locks the row, so when a device is refused by two nodes at
    # once only one of them raises the notification.
    {:ok, outcome} =
      Repo.transact(fn ->
        row = upsert!(refusal, at)

        cond do
          row.notified_at ->
            {:ok, ProductNotifications.repeat_connection_refused_notification(refusal)}

          DateTime.diff(at, row.first_refused_at) >= @notify_after_seconds ->
            _ = ProductNotifications.create_connection_refused_notification!(refusal, broadcast: false)
            {1, _} = Repo.update_all(where(ConnectionRefusal, id: ^row.id), set: [notified_at: at])
            {:ok, :notified}

          true ->
            {:ok, :waiting}
        end
      end)

    if outcome in [:notified, :repeated], do: :ok = ProductNotifications.broadcast(product_id, "created")

    outcome
  end

  @doc """
  The device has connected to the product, so forget what it was refused for
  and take back any notification about it.

  Called on every connection, nearly all of which have nothing to clear and
  cost one indexed read.
  """
  @spec clear(pos_integer(), String.t()) :: :ok
  def clear(product_id, identifier) do
    refusals = where(ConnectionRefusal, product_id: ^product_id, identifier: ^identifier)

    if Repo.exists?(refusals) do
      {:ok, resolved} =
        Repo.transact(fn ->
          {_count, cleared} = refusals |> select([r], {r.kind, r.subject}) |> Repo.delete_all()
          ProductNotifications.resolve_connection_refused_notifications!(product_id, cleared, broadcast: false)
        end)

      if resolved == :resolved, do: :ok = ProductNotifications.broadcast(product_id, "resolved")
    end

    :ok
  end

  @doc """
  Deletes the refusals that stopped over a day ago.

  One that names a device is kept while its notification is up, for the device
  to take back by connecting. One that names none takes its notification with
  it, as nothing else would.
  """
  @spec delete_ended(DateTime.t()) :: :ok
  def delete_ended(now \\ DateTime.utc_now()) do
    over = now |> DateTime.add(-@over_after_seconds, :second) |> DateTime.truncate(:second)
    ended = where(ConnectionRefusal, [r], r.last_refused_at < ^over)

    :ok = delete_unnamed(ended)

    _ =
      from(ended, as: :refusal)
      |> where([r], not exists(ProductNotifications.connection_refused_query(:refusal)))
      |> Repo.delete_all()

    :ok
  end

  defp delete_unnamed(ended) do
    {:ok, resolved} =
      Repo.transact(fn ->
        {_count, unnamed} =
          ended
          |> where([r], is_nil(r.identifier))
          |> select([r], {r.product_id, {r.kind, r.subject}})
          |> Repo.delete_all()

        resolved =
          for {product_id, refusals} <- Enum.group_by(unnamed, &elem(&1, 0), &elem(&1, 1)),
              {:ok, :resolved} ==
                ProductNotifications.resolve_connection_refused_notifications!(product_id, refusals, broadcast: false),
              do: product_id

        {:ok, resolved}
      end)

    Enum.each(resolved, &ProductNotifications.broadcast(&1, "resolved"))
  end

  # An attempt that names no device isn't part of any device's history. That
  # leaves out every name a deactivated secret, which may have leaked, is used
  # under for a device the product doesn't have.
  defp write_history(%{identifier: nil}), do: :ok

  defp write_history(%{product_id: product_id, kind: kind, identifier: identifier, metadata: metadata}) do
    if Application.get_env(:nerves_hub, :analytics_enabled) do
      Buffer.insert(
        DeviceConnectionRefusalHistory,
        DeviceConnectionRefusalHistory.changeset(%{
          timestamp: DateTime.utc_now(),
          product_id: product_id,
          identifier: identifier,
          kind: Atom.to_string(kind),
          clock_offset_seconds: metadata[:clock_offset_seconds],
          key: metadata[:key] || "",
          key_identifier: metadata[:key_identifier] || ""
        })
      )
    end

    :ok
  end

  defp upsert!(%{product_id: product_id, kind: kind, subject: subject, identifier: identifier}, at) do
    over = DateTime.add(at, -@over_after_seconds, :second)

    Repo.insert!(
      %ConnectionRefusal{
        product_id: product_id,
        kind: kind,
        subject: subject,
        identifier: identifier,
        first_refused_at: at,
        last_refused_at: at
      },
      conflict_target: [:product_id, :kind, :subject],
      on_conflict:
        from(r in ConnectionRefusal,
          update: [
            set: [
              identifier: fragment("EXCLUDED.identifier"),
              last_refused_at: fragment("EXCLUDED.last_refused_at"),
              first_refused_at:
                fragment(
                  "CASE WHEN ? < ? THEN EXCLUDED.first_refused_at ELSE ? END",
                  r.last_refused_at,
                  ^over,
                  r.first_refused_at
                ),
              notified_at: fragment("CASE WHEN ? < ? THEN NULL ELSE ? END", r.last_refused_at, ^over, r.notified_at)
            ]
          ]
        ),
      returning: true
    )
  end

  defp storable?(name), do: name != "" and byte_size(name) <= @max_subject_bytes and JSONB.storable?(name)
end
