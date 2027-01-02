defmodule NervesHub.DeviceFiles do
  @moduledoc """
  The files devices send: what's asked for, what's stored, and what was refused
  (docs/device_files.md, which is the contract for client authors).

  A file goes straight from the device to storage (`NervesHub.Uploads`), so what
  happens here is the negotiation around it. `request/2` decides whether a device
  may send a file and hands it a URL, and `uploaded/2` hears that it's sent.
  Neither waits on storage: where one has to ask what's there, it answers
  `:checking` and `NervesHub.Workers.CheckDeviceFile` sends the answer.

  ## Limits

  An organization's limits are columns on `orgs`, null for unlimited, read for
  every request and never cached. Checking one and adding the record it allows
  happen in a transaction that holds the device's row, so two requests from a
  device can't both take its last place.

  Storage is shared by every device the organization has, so what they take up is
  kept as a total on its row (`file_storage_used`) rather than added up for each
  request. `take_room/2` checks it and adds to it in one statement. **Whatever
  changes which files count toward it has to change it in the same transaction**:
  a file counts while it's uploading or stored. Rows are locked in one order, the
  device's, then its files', then the organization's.

  The device's row also gives the organization and product a file belongs to. A
  connection may still name the ones the device had before it was moved.

  ## Storage

  Records and what's in storage go together. Everything that deletes a record
  queues the job that deletes its file in the same transaction, through
  `delete_records/1`, or the file would be left with nothing pointing to it.
  """

  import Ecto.Query

  alias NervesHub.Accounts.Org
  alias NervesHub.Accounts.User
  alias NervesHub.AuditLogs.DeviceTemplates
  alias NervesHub.DeviceFiles.DeviceFile
  alias NervesHub.DeviceFiles.Request
  alias NervesHub.Devices.Device
  alias NervesHub.Devices.PubSub
  alias NervesHub.Products.Product
  alias NervesHub.Repo
  alias NervesHub.Uploads
  alias NervesHub.Workers.CheckDeviceFile
  alias NervesHub.Workers.DeleteDeviceFiles

  # The most S3 takes in one request. Just past it, a bucket may take the whole
  # upload before it says no.
  @max_upload_bytes 5_000_000_000

  @max_unfinished 3
  @max_refused_records_a_day 100
  @url_seconds 60 * 60
  @download_url_seconds 5 * 60
  @day_seconds 24 * 60 * 60

  # When a device told the organization has no room should ask again.
  @storage_full_retry_seconds 60 * 60

  # How long an upload has after its URL expires before the server looks for
  # itself: an hour, and another for each of these many bytes.
  @grace_seconds 60 * 60
  @grace_bytes 200_000_000

  @batch_size 500
  @checks_at_once 10

  # What counts toward an organization's storage.
  @holding_room [:uploading, :stored]

  @typedoc """
  What a device is told. `:checking` is nothing yet, since a job has to ask
  storage first, and `:none` is nothing at all.
  """
  @type answer() ::
          {:upload, DeviceFile.t(), Uploads.signed_put(), expires_in :: pos_integer()}
          | {:stored, DeviceFile.t()}
          | {:refused, refusal()}
          | :checking
          | :none

  @type refusal() :: %{
          required(:reason) => atom(),
          optional(:ref) => String.t(),
          optional(:file_id) => String.t(),
          optional(:max_size) => non_neg_integer(),
          optional(:max_files) => non_neg_integer(),
          optional(:retry_after) => pos_integer()
        }

  @typedoc "An organization's limits, each `nil` when there isn't one."
  @type limits() :: %{
          file_size_limit: non_neg_integer() | nil,
          file_daily_limit: non_neg_integer() | nil,
          file_storage_limit: non_neg_integer() | nil,
          file_record_days_to_keep: pos_integer() | nil
        }

  @type status_filter() :: :all | DeviceFile.status()

  @doc "The largest file any device can send, whatever its organization's limit."
  def max_upload_bytes(), do: @max_upload_bytes

  @doc "How many refused records a device adds in 24 hours before they're counted together."
  def max_refused_records_a_day(), do: @max_refused_records_a_day

  # ---------------------------------------------------------- from the device

  @doc """
  A device asks to send the file its `file_uploads:request` describes.

  Asking again is always safe, and goes by the `ref`: a file that's stored is
  answered so, and one that's unfinished or failed is looked for in storage
  before the device is given another URL.
  """
  @spec request(pos_integer(), payload :: term()) :: answer()
  def request(device_id, payload) do
    now = DateTime.utc_now()

    case Request.parse(payload, now) do
      {:ok, request} ->
        {:ok, answer} = Repo.transact(fn -> {:ok, answer_request(device_id, request, now)} end)
        announce(device_id, answer)

      {:error, :invalid} ->
        {:refused, with_ref(%{reason: :invalid}, payload)}
    end
  end

  @doc "A device says it has sent a file, in `file_uploads:uploaded`."
  @spec uploaded(pos_integer(), payload :: term()) :: answer()
  def uploaded(device_id, payload) do
    with %{"file_id" => file_id} <- payload,
         {:ok, file_id} <- Ecto.UUID.cast(file_id),
         %DeviceFile{} = file <- Repo.get_by(DeviceFile, id: file_id, device_id: device_id) do
      case file.status do
        :stored -> {:stored, file}
        :refused -> refusal(file, %{reason: :invalid})
        _unfinished_or_failed -> check_later(file, :uploaded)
      end
    else
      _not_one_of_its_own -> {:refused, %{reason: :invalid}}
    end
  end

  defp with_ref(refusal, payload) do
    case Request.ref(payload) do
      {:ok, ref} -> Map.put(refusal, :ref, ref)
      {:error, :invalid} -> refusal
    end
  end

  defp answer_request(device_id, request, now) do
    case lock_device(device_id) do
      nil ->
        :none

      device ->
        file =
          DeviceFile
          |> where(device_id: ^device.id, ref: ^request.ref)
          |> lock("FOR NO KEY UPDATE")
          |> Repo.one()

        answer_for(file, device, request, now)
    end
  end

  # The same as for a new file, since the device never had a URL for a refused
  # one and nothing can have arrived.
  defp answer_for(file, device, request, now) when is_nil(file) or file.status == :refused do
    limits = limits(device.org_id)

    with :ok <- check_size(request.size, limits),
         :ok <- check_unfinished(device.id),
         :ok <- check_daily_limit(device.id, limits, now),
         :ok <- take_room(device.org_id, request.size) do
      (file || %DeviceFile{device_id: device.id, org_id: device.org_id, product_id: device.product_id})
      |> Ecto.Changeset.change(request)
      |> Ecto.Changeset.change(accepted_at: now)
      |> hand_out_url(now)
    else
      # Only tells the device to wait. The file is listed once it's accepted.
      {:refused, :too_many, _limit, details} ->
        {:refused, Map.merge(details, %{reason: :too_many, ref: request.ref})}

      {:refused, reason, limit, details} ->
        record_refusal(file, device, request, reason, limit, now)
        {:refused, Map.merge(details, %{reason: reason, ref: request.ref})}
    end
  end

  defp answer_for(%DeviceFile{size: size, sha256: sha256} = file, _device, %{size: size, sha256: sha256}, now) do
    if file.status == :stored,
      do: {:stored, file},
      else: file |> Ecto.Changeset.change(asked_at: now) |> Repo.update!() |> check_later(:request)
  end

  defp answer_for(_file, _device, request, _now), do: {:refused, %{reason: :ref_conflict, ref: request.ref}}

  defp check_later(file, asked) do
    _ = %{file_id: file.id, device_id: file.device_id, asked: asked} |> CheckDeviceFile.new() |> Oban.insert!()
    :checking
  end

  # Signing needs no network, and if it fails there's no record left of an
  # upload the device was never given.
  defp hand_out_url(changeset, now) do
    size = Ecto.Changeset.get_field(changeset, :size)
    expires_at = DateTime.add(now, @url_seconds)

    file =
      changeset
      |> Ecto.Changeset.change(
        status: :uploading,
        reason: nil,
        limit: nil,
        asked_at: now,
        url_expires_at: expires_at,
        check_at: DateTime.add(expires_at, @grace_seconds * (1 + div(size, @grace_bytes))),
        failed_at: nil,
        storage_cleared_at: nil
      )
      |> Repo.insert_or_update!()

    signed =
      file
      |> DeviceFile.storage_key()
      |> Uploads.sign_put(
        size: file.size,
        sha256: file.sha256,
        content_type: content_type(file),
        expires_in: @url_seconds
      )

    {:upload, file, signed, @url_seconds}
  end

  defp content_type(file), do: file.content_type || Uploads.default_content_type()

  # ------------------------------------------------------------------ limits

  defp lock_device(device_id) do
    Device
    |> where([d], d.id == ^device_id)
    |> select([d], map(d, [:id, :org_id, :product_id]))
    |> lock("FOR NO KEY UPDATE")
    |> Repo.one()
  end

  # `nil` is more than any number.
  defp check_size(size, limits) do
    max_size = min(limits.file_size_limit, @max_upload_bytes)
    if size <= max_size, do: :ok, else: {:refused, :too_large, max_size, %{max_size: max_size}}
  end

  defp check_unfinished(device_id) do
    unfinished =
      DeviceFile
      |> where([f], f.device_id == ^device_id and f.status == :uploading)
      |> Repo.aggregate(:count)

    if unfinished < @max_unfinished, do: :ok, else: {:refused, :too_many, @max_unfinished, %{}}
  end

  defp check_daily_limit(_device_id, %{file_daily_limit: nil}, _now), do: :ok

  defp check_daily_limit(_device_id, %{file_daily_limit: 0}, _now) do
    {:refused, :daily_limit, 0, %{max_files: 0, retry_after: @day_seconds}}
  end

  # With a limit of 50, the 50th newest is the one that has to be a day old
  # before there's a place for another.
  defp check_daily_limit(device_id, %{file_daily_limit: limit}, now) do
    DeviceFile
    |> where([f], f.device_id == ^device_id and f.accepted_at > ^DateTime.add(now, -@day_seconds))
    |> order_by([f], desc: f.accepted_at)
    |> offset(^(limit - 1))
    |> limit(1)
    |> select([f], f.accepted_at)
    |> Repo.one()
    |> case do
      nil ->
        :ok

      accepted_at ->
        retry_after = max(@day_seconds - DateTime.diff(now, accepted_at), 1)
        {:refused, :daily_limit, limit, %{max_files: limit, retry_after: retry_after}}
    end
  end

  # Comes after every other check, since it holds the row every device in the
  # organization shares until the transaction ends.
  defp take_room(org_id, size) do
    Org
    |> where([o], o.id == ^org_id)
    |> where([o], is_nil(o.file_storage_limit) or o.file_storage_used + ^size <= o.file_storage_limit)
    |> Repo.update_all(inc: [file_storage_used: size])
    |> case do
      {1, _} ->
        :ok

      {0, _} ->
        {:refused, :storage_full, limits(org_id).file_storage_limit, %{retry_after: @storage_full_retry_seconds}}
    end
  end

  # Adds the bytes given for each organization to its total, or takes them away,
  # whatever its limit. Always in the same order, so two of these can't each hold
  # a row the other needs.
  defp change_storage_used(bytes_by_org) do
    for {org_id, bytes} <- Enum.sort(bytes_by_org), bytes != 0 do
      {1, _} = Org |> where([o], o.id == ^org_id) |> Repo.update_all(inc: [file_storage_used: bytes])
    end

    :ok
  end

  defp room_held(files) do
    files
    |> Enum.filter(&(&1.status in @holding_room))
    |> Enum.group_by(& &1.org_id, & &1.size)
    |> Map.new(fn {org_id, sizes} -> {org_id, Enum.sum(sizes)} end)
  end

  # ---------------------------------------------------------------- refusals

  defp record_refusal(%DeviceFile{} = file, _device, request, reason, limit, now) do
    file
    |> Ecto.Changeset.change(request)
    |> Ecto.Changeset.change(reason: reason, limit: limit, asked_at: now, refused_count: file.refused_count + 1)
    |> Repo.update!()
  end

  # A faulty device that uses a new `ref` each time would otherwise add a record
  # a second, for ever.
  defp record_refusal(nil, device, request, reason, limit, now) do
    since = DateTime.add(now, -@day_seconds)

    added =
      DeviceFile
      |> where([f], f.device_id == ^device.id and f.status == :refused and not is_nil(f.ref))
      |> where([f], f.inserted_at > ^since)
      |> Repo.aggregate(:count)

    if added < @max_refused_records_a_day,
      do: add_refusal(device, request, reason, limit, now),
      else: count_refusal(device, reason, limit, now, since)
  end

  defp count_refusal(device, reason, limit, now, since) do
    DeviceFile
    |> where([f], f.device_id == ^device.id and f.status == :refused and is_nil(f.ref))
    |> where([f], f.reason == ^reason and f.inserted_at > ^since)
    |> Repo.update_all(inc: [refused_count: 1], set: [limit: limit, asked_at: now, updated_at: now])
    |> case do
      {0, _} -> add_refusal(device, %{}, reason, limit, now)
      {_one, _} -> :ok
    end
  end

  defp add_refusal(device, request, reason, limit, now) do
    %DeviceFile{
      device_id: device.id,
      org_id: device.org_id,
      product_id: device.product_id,
      status: :refused,
      reason: reason,
      limit: limit,
      refused_count: 1,
      asked_at: now,
      inserted_at: now
    }
    |> Ecto.Changeset.change(request)
    |> Repo.insert!()
  end

  # ------------------------------------------------------------ from storage

  @doc """
  Looks in storage for an unfinished or failed file, and says what to answer the
  device that `asked`, with a `:request` or to say it had `:uploaded` it.

  `{:error, reason}` is storage not answering. The device asks again when it
  hears nothing.
  """
  @spec check(pos_integer(), file_id :: String.t(), asked :: :request | :uploaded) :: answer() | {:error, term()}
  def check(device_id, file_id, asked) do
    case Repo.get_by(DeviceFile, id: file_id, device_id: device_id) do
      %DeviceFile{status: :stored} = file ->
        {:stored, file}

      %DeviceFile{status: status} = file when status in [:uploading, :failed] ->
        with {:ok, found} <- look_in_storage(file), do: announce(device_id, answer_found(found, file, asked))

      _deleted ->
        :none
    end
  end

  # What arrived at the wrong size is deleted here, so nothing is left for a
  # second try to collide with.
  defp look_in_storage(%DeviceFile{size: size} = file) do
    key = DeviceFile.storage_key(file)

    case Uploads.fetch_size(key) do
      {:ok, ^size} -> {:ok, :right_size}
      {:ok, _other} -> with :ok <- Uploads.delete(key), do: {:ok, :wrong_size}
      {:error, :not_found} -> {:ok, :nothing}
      {:error, reason} -> {:error, reason}
    end
  end

  defp answer_found(:right_size, file, _asked) do
    case mark_stored(file) do
      nil -> :none
      file -> {:stored, file}
    end
  end

  defp answer_found(_not_there, file, :request), do: send_again(file)

  defp answer_found(:wrong_size, file, :uploaded) do
    _ = mark_failed(file, :size_mismatch)
    refusal(file, %{reason: :size_mismatch})
  end

  # It stays as it is, since the device can ask again.
  defp answer_found(:nothing, file, :uploaded), do: refusal(file, %{reason: :not_received})

  # The file may have been deleted while storage was asked. One that had failed
  # takes back the room it gave up, over the limit or not, since it's there.
  defp mark_stored(file) do
    settle(file.id, fn _file ->
      [status: :stored, reason: nil, stored_at: DateTime.utc_now(), failed_at: nil, storage_cleared_at: nil]
    end)
  end

  # Only if nothing has happened to it since it was read: a device that asked
  # again meanwhile has a new URL and more time.
  defp mark_failed(%DeviceFile{check_at: check_at} = file, reason) do
    settled =
      settle(file.id, fn
        %DeviceFile{check_at: ^check_at} -> [status: :failed, reason: reason, failed_at: DateTime.utc_now()]
        _asked_again -> nil
      end)

    not is_nil(settled)
  end

  # Changes an unfinished or failed file as `fun` says to, and its organization's
  # total when it starts or stops counting toward it.
  defp settle(file_id, fun) do
    {:ok, settled} =
      Repo.transact(fn ->
        file =
          DeviceFile
          |> where([f], f.id == ^file_id and f.status in [:uploading, :failed])
          |> lock("FOR NO KEY UPDATE")
          |> Repo.one()

        case file && fun.(file) do
          nil ->
            {:ok, nil}

          changes ->
            settled = file |> Ecto.Changeset.change(changes) |> Repo.update!()
            held = Map.get(room_held([file]), file.org_id, 0)
            holds = Map.get(room_held([settled]), file.org_id, 0)
            :ok = change_storage_used(%{file.org_id => holds - held})
            {:ok, settled}
        end
      end)

    settled
  end

  # Another URL for a file that isn't there. An unfinished one still holds its
  # room and its place. A failed one gave them up, so it's checked again, all
  # but the daily limit, which still counts it. Refused, it stays failed.
  defp send_again(%DeviceFile{id: id, device_id: device_id}) do
    now = DateTime.utc_now()

    {:ok, answer} =
      Repo.transact(fn ->
        with %{} = device <- lock_device(device_id),
             %DeviceFile{} = file <- DeviceFile |> where(id: ^id) |> lock("FOR NO KEY UPDATE") |> Repo.one(),
             :ok <- check_still_allowed(file, device) do
          if file.status == :stored,
            do: {:ok, {:stored, file}},
            else: {:ok, file |> Ecto.Changeset.change() |> hand_out_url(now)}
        else
          nil -> {:ok, :none}
          {:refused, reason, _limit, details} -> {:ok, {:refused, reason, details}}
        end
      end)

    case answer do
      {:refused, reason, details} -> refusal(Repo.get(DeviceFile, id), Map.put(details, :reason, reason))
      answer -> answer
    end
  end

  defp check_still_allowed(%DeviceFile{status: :failed} = file, device) do
    with :ok <- check_size(file.size, limits(device.org_id)),
         :ok <- check_unfinished(device.id),
         do: take_room(device.org_id, file.size)
  end

  defp check_still_allowed(_file, _device), do: :ok

  defp refusal(nil, _details), do: :none
  defp refusal(file, details), do: {:refused, Map.merge(details, %{ref: file.ref, file_id: file.id})}

  @doc """
  Looks in storage for each upload that has had long enough, and marks it stored
  or failed. The device isn't told: it asks when it next has something to say.

  Returns how many were settled. Stops at the first page storage doesn't answer
  for, leaving the rest for the next run.
  """
  @spec check_overdue() :: %{stored: non_neg_integer(), failed: non_neg_integer(), unanswered: non_neg_integer()}
  def check_overdue(), do: check_overdue(nil, %{stored: 0, failed: 0, unanswered: 0})

  defp check_overdue(last, counts) do
    files = last |> overdue_query() |> Repo.all()

    counts =
      files
      |> Task.async_stream(&{&1, look_in_storage(&1)},
        max_concurrency: @checks_at_once,
        timeout: to_timeout(minute: 1),
        on_timeout: :kill_task,
        zip_input_on_exit: true
      )
      |> Enum.reduce(counts, fn
        {:ok, {file, {:ok, found}}}, counts -> settle_overdue(found, file, counts)
        _no_answer, counts -> Map.update!(counts, :unanswered, &(&1 + 1))
      end)

    if length(files) == @batch_size and counts.unanswered == 0,
      do: check_overdue(List.last(files), counts),
      else: counts
  end

  defp overdue_query(last) do
    query =
      DeviceFile
      |> where([f], f.status == :uploading and f.check_at <= ^DateTime.utc_now())
      |> order_by([f], asc: f.check_at, asc: f.id)
      |> limit(@batch_size)

    if last,
      do: where(query, [f], fragment("(?, ?) > (?, ?)", f.check_at, f.id, ^last.check_at, type(^last.id, f.id))),
      else: query
  end

  defp settle_overdue(:right_size, file, counts) do
    if mark_stored(file), do: settled(file, :stored, counts), else: counts
  end

  defp settle_overdue(found, file, counts) do
    reason = if found == :wrong_size, do: :size_mismatch, else: :not_received
    if mark_failed(file, reason), do: settled(file, :failed, counts), else: counts
  end

  defp settled(file, status, counts) do
    broadcast(file.device_id)
    Map.update!(counts, status, &(&1 + 1))
  end

  # ---------------------------------------------------------------- deleting

  @doc """
  Deletes one of a device's files and its record, which goes in the device's
  Activity. A file that's still uploading can't be deleted: its device would only
  send it again.
  """
  @spec delete(User.t(), Device.t(), DeviceFile.t()) :: {:ok, DeviceFile.t()} | {:error, :not_found}
  def delete(%User{} = user, %Device{} = device, %DeviceFile{} = file) do
    Repo.transact(fn ->
      DeviceFile
      |> where([f], f.id == ^file.id and f.device_id == ^device.id and f.status != :uploading)
      |> delete_records()
      |> case do
        [deleted] ->
          DeviceTemplates.audit_file_deleted(user, device, deleted)
          {:ok, deleted}

        [] ->
          {:error, :not_found}
      end
    end)
    |> case do
      {:ok, deleted} ->
        broadcast(device.id)
        {:ok, deleted}

      error ->
        error
    end
  end

  @doc """
  Deletes the records a query finds, and queues deleting what's in storage for
  them. Run it in the transaction that decides they should go.
  """
  @spec delete_records(Ecto.Query.t()) :: [DeviceFile.t()]
  def delete_records(query) do
    {_count, files} = query |> select([f], f) |> Repo.delete_all()
    :ok = delete_from_storage(files)
    :ok = files |> room_held() |> Map.new(fn {org_id, bytes} -> {org_id, -bytes} end) |> change_storage_used()
    files
  end

  @doc """
  Moves a device's files to the product it's moving to, with the room they take
  up, even past its new organization's limit. Returns how many there were.

  Run it in the transaction that moves the device, once that has locked the
  device's row, so no file can be added to the product it's leaving.
  """
  @spec move_with_device(Device.t(), Product.t()) :: non_neg_integer()
  def move_with_device(%Device{id: device_id}, %Product{} = product) do
    query = where(DeviceFile, device_id: ^device_id)

    # Every one of them, since a failed file could be stored meanwhile.
    held =
      query
      |> order_by([f], asc: f.id)
      |> select([f], map(f, [:org_id, :status, :size]))
      |> lock("FOR NO KEY UPDATE")
      |> Repo.all()
      |> room_held()

    {count, _} =
      Repo.update_all(query, set: [org_id: product.org_id, product_id: product.id, updated_at: DateTime.utc_now()])

    :ok =
      held
      |> Map.new(fn {org_id, bytes} -> {org_id, -bytes} end)
      |> Map.update(product.org_id, total(held), &(&1 + total(held)))
      |> change_storage_used()

    count
  end

  defp total(bytes_by_org), do: bytes_by_org |> Map.values() |> Enum.sum()

  # A device can still be sending a file, or send it again, until some time
  # after its URL expires, so a recent one is deleted a second time then.
  defp delete_from_storage(files) do
    now = DateTime.utc_now()
    files = Enum.reject(files, &(&1.status == :refused))
    recent = Enum.filter(files, &DateTime.after?(&1.check_at, now))

    jobs = delete_jobs(files, now) ++ if recent == [], do: [], else: delete_jobs(recent, latest_check(recent))
    _ = Oban.insert_all(jobs)
    :ok
  end

  defp latest_check(files), do: files |> Enum.map(& &1.check_at) |> Enum.max(DateTime)

  defp delete_jobs(files, at) do
    files
    |> Enum.map(&DeviceFile.storage_key/1)
    |> Enum.chunk_every(DeleteDeviceFiles.keys_per_job())
    |> Enum.map(&DeleteDeviceFiles.new(%{keys: &1}, scheduled_at: at))
  end

  @doc """
  Deletes the files and records that have been kept for long enough: stored files
  by their product's setting, and failed and refused records by their
  organization's, where it has one.

  A failed file keeps its record past its product's setting, but whatever arrived
  for it after it failed is deleted then.
  """
  @spec delete_expired() :: %{files: non_neg_integer(), records: non_neg_integer()}
  def delete_expired() do
    now = DateTime.utc_now()

    stored =
      DeviceFile
      |> join(:inner, [f], p in Product, on: p.id == f.product_id)
      |> where([f], f.status == :stored)
      |> where([f, p], f.stored_at < datetime_add(^now, -1 * p.device_file_days_to_keep, "day"))

    records =
      DeviceFile
      |> join(:inner, [f], o in Org, on: o.id == f.org_id)
      |> where([f], f.status in [:failed, :refused])
      |> where([f, o], f.asked_at < datetime_add(^now, -1 * o.file_record_days_to_keep, "day"))

    late =
      DeviceFile
      |> join(:inner, [f], p in Product, on: p.id == f.product_id)
      |> where([f], f.status == :failed and is_nil(f.storage_cleared_at))
      |> where([f, p], f.asked_at < datetime_add(^now, -1 * p.device_file_days_to_keep, "day"))

    counts = %{files: in_batches(stored, &delete_batch/1), records: in_batches(records, &delete_batch/1)}
    _ = in_batches(late, &clear_batch/1)
    counts
  end

  defp delete_batch(ids), do: DeviceFile |> where([f], f.id in ^ids) |> delete_records()

  defp clear_batch(ids) do
    now = DateTime.utc_now()

    {_count, files} =
      DeviceFile
      |> where([f], f.id in ^ids)
      |> select([f], f)
      |> Repo.update_all(set: [storage_cleared_at: now, updated_at: now])

    :ok = delete_from_storage(files)
    files
  end

  # Each batch is its own transaction. The rows are locked as they're picked, so
  # a file a device asks for again at that moment is either gone or kept whole.
  defp in_batches(query, fun, done \\ 0) do
    {:ok, files} =
      Repo.transact(fn ->
        ids =
          query
          |> select([f], f.id)
          |> limit(@batch_size)
          |> lock([f], fragment("FOR UPDATE OF ? SKIP LOCKED", f))
          |> Repo.all()

        {:ok, if(ids == [], do: [], else: fun.(ids))}
      end)

    files |> Enum.uniq_by(& &1.device_id) |> Enum.each(&broadcast(&1.device_id))

    if length(files) == @batch_size,
      do: in_batches(query, fun, done + @batch_size),
      else: done + length(files)
  end

  # ----------------------------------------------------------------- reading

  @doc "Whether a device has any files, or records of them."
  @spec any?(Device.t()) :: boolean()
  def any?(%Device{id: device_id}), do: DeviceFile |> where(device_id: ^device_id) |> Repo.exists?()

  @doc """
  A page of a device's files, newest first: by when a stored one arrived, and by
  when the device last asked for any other.
  """
  @spec list(Device.t(), status_filter(), %{page: pos_integer(), page_size: pos_integer()}) ::
          {[DeviceFile.t()], Flop.Meta.t()}
  def list(%Device{id: device_id}, status, %{page: page, page_size: page_size}) do
    DeviceFile
    |> where(device_id: ^device_id)
    |> with_status(status)
    |> order_by([f], desc: coalesce(f.stored_at, f.asked_at), desc: f.id)
    |> Flop.run(%Flop{page: page, page_size: page_size}, repo: Repo)
  end

  defp with_status(query, :all), do: query
  defp with_status(query, status), do: where(query, status: ^status)

  @doc "How many of a device's files have each status, and how many bytes it has stored."
  @spec summary(Device.t()) :: %{counts: %{status_filter() => non_neg_integer()}, stored_bytes: non_neg_integer()}
  def summary(%Device{id: device_id}) do
    rows =
      DeviceFile
      |> where(device_id: ^device_id)
      |> group_by([f], f.status)
      |> select([f], {f.status, count(), type(coalesce(sum(f.size), 0), :integer)})
      |> Repo.all()

    counts = Map.new(DeviceFile.statuses(), &{&1, 0})
    counts = Enum.reduce(rows, counts, fn {status, count, _bytes}, counts -> Map.put(counts, status, count) end)

    %{
      counts: Map.put(counts, :all, counts |> Map.values() |> Enum.sum()),
      stored_bytes: Enum.find_value(rows, 0, fn {status, _count, bytes} -> if status == :stored, do: bytes end)
    }
  end

  @doc "One of a device's files."
  @spec fetch(Device.t(), file_id :: String.t()) :: {:ok, DeviceFile.t()} | {:error, :not_found}
  def fetch(%Device{id: device_id}, file_id) do
    case Ecto.UUID.cast(file_id) do
      {:ok, file_id} -> DeviceFile |> where(id: ^file_id, device_id: ^device_id) |> Repo.fetch()
      :error -> {:error, :not_found}
    end
  end

  @doc """
  A URL to download a stored file from, good for starting in the next five
  minutes. Whoever has it can use it, so check who's asking first.
  """
  @spec download_url(DeviceFile.t()) :: {:ok, String.t()} | {:error, :not_stored}
  def download_url(%DeviceFile{status: :stored} = file) do
    {:ok,
     file
     |> DeviceFile.storage_key()
     |> Uploads.sign_download(
       filename: file.name,
       content_type: content_type(file),
       expires_in: @download_url_seconds
     )}
  end

  def download_url(%DeviceFile{}), do: {:error, :not_stored}

  @doc "An organization's limits on its devices' files."
  @spec limits(Org.id()) :: limits()
  def limits(org_id) do
    Org
    |> where([o], o.id == ^org_id)
    |> select(
      [o],
      map(o, [:file_size_limit, :file_daily_limit, :file_storage_limit, :file_record_days_to_keep])
    )
    |> Repo.one!()
  end

  @doc """
  The bytes a product's files take up, and its whole organization's, which is
  what the storage limit is compared with. Uploads under way count.
  """
  @spec usage(Product.t()) :: %{product: non_neg_integer(), org: non_neg_integer()}
  def usage(%Product{id: product_id, org_id: org_id}) do
    %{
      product:
        DeviceFile
        |> where([f], f.product_id == ^product_id and f.status in ^@holding_room)
        |> select([f], type(coalesce(sum(f.size), 0), :integer))
        |> Repo.one(),
      org: Org |> where([o], o.id == ^org_id) |> select([o], o.file_storage_used) |> Repo.one!()
    }
  end

  @doc "How many of a product's files were stored more than this many days ago."
  @spec count_older_than(Product.t(), days :: pos_integer()) :: non_neg_integer()
  def count_older_than(%Product{id: product_id}, days) do
    DeviceFile
    |> where([f], f.product_id == ^product_id and f.status == :stored)
    |> where([f], f.stored_at < ^DateTime.add(DateTime.utc_now(), -days, :day))
    |> Repo.aggregate(:count)
  end

  @doc """
  When a file will be deleted, given its product's setting and its organization's
  limits, or `nil` for no end date.
  """
  @spec kept_until(DeviceFile.t(), Product.t(), limits()) :: DateTime.t() | nil
  def kept_until(%DeviceFile{status: :stored, stored_at: stored_at}, product, _limits) do
    DateTime.add(stored_at, product.device_file_days_to_keep, :day)
  end

  def kept_until(%DeviceFile{status: status, asked_at: asked_at}, _product, %{file_record_days_to_keep: days})
      when status in [:failed, :refused] and is_integer(days) do
    DateTime.add(asked_at, days, :day)
  end

  def kept_until(%DeviceFile{}, _product, _limits), do: nil

  # ------------------------------------------------------------- announcing

  # Anything but an answer that changed nothing.
  defp announce(device_id, answer) do
    unchanged? =
      case answer do
        {:refused, %{reason: reason}} -> reason in [:invalid, :ref_conflict, :too_many, :not_received]
        answer -> answer in [:none, :checking]
      end

    if not unchanged?, do: broadcast(device_id)
    answer
  end

  defp broadcast(device_id), do: PubSub.broadcast(device_id, "files:updated", %{})
end
