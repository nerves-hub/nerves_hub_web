# Device File Browser

> **Status: proposal.** Nothing here is built yet. It builds on
> [device_files.md](device_files.md), which comes first.

The `file_browser` extension lets somebody look through a device's folders from
NervesHub, get a file from it, and send a file to it. The device has to be
online.

It's separate from `file_uploads`, and each works without the other. With
`file_uploads` the device decides what leaves it. Here a person reaches into the
device, which is closer to opening its console, so it has its own switch, its
own permissions, and a say for the firmware in what can be seen.

It comes in two versions:

| Version | Adds |
| --- | --- |
| `0.1.0` | Looking through folders, and getting files. Nothing on the device changes. |
| `0.2.0` | Sending files to the device. |

This document is the contract, for `nerves_hub_link`, the Rust agent and any
other client alike. Negotiation is the shared handshake in
[extensions_protocol.md](extensions_protocol.md). Attaching sends nothing in
either direction: a device says nothing until it's asked.

## What the device allows

**The firmware decides which folders can be seen, and NervesHub can't change
it.** A client is configured with a list of folders, each either read-only or
writable:

```elixir
config :nerves_hub_link,
  file_browser: [
    folders: [{"/data", :read_write}, {"/etc", :read_only}]
  ]
```

- **With no folders set, a client doesn't offer the extension.** Turning it on
  in NervesHub isn't enough by itself.
- **Everything else is refused** as `not_allowed`. The client resolves `..` and
  symbolic links first, then checks where the path really leads, so a link can't
  lead out of a folder that's allowed.
- **A client never lists or sends its own credentials**, even in a folder that's
  allowed: the certificate, private key and shared secret it connects with. A
  Nerves device can keep its key in `/data/nerves-hub`.

Anything else secret in those folders can be read by whoever may browse, so the
list should be as short as it can be.

## Looking through folders

```text
1.  server -> device   file_browser:list      a folder, or nothing for the top
2.  device -> server   file_browser:listing   what's in it
```

### `file_browser:list`

```json
{"request_id": "0199de01-5a0e-7c1b-8f0e-2b7f5f0f6f11", "path": "/data/log"}
```

Without a `path`, the device answers with the folders it allows. Every message
that follows from a request carries its `request_id`.

### `file_browser:listing`

```json
{
  "request_id": "0199de01-5a0e-7c1b-8f0e-2b7f5f0f6f11",
  "path": "/data/log",
  "writable": true,
  "free": 412300000,
  "entries": [
    {"name": "archive", "type": "directory", "modified_at": "2027-01-01T22:10:00Z"},
    {"name": "system.log", "type": "file", "size": 8210331, "modified_at": "2027-01-02T09:14:03Z"}
  ],
  "more": false
}
```

| Field | Notes |
| --- | --- |
| `writable` | Whether files can be sent to this folder. Always `false` from a `0.1.0` client. |
| `free` | Free space in bytes where the folder is, if the device knows. |
| `entries` | Sorted by name, at most 500. |
| `more` | Whether there are others. Ask again with `after` set to the last name to get them. |

An entry's `type` is `file`, `directory` or `other`. A link is listed as what it
leads to, and left out if that isn't allowed. `other` is anything that can't be
sent, such as a socket or a device node. A file in `/proc` has no size until
it's read, so it's `other` too.

Left out as well: `modified_at` when the device has no clock, and a name that
isn't valid UTF-8, which the message can't carry.

## Getting a file

```text
1.  server -> device   file_browser:get       the path
2.  device -> server   file_browser:request   the file's size and checksum
3.  server -> device   file_browser:upload    where to send it
4.  device -> storage  HTTP PUT               the file
5.  device -> server   file_browser:uploaded  it's sent
6.  server -> device   file_browser:stored    it arrived
```

