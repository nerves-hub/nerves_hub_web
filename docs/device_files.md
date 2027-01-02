# Device Files

> **Status:** built, other than the parts marked *Planned*: the API, webhooks,
> and downloading or deleting several files together. What it needs from object
> storage has been tested on Tigris only; see
> [What storage has to do](#what-storage-has-to-do).

The `file_uploads` extension lets a device send a file to NervesHub: a log, a
crash dump, a photo, a video. NervesHub stores it and doesn't care what's in it.
The extension is turned on per product, like every extension, once
[the instance allows it](#what-storage-has-to-do). Products that already exist
then start with it off, as do ones created through the API. One created in the
web UI starts with it on.

The device decides what to send and when. Somebody looking through a device's
folders and asking for a file is a separate extension, `file_browser`, which
sends the file the same way. See
[device_file_browser.md](device_file_browser.md).

This document is the contract, for `nerves_hub_link`, the Rust agent and an
ESP-IDF client alike.

## How a file is sent

The extension carries only the negotiation. The file goes over HTTP, straight
to storage, so a large one never holds up a firmware update or a heartbeat on
the device's websocket.

```text
1.  device -> server   file_uploads:request   what the device wants to send
2.  server -> device   file_uploads:upload    where to send it
3.  device -> storage  HTTP PUT               the file
4.  device -> server   file_uploads:uploaded  it's sent
5.  server -> device   file_uploads:stored    it's kept, and the device can delete its copy
```

At step 2 or 5 the server can answer `file_uploads:refused` instead.

Negotiation is the shared handshake in
[extensions_protocol.md](extensions_protocol.md). Attaching sends nothing in
either direction: a device with no files to send says nothing.

Both sides ignore events and fields they don't know, so a later version can
add some.

## The frames

### `file_uploads:request`

```json
{
  "ref": "b1f0c7e2-app-log",
  "name": "app.log",
  "size": 48213,
  "sha256": "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
  "content_type": "text/plain",
  "created_at": "2027-01-02T09:14:03Z",
  "metadata": {"reason": "watchdog", "boot_count": 42}
}
```

| Field | Required | Notes |
| --- | --- | --- |
| `ref` | yes | The device's own name for this file, 1 to 64 characters, unique on the device. See [Asking again](#asking-again). |
| `name` | yes | The filename to show, up to 255 bytes, without a path: no `/`, `\` or control characters, and not `.` or `..`. |
| `size` | yes | Exact size in bytes, at least 1. |
| `sha256` | yes | SHA-256 of the whole file, as 64 lower case hex characters. |
| `content_type` | no | What the device says the file is. Shown, never trusted. Defaults to `application/octet-stream`. |
| `created_at` | no | ISO 8601 with an offset. When the file was made. Ignored if it's more than an hour ahead of the server's clock or more than 30 days behind it, which a device with a wrong clock can send. Leave it out without a clock. |
| `metadata` | no | An object, up to 4 KiB as JSON. Shown beside the file. Dropped if it's larger or can't be stored; the file is still accepted. |

The size and checksum come first, so the file must not change after they're
worked out. Copy or rotate a log that is still being written, then send the
copy.

### `file_uploads:upload`

```json
{
  "ref": "b1f0c7e2-app-log",
  "file_id": "0199dd3c-7c1e-7b52-9d0e-3a5f5f0f6f11",
  "method": "PUT",
  "url": "https://storage.example.com/...",
  "headers": {
    "content-type": "text/plain",
    "if-none-match": "*",
    "x-amz-checksum-sha256": "n4bQgYhMfWWaL+qgxVrQFaO/TxsrC4Is0V1sFbDwCgg="
  },
  "expires_in": 3600
}
```

`expires_in` is in seconds from when the message arrives, so it works on a
device whose clock is wrong.

Send one request:

- Use `method`, `url` and every header in `headers` **exactly as given**. They
  are part of the signature, so a changed or missing one is refused.
- Set `Content-Length` to the `size` you asked for. It's signed too, and isn't
  repeated in `headers`.
- Read the file from disk and send it a piece at a time, whatever its size.
  That isn't the same as `Transfer-Encoding: chunked`, which leaves out the
  length and is refused. Some HTTP clients switch to it by themselves when
  they're given a stream and no `Content-Length`.
- Check the server's certificate, but don't send the device's own certificate
  or any NervesHub credential. Storage is a different host.
- Don't follow redirects, and don't log the URL. Until it expires, anyone
  holding it can send the file in the device's place.

| Storage answers | The device should |
| --- | --- |
| Any `2xx` | Send `file_uploads:uploaded`. |
| `412` | Send `file_uploads:uploaded`. An earlier try got through. |
| `403` | Ask again. The URL has expired, or the request didn't match what was signed. |
| `400` | Work out the checksum again, then ask again under a new `ref` if it changed. |
| No answer, or the connection drops | Ask again. Don't send the file again first: it may have got through, and storage may only say `412` once it has received the whole file a second time. |
| Anything else | Try the same URL again, waiting longer each time, until it expires. Then ask again. |

The URL has to be valid when the upload starts, not when it ends, so a slow
upload may run past `expires_in`. An interrupted one stores nothing and starts
over from the first byte.

### `file_uploads:uploaded`

```json
{"file_id": "0199dd3c-7c1e-7b52-9d0e-3a5f5f0f6f11"}
```

The server checks that storage has the file, at the size the device gave. It
answers `file_uploads:stored` or `file_uploads:refused`. A `file_id` that isn't
one of this device's own is refused as `invalid`.

### `file_uploads:stored`

```json
{"ref": "b1f0c7e2-app-log", "file_id": "0199dd3c-7c1e-7b52-9d0e-3a5f5f0f6f11"}
```

NervesHub has the file. **Keep the file until this arrives.** Storage
accepting the upload isn't enough.

### `file_uploads:refused`

```json
{"ref": "b1f0c7e2-app-log", "reason": "too_large", "max_size": 100000000}
```

| `reason` | Meaning | Ask again? |
| --- | --- | --- |
| `invalid` | A required field is missing or malformed. | No |
| `too_large` | Over the size limit, given in `max_size`. | No |
| `daily_limit` | The device has sent as many files as it may in 24 hours, given in `max_files`. | After `retry_after` seconds |
| `ref_conflict` | This `ref` was already used for a file with another size or checksum. | With a new `ref` |
| `rate_limited` | The device is sending messages too fast. | After `retry_after` seconds |
| `too_many` | Too many of the device's uploads are unfinished. | Once one finishes |
| `storage_full` | The organization has reached its storage limit. | After `retry_after` seconds |
| `not_received` | Storage doesn't have the file. | Yes |
| `size_mismatch` | Storage has a different size. NervesHub deletes what arrived. | Yes |

`ref` is left out when the request had none that could be read. `file_id` is
there as well when the file has one already: in an answer to
`file_uploads:uploaded`, or to a request about a file the server had to look for
in storage. Treat a reason you don't know as one to try again in an hour.

`too_large`, `daily_limit` and `storage_full` also leave a record of the file on
the server; see [What the server keeps](#what-the-server-keeps).

## Asking again

Sending the same `file_uploads:request` again is always safe, and is how a
device recovers from anything: a lost message, a dropped connection, an expired
URL, a reboot. The server goes by the `ref`:

| The server has | It answers |
| --- | --- |
| Nothing under that `ref` | `file_uploads:upload`, as a new file |
| A refused file | The same as for a new file, whether or not the size or checksum changed |
| An unfinished or failed upload | `file_uploads:stored` if the file turns out to be in storage, which it checks first. Otherwise `file_uploads:upload`, with the same `file_id` and a new URL |
| The stored file | `file_uploads:stored` |
| An unfinished, failed or stored file with another size or checksum | `file_uploads:refused`, `ref_conflict` |

So a `ref` has to survive a reboot along with the file. The file's checksum
makes a good one, unless the device needs to send identical files separately.

A device never had a URL for a refused file, so nothing can have arrived under
its `ref`, and the `ref` is free to use again. A device told `too_large` can
trim the file and ask under the same one.

A failed upload has given up its room, so asking for it again can be answered
`storage_full`, `too_many`, or `too_large` if the limit has come down since. It
stays failed, and keeps its `file_id` for the next try. Its place in the daily
limit is still its own, so it's never answered `daily_limit`.

The server can miss a request when it's busy or restarting, and says nothing
when it does. With no answer after **30 seconds**, ask again, waiting longer
each time.

Once a file's record is deleted, its `ref` is forgotten, and the same request
starts again as a new file. A device that has seen `file_uploads:stored`
shouldn't ask again.

## When the device goes quiet

A device can send the whole file and lose its connection before saying so. So
the server looks in storage itself once the upload has had long enough: an hour
after its URL expires, and another hour for each whole 200 MB of its size. A
file of the right size is stored, and anything else is marked failed. A device
that comes back later asks again and gets the answer above.

The wait grows with the file because an upload can start just before its URL
expires and still be running hours later. 1 GB takes more than two hours at
1 Mbit/s.

## What the server keeps

The server keeps one record for each `ref` on a device, and the device's Files
tab lists them:

| State | When |
| --- | --- |
| Uploading | The device has been given a URL |
| Stored | Storage has the file, at the right size |
| Failed | Nothing of the right size was there [when the server looked](#when-the-device-goes-quiet), or a `size_mismatch` |
| Refused | `too_large`, `daily_limit` or `storage_full`, and the device has never had a URL for it |

A stored file and its record go together, when the product's
[retention](#how-long-files-and-records-are-kept) ends. **Failed and refused
records have no end date.** They stay until somebody deletes them, the device is
permanently deleted, or they pass the organization's own limit if it has one.
Nobody would otherwise know that the device had tried.

A refused file's record holds what the request said about it, the reason, the
limit at the time, and how many times it's been refused. One that's refused
again updates its record instead of adding another, and one that's then accepted
becomes Uploading.

The other reasons add no record:

- `rate_limited` and `too_many` only tell the device to wait, and the file is
  listed once it's accepted.
- `invalid` and `ref_conflict` are mistakes in the device's code, and an invalid
  request may not even name a file.
- `not_received` is about a file that already has a record. It stays Uploading,
  since the device can ask again.

With analytics on, all of them are in the device's Data History for three days,
as every message is.

### A device that's refused over and over

With no end date, a faulty device that used a new `ref` each time could add a
refused record every second, about 86,000 a day. So a device adds at most **100
refused records in 24 hours**. After that its refusals are counted together, in
one record for each reason, with how many there were and when the first and last
came. Each of those covers 24 hours at most, and then another is started. Once
fewer than 100 were added in the last 24 hours, the next refusal gets a record
of its own again.

- **Nothing goes uncounted**, and a device never adds more than 103 in 24 hours.
  What's lost is the name and size of each file past the first 100.
- **The device can't tell.** It gets the same answer as before.
- **It counts requests, not files**, since the `ref`s aren't kept. A device that
  asks five times about one of these files adds five.
- **Asking again about a file with its own record** updates that record, and
  doesn't use up any of the 100.

Failed files need no such guard. A device has at most 3 unfinished uploads, and
each takes two hours or more to be marked failed, so that's 36 a day at most.

## Limits

Three limits are set per organization. Each is **unlimited until it's set**:

| Limit | Column on `orgs` | Applies to |
| --- | --- | --- |
| File size, in bytes | `file_size_limit` | Each file |
| Files a day | `file_daily_limit` | Each device, over the last 24 hours |
| Storage, in bytes | `file_storage_limit` | All the organization's products together |

- **Whoever runs the instance sets them**, with
  `NervesHub.Accounts.set_org_file_limits/2` in a remote console. They're in no
  form or API that an organization's own members can reach.
- **A change applies to the next request.** They're read from the database for
  each one and not cached, so nothing has to restart or reconnect.
- `null` is unlimited and `0` lets nothing through.
- **Lowering one deletes nothing.** Files already stored stay until their
  retention ends, and new ones are refused until there's room.
- **Storage is counted across the organization** because adding a product is
  free, so a limit per product would be easy to get around. Each product's own
  use is still shown.
- **The daily limit counts files, not requests.** A file counts once, when its
  URL is first handed out, however often the device asks again. It's counted
  from the records, so it's the same on every node and survives a reconnect.

A file counts toward storage from the moment its URL is handed out until it's
deleted or has failed. A refused file never counts toward anything.

Some limits protect the server and storage, and aren't meant to be sold or
changed:

| Limit | Value |
| --- | --- |
| Messages | One a second, with a burst of 30, per device |
| Unfinished uploads | 3 per device |
| Refused records | 100 in 24 hours per device, then [counted together](#a-device-thats-refused-over-and-over) |
| One upload | 5 GB, the most S3 takes in one request. A larger file is `too_large` even with no limit set |

## How long files and records are kept

| What | Kept for | Who sets it |
| --- | --- | --- |
| A stored file and its record | 30 days from when it was stored, to begin with | The product's members, in its settings |
| A failed or refused record | No end date, unless `orgs.file_record_days_to_keep` is set. Then that many days from when the device last asked | Whoever runs the instance, with `set_org_file_limits/2` |

- **`file_record_days_to_keep` is `null` or at least 1.** The daily limit is
  counted from the records, so they have to last a day.
- **Setting or lowering it deletes the older records**, within an hour, and they
  can't be brought back. That's the opposite of the three limits above, which
  delete nothing.
- **It never touches a stored file**, and a product's retention never touches a
  failed or refused record.

A very slow upload can arrive after its file was marked failed, and nothing
counts it. So when a failed file's product retention has passed, counted from
when the device last asked, whatever is in storage for it is deleted and the
record stays.

## Writing a client

- **Updates come first.** Don't start an upload while a firmware update is
  being downloaded or installed.
- **Send one file at a time**, from a queue that survives a reboot. Limit the
  queue's size, and drop the oldest files first.
- **Stream from disk.** Don't read the file into memory, for the checksum or
  for the upload.
- **Leave the choice to the application.** The client sends what it's handed
  and nothing else. `NervesHubLink.send_file/1` already sends a file to an open
  console, so in `nerves_hub_link` this needs another name.
- **Stop when detached.** A `detach` naming `file_uploads` means the extension
  has been turned off. Keep or drop the queue, but don't ask until it's attached
  again.

## On the server

- **Signing needs no network.** The URL is worked out locally, so answering a
  new `file_uploads:request` costs a few database queries and no request to
  storage. So does refusing one.
- **The message limit comes first**, before the database is read or written, so
  a device that asks over and over costs no more than any other.
- **Limits are checked one request at a time.** The daily limit is checked with
  the device's row locked, or two requests could both take its last place. An
  organization's devices share its storage limit, so the bytes they've stored and
  are sending are kept as a total. Each request checks that and adds to it in one
  statement, and no request adds up every file while others wait.
- **Checking storage needs the network**, so it runs in a job and not in the
  device's message. Device nodes insert the job and a web node runs it, then
  answers over the device's extensions topic.
- **Downloads are always attachments.** A file is whatever a device chose to
  send, and could be a web page with a script in it. Nothing opens in the
  browser except previews of PNG, JPEG, GIF and WebP images.
- **Local disk storage needs an endpoint of its own** that takes the same `PUT`
  with a signed URL, so clients can't tell the difference. Files on local disk
  are served without signing in today, and a device's files must not be. A URL
  takes one upload at a time, and answers `409` to another, so a device can't
  fill the disk with copies nobody counted.
- **Downloads come from the bucket's own hostname**, even with
  `S3_DOWNLOAD_HOST` set. That's for a CDN, which could keep a copy of a file
  after it's deleted.
- **Files go with a device that's moved**, to another organization too. From
  then on they count toward that organization's storage and are kept for as long
  as the new product says. If they take the organization over its limit, nothing
  is deleted and new files are refused.
- **Deleting goes through storage.** Deleting a file, reaching its retention or
  permanently deleting its device queues a job to delete what's in storage, or
  the file would be left there with nothing pointing to it. That includes a
  failed file, since a very slow upload can arrive late. A refused file has
  nothing in storage.
- **Old records are deleted by an hourly job**, as audit logs are, but in
  batches: an organization given `file_record_days_to_keep` for the first time
  may have years of them.
- **The signature never reaches Data History.** It drops the query string from
  any field called `url`, so the field has to keep that name.

## In the web UI

A device's page has a Files tab. With the file browser on, it has two views: the
files NervesHub holds, and the ones on the device. This is the first. The tab
stays while the device has any files, even with the extension turned off.

- **Filters**: All, Stored, Uploading, Failed and Refused, each with its count,
  kept in the page's address so a view can be linked to. The list is paged.
- **Each says how long it's kept**: a date, or "No end date" for a failed or
  refused one without a limit.
- **Refusals counted together are one row**, such as "Refused 1,240 more times",
  with the reason and when the first and last came. It's deleted like any other.
- **A file opens in a side panel** with its details, and a preview if it's an
  image.
- **Deleting a file is in the device's Activity**, with who did it and which it
  was. One that's still uploading can't be deleted, since its device would only
  send it again.
- **Only images up to 20 MB get a preview**, and only those up to 2 MB a picture
  in the list, since the browser fetches the whole file to draw either.

*Planned:*

- **Several files can be selected**, a page at a time, then downloaded or
  deleted together. A file still uploading can't be selected.
- **Several files download as one zip.** A web node reads each from storage and
  passes it on as it goes, with nothing written to disk and nothing compressed.
  Only stored files go in, and two with the same name are numbered. A zip holds
  up to 5 GB of files, since this is the one download that passes through a web
  node.

A product's settings have a Device files card: how long stored files are kept,
and how much the product and its organization have stored. Shortening it asks
first when it would delete files.

| Permission | Lets a member |
| --- | --- |
| `device:view` | See the list and each file's details |
| `device:files:download` | Download files, and see previews |
| `device:files:delete` | Delete files and records |

Both new ones start with the `manage` role, and a custom role can have either. A
member limited to devices with certain tags reaches only those devices' files.

## In the API

*Planned.*

| Request | Does |
| --- | --- |
| `GET .../devices/:identifier/files` | Lists a device's files, newest first, paged, with a `status` filter |
| `GET .../devices/:identifier/files/:id` | Shows one |
| `GET .../devices/:identifier/files/:id/download` | Redirects to a signed URL, as a firmware download does. `409` if the file isn't stored |
| `DELETE .../devices/:identifier/files/:id` | Deletes one |

They're under `/api/orgs/:org_name/products/:product_name` and, like a device's
logs and metrics, under `/api` too. They take a user's token or a product's API
key, and check the same permissions as the web UI. The signed URL lasts five
minutes, which is how long a download has to start. There's no zip: a script can
ask for each file.

A failed or refused file with no end date has `null` for when it's deleted. Each
refused one has a `refused_count`, and where refusals were counted together its
`name`, `size` and `sha256` are `null`.

## Webhooks

*Planned.*

| Type | When |
| --- | --- |
| `device.file.uploaded` | A device's file was stored. |
| `device.file.failed` | A device's file failed or was refused, with the `reason`. Sent when the record is added or changes state, not each time the device asks, so refusals counted together send one. |

Both carry the file's `id`, `name`, `size`, `sha256`, `content_type`, `metadata`
and its address in the API. They never carry a signed URL: a webhook can sit in
a queue for longer than one lasts, and anyone who reads it later could download
the file.

## Not in 0.1.0

- **Asking a device for a file**, which is
  [`file_browser`](device_file_browser.md).
- **Resuming an interrupted upload**, or sending a large file in parts.
- **Files whose size isn't known when they start**, such as a live recording.

## What storage has to do

The size, checksum and write-once rules are enforced by storage, from the
signed headers, and not by NervesHub. Each was tested on Tigris on 2 January
2027, with URLs signed by `ExAws` and files up to 3 MB, and the first again with
1 GB and with the most a device can send, 5,000,000,000 bytes:

| Sent | Tigris answers |
| --- | --- |
| Everything as signed | `200` |
| More or fewer bytes than the signed `Content-Length` | `403`, nothing stored |
| Chunked, with no `Content-Length` | `403`, nothing stored |
| The right size with the wrong content | `400`, nothing stored |
| The same URL a second time | `412`, after receiving the whole file |
| A signed header left out | `403` |
| An upload started after the URL expired | `403` |
| An upload started before it expired and finished 14 seconds after, or 6 minutes after for the 5 GB file | `200` |
| A connection cut partway | Nothing stored |
| A little more than 5 GB (5,368,709,121 bytes) | No early refusal. It cuts the connection, and nothing is stored |

Tigris also returns the size and SHA-256 when asked about a stored file, and
serves it as an attachment when the download URL asks for that.

Another provider has to pass the same tests before this is turned on with it.
`NervesHub.Uploads.check_signed_uploads/0`, in a remote console, runs them
against the storage that's configured and deletes what it wrote. So it's off for
a whole instance until `DEVICE_FILES_ENABLED` is set. Until then, devices aren't
offered the extension and product settings don't show it.
Scaleway and AWS S3 haven't been tested.

NervesHub refuses a file over 5,000,000,000 bytes as `too_large` before handing
out a URL. S3 takes a little more in one request, but a device over S3's own
limit could send gigabytes before storage said no.