Steps 2 to 6 are the frames in [device_files.md](device_files.md#the-frames),
with the same fields and rules, under this extension's name. The `ref` is the
`request_id`. `file_browser:refused` can answer step 2 or 5, as
`file_uploads:refused` does. So a client needs the upload code once.

### `file_browser:get`

```json
{"request_id": "0199de02-1c44-7f0a-9a53-90d1f5b3a7c2", "path": "/data/log/system.log", "max_size": 5000000000}
```

**Send the file as it was when asked.** People will pick logs that are still
being written. The device notes the file's size first, then reads exactly that
many bytes, both for the checksum and for the upload, so lines added meanwhile
don't matter. If those bytes change, as when a log is rotated, storage turns the
upload away and the device answers `changed`.

An empty file can't be sent, and the web UI doesn't offer it.

### Where it goes

Whoever asks picks one of two, and the device isn't told which:

| | Save to NervesHub | Download |
| --- | --- | --- |
| The file | Is kept and listed like any other, with who asked and its path | Goes to whoever asked, and is deleted from storage an hour later |
| In the Files tab | Yes | No |
| Counts toward storage | Yes | No |

The organization's size limit applies to both, and its daily limit to neither,
since that's about what a device sends by itself.

A download goes through storage and not over the device's websocket. The
websocket also carries its heartbeats and firmware updates, and a large file
would hold both up. So the download starts in the browser once the device has
finished sending, and the page shows how far it's got until then.

## Sending a file

From `0.2.0`, and only to a folder the device says is `writable`.

```text
1.  server -> device   file_browser:put       the path, and where to get the file
2.  storage -> device  HTTP GET               the file
3.  device -> server   file_browser:saved     it's in place
```

### `file_browser:put`

```json
{
  "request_id": "0199de03-77aa-7d52-8b1e-44c1a0c9e6f3",
  "path": "/data/config/wifi.json",
  "size": 1204,
  "sha256": "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
  "url": "https://storage.example.com/...",
  "expires_in": 3600,
  "replace": false
}
```

The device:

1. Checks that the folder is there and writable, and has room for `size`.
2. Answers `exists` if a file is already there and `replace` isn't `true`. A
   folder is never replaced.
3. Downloads to a temporary file in the same folder, and checks its size and
   checksum.
4. Flushes it to disk and renames it into place, so a power cut leaves the old
   file or the new one, never half of one. A file that's replaced keeps its
   permissions and owner.
5. Sends `file_browser:saved`, or deletes the temporary file and says what went
   wrong.

Most of a Nerves device's filesystem is read-only, so what can be written is
usually under `/data`. Folders aren't created.

The file reaches NervesHub the way an archive does: through a web node, which
works out the checksum and puts it in storage. It can be as large as an archive,
200 MB unless the instance changes that. It's deleted from storage an hour after
the device answers, or a day after it was sent if the device never does.

## While it's happening

### `file_browser:progress`

```json
{"request_id": "0199de02-1c44-7f0a-9a53-90d1f5b3a7c2", "bytes": 3145728}
```

Somebody is waiting, so the device says how much it has sent or saved, at most
once a second. Uploads a device starts by itself don't report this.

### `file_browser:cancel`

```json
{"request_id": "0199de02-1c44-7f0a-9a53-90d1f5b3a7c2"}
```

Sent when whoever asked changes their mind. The device stops, tidies up and
answers `cancelled`.

### `file_browser:error`

```json
{"request_id": "0199de02-1c44-7f0a-9a53-90d1f5b3a7c2", "reason": "not_found"}
```

| `reason` | Meaning |
| --- | --- |
| `not_found` | Nothing is there. It may have gone since the folder was listed. |
| `not_allowed` | The device's firmware doesn't allow it, or the client can't read or write there. |
| `not_a_directory`, `not_a_file` | The path is the other kind. |
| `too_large` | Over `max_size`. |
| `changed` | The file changed while it was being sent. |
| `exists` | A file is already there. |
| `no_space` | There isn't room for it. |
| `checksum` | What arrived isn't what was sent. |
| `busy` | A firmware update is under way, or too much is already waiting. |
| `cancelled` | It was asked to stop. |
| `failed` | Anything else, with a `message` to show. |

A reason the server doesn't know is shown as `failed`.

A device moves one file at a time and keeps up to 10 waiting. **Updates come
first**: it starts nothing while a firmware update is being downloaded or
installed.

Nothing here survives a lost connection. The device drops what it was doing,
and the page says so and offers to try again. With no answer to a `list` or a
`get` after 10 seconds, the page says the device didn't answer.

Leaving the page is different. A file being saved to NervesHub carries on, and
so does one being sent once NervesHub has it. A download is cancelled, since
there's nobody left to hand it to, so the browser asks before leaving.

## Permissions

| Permission | Lets a member |
| --- | --- |
| `device:files:browse` | Look through a device's folders, and save a file from it to NervesHub |
| `device:files:browse` and `device:files:download` | Download a file from the device |
| `device:files:send` | Send a file to the device. Needs `device:files:browse` too |

They start with the `manage` role, like `device:console`, and a custom role can
have either. The console already allows all of this and more, so these are for
people who should have files and not a console.

Sending a file to a device can change how it behaves, as opening its console
can. `device:files:send` shouldn't be given more freely than `device:console`.

## In the web UI

With the extension on, the Files tab has two views: the files NervesHub holds,
which [device_files.md](device_files.md#in-the-web-ui) covers, and the ones on
the device. The second isn't there for a member who may not browse.

- **One folder at a time**, folders first, with its path to go back up by and
  the free space.
- **A file can be saved to NervesHub or downloaded** from its row.
- **A file is sent by dropping it on the folder**, or with a button. In a folder
  that isn't `writable` the button isn't there, and dropping a file says why.
- **Replacing a file always asks first**, showing the size and date of both
  copies. Dropping several asks once, and names the ones it would replace.
- **Files on their way are listed above the folder** and stay there while
  somebody looks through others: how far each has got, what it's waiting for, or
  why it failed.

## On the server

- **Turned on per product**, then per device if needed, like every extension.
  Products that already exist start with it off, and ones created in the web UI
  with it on. `DEVICE_FILES_ENABLED` has to be set for the instance, as it does
  for `file_uploads`.
- **Every transfer is in the device's Activity**: who got which file and whether
  it was kept or downloaded, and who sent which file, where to, and whether it
  replaced one. Looking through folders isn't, as there would be an entry for
  every click. Data History has each folder that was asked for.
- **Listings aren't stored.** They go to the page that asked and nowhere else. A
  device's other viewers may not have permission to see them, so the answer is
  matched to its `request_id`, and one that nobody is waiting for is dropped.
  Data History keeps a listing's size and not what's in it, as it does for the
  local shell, since anyone who can see the device can read it.
- **Everything in a listing is the device's word.** A name can hold anything but
  `/`, so it's always shown as text, and is cleaned before it becomes a
  download's filename.
- **The signature never reaches Data History**, as with `file_uploads`.

## Clients

`nerves_hub_link` and the Rust agent can do all of this. An ESP32 has a
filesystem only if its firmware sets one up, and neither ESP32 client uses one
today, so they don't offer this extension. They can still send files with
`file_uploads`.

The console can already be sent a file by dropping it on the terminal. That
stays for devices without this extension. It always saves to one folder, and the
console takes no typing until it's done.

## Not planned

Editing, renaming, moving and deleting files, and creating folders. The console
does those.

Getting several files or a whole folder at once, and asking for a file through
the API, could come later.
