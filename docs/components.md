# Device Components

The `components` extension carries the things a device is connected to: a
microcontroller on a UART, Zigbee and Z-Wave nodes paired to its radio, a USB
peripheral. NervesHub calls each of these a **component**. It is off by default
and turned on per product, like every extension.

This document is the contract. `nerves_hub_link` is the reference client, but
nothing here is Elixir-shaped on purpose: the Rust agent and an ESP-IDF client
report through the same frames.

Version 0.1.0 is the inventory: which components a device has, what they are,
and which version of each thing they hold: their firmware, and any
configuration or model loaded onto them. It also carries what each component
measures and the state it is in (a lock being locked); see
[Readings and state](#readings-and-state), and updates to what a component
holds; see [Updates](#updates). All of it builds on the identity defined
here.

## The frames

Negotiation is the shared handshake in
[extensions_protocol.md](extensions_protocol.md). Once attached:

```text
server -> device   components:sync      {} or {"refresh": true}
device -> server   components:snapshot  {"components": [{"namespace": "zigbee", ..}, ..]}
device -> server   components:readings  {"reports": [..]}
device -> server   components:state     {"namespace": "zwave", "serial": "..", "state": "lock", "value": "unlocked", ..}
```

The last two are optional, and described under
[Readings and state](#readings-and-state). A device that only keeps an
inventory sends snapshots and nothing else. Updates add the frames under
[Updates](#updates).

The inventory has no per-component events. A device's components change rarely, a set
is easy to send whole, and a set can't drift the way a stream of events can: a
missed "removed" event would leave a component listed for ever. The platform
compares each snapshot with what it has stored and writes only what changed,
so sending the same set again costs a comparison, and a note of when it came.

### `components:sync`

Sent as soon as the extension is attached, and again later when the platform
needs the set (see [Rate limit](#rate-limit)). A device must answer every one
with a snapshot.

```json
{}
```

```json
{"refresh": true}
```

`refresh` is set when a person asked, from the web UI, for the device to look
again. A device that can check on its components, such as pinging a Zigbee
node, should do so before answering rather than send what it last knew. A
device that can't just answers. Both are correct.

### `components:snapshot`

**Every** component the device currently has, reachable or not.

```json
{
  "components": [
    {
      "namespace": "mcu",
      "vendor": "raspberrypi",
      "model": "rp2350",
      "serial": "e6614c311b4a2c2f",
      "name": "Power controller",
      "vendor_name": "Raspberry Pi",
      "model_name": "RP2350",
      "address": "UART0",
      "versions": {"firmware": "1.4.2", "sensor_model": "2026.11"}
    },
    {
      "namespace": "zigbee",
      "vendor": "1286",
      "model": "SNZB-02D",
      "serial": "00:12:4b:00:2a:3f:91:c7",
      "name": "Freezer probe A",
      "vendor_name": "Sonoff",
      "hardware_revision": "B2",
      "versions": {"firmware": "2.1.0"},
      "last_seen_at": "2026-11-24T10:42:11Z"
    },
    {
      "namespace": "zwave",
      "vendor": "0129",
      "model": "8002:0600",
      "serial": "34028-23669-20938-46346-33746-07431-56821-14553",
      "name": "Office lock",
      "address": "node 9",
      "versions": {"firmware": "2.2.1", "keypad_config": "7"},
      "reachable": false,
      "last_seen_at": "2026-11-24T07:12:40Z"
    }
  ]
}
```

A device sends a snapshot when asked, and may send one at any time without
being asked. It should send one whenever its set or anything in it changes: a
component paired or removed, one that stops or starts answering, a new version
of anything one holds. Wait **five seconds** after a change before sending, so that pairing
twenty sensors in a row sends one snapshot rather than twenty.

`{"components": []}` says the device has none.

| Field | Required | Notes |
| --- | --- | --- |
| `namespace` | yes | What kind of component, and how to read `vendor`, `model` and `serial`. See [Namespaces](#namespaces). |
| `vendor` | yes | Who made it, as its protocol identifies them. |
| `model` | yes | What it is, as its protocol identifies it. |
| `serial` | yes | Which one it is, as a string that stays the same for this component. Unique within its namespace on this device. It needn't be a serial number: see [Components without a serial number](#components-without-a-serial-number). |
| `name` | no | What the device's application calls it ("Freezer probe A"). Shown in place of the model. |
| `vendor_name` | no | The maker's name, when the component says ("Sonoff", from a Zigbee node's Basic cluster). |
| `model_name` | no | The model's name, when the component says ("SNZB-02D"). |
| `hardware_revision` | no | A string. |
| `versions` | no | An object: what the component holds, and which version of each. See [Versions](#versions). |
| `address` | no | Where the component is on its bus ("UART0", "node 9", a USB port path). |
| `reachable` | no | `false` when the device has the component but couldn't reach it the last time it tried. Defaults to `true`. |
| `last_seen_at` | no | ISO 8601 with an offset. When the device last heard from the component. See [Timestamps](#timestamps). |

An optional field sent as an empty string counts as left out. Fields not
listed here are ignored, so a later version can add some without
breaking a platform that doesn't know them yet.

Together, `namespace`, `vendor` and `model` are the component's **model**. The
product's Components page groups by it, and later versions hang thresholds and
updates off it. `namespace` and `serial` are the component's identity on the
device.

### Versions

`versions` says what the component holds and which version of each. Each key
names one thing, written as a namespace is (lower case letters, digits and
`_`, starting with a letter, at most 32 characters), and each value is that
thing's version, as a string:

```json
"versions": {"firmware": "2.2.1", "keypad_config": "7"}
```

- **`firmware`** is the component's firmware, and the key every client uses
  for it. Pages show it as the component's firmware.
- **Any other key** is yours: a configuration file, a machine learning model,
  a calibration table. Pick a name and keep it, since a change of name reads
  as one thing removed and another added.

A Zigbee node's `firmware` is its OTA cluster's current file version, written
`0x` and eight lower case hex digits: `0x00001006`. That is the file version a
Zigbee OTA file's header carries, so an update to it can be confirmed.

A version is stored as sent and compared exactly, never read as semver: plenty
of component firmware isn't, and a configuration may have no version scheme at
all. Report the version of everything a component holds, firmware or not.
When NervesHub sends updates to components ([Updates](#updates)), an update
counts as done once the component reports the version it carried, so a
version NervesHub can't see is an update it can't confirm.

`versions` is optional, and so is every key in it, `firmware` included: a USB
peripheral or a Zigbee node that can't be asked for its firmware leaves it
out, and pages show no firmware for it. A version sent empty counts as left
out.

### What is rejected

A snapshot is rejected whole, and nothing stored changes, when:

- `components` isn't a list,
- it has more than **500** entries,
- any entry is missing a required field or sends one empty,
- a required field isn't a string, or `name`, `vendor_name`, `model_name`,
  `hardware_revision` or `address` is sent and isn't a string,
- any string isn't valid UTF-8, holds a NUL character, is longer than
  **255 characters**, or is a `namespace` that breaks the rule below,
- `reachable` is sent and isn't `true` or `false`,
- `versions` isn't an object, has more than **16** keys, has a key that breaks
  the namespace rule, or has a value that isn't a string, or
- two entries share a `namespace` and `serial`.

The set replaces what is stored, so applying the rest of a snapshot would mark
every entry that couldn't be read as gone. A rejected snapshot is logged on the
platform. Fix the client; resending the same snapshot gets the same answer.

## Namespaces

A namespace is lower case letters, digits and `_`, starting with a letter, at
most 32 characters. These have a convention, and should be used as written
whenever a component fits one:

| Namespace | `vendor` | `model` | `serial` |
| --- | --- | --- | --- |
| `mcu` | The chip maker, lower case: `raspberrypi`, `st`, `espressif` | The part, lower case: `rp2350`, `stm32g0b1` | The chip's unique ID, lower case hex |
| `zigbee` | Manufacturer code, 4 hex digits | The Basic cluster's model identifier, as the node sends it: `SNZB-02D` | IEEE address, `00:12:4b:00:2a:3f:91:c7` |
| `zwave` | Manufacturer ID, 4 hex digits | Product type and product ID, `8002:0600` | The node's DSK, `34028-23669-...`, or the home ID and node ID, `e3a177c2:9`, for a node without one |
| `ble` | Bluetooth SIG company identifier, 4 hex digits | Yours | The device address, `c4:5b:be:01:22:9f` |
| `usb` | Vendor ID, 4 hex digits | Product ID, 4 hex digits | Vendor ID, product ID and serial number string, `0403:6001:A50285BI`, or the port path in place of the serial number when it has none, `1a86:7523@1-1.3` |
| `container` | The image's registry host, `ghcr.io` | The image's repository, `nerves-hub/nerves-hub` | The Compose project and service, `shop/web`. See [containers.md](containers.md) |
| `custom` | Yours | Yours | Yours |

Hex is lower case with no `0x`, so the same component is written the same way
by every client.

A few of these are chosen to survive things a gateway does routinely:

- **Zigbee `model`** is the model identifier string every node answers with,
  not the image type it reports for firmware updates. Not every node supports
  updates, and every node has a Basic cluster. The device checks an OTA
  file's image type against the node before it installs it; see
  [Updates](#updates).
- **Z-Wave `serial`** is the DSK where the node has one: the key printed on an
  S2 device, which stays the same when the node is excluded and included again.
  A node ID doesn't, so a node without a DSK shows as a new component after
  it is included again. The old one goes Missing until somebody forgets it.
- **USB `serial`** starts with the vendor and product ID because a USB serial
  number is only meant to be unique for one vendor and product, and plenty of
  cheap devices share one such as `0001`. Two that collided would reject the
  whole snapshot. A device that comes back under another vendor or product ID
  while its firmware is updated, as many do in their bootloader, should go on
  being reported under the one it normally has until it returns.

Any other namespace is accepted and shown as written, so a client doesn't have
to wait for the platform to report a new kind of component. Use `custom` until
a convention is agreed, rather than inventing a namespace two clients might
spell differently.

### Components without a serial number

Plenty of components have no serial number: an I2C sensor, a USB device that
doesn't report one, a microcontroller without a unique ID. `serial` is still
required, because it is how the platform tells one snapshot's components from
the next, and how a reading or state change names its component. Send the
first of these the component has:

1. A hardware ID: a serial number, a unique chip ID, a radio address.
2. Where it is on the device, when nothing else is connected there: the bus and
   address (`i2c-1:76`), a USB port path (`1-1.3`), a slot or connector name.
3. The application's own name for it, when the application knows which one it
   is: `freezer-probe-a`.
4. The model, when the device can only ever have one of it: a power
   controller soldered to the board, `rp2040`. A second one of the same model
   would need a `serial` of its own, and changing the first one's then makes
   it a new component, so don't use this where a second one could be added.

Whatever is sent becomes the component, so keep it the same for as long as
the component is the same one. A component sent under a new `serial` is a new
component, with no history, and the old one goes Missing until somebody
forgets it. That is why a hardware ID comes first: a sensor moved to another
port or renamed keeps it.

Never send a value that changes on its own, such as an index in a list, a
random ID made at boot, or a kernel device name like `ttyUSB0` that can swap
with another device on the next boot.

## Status

The platform works out each component's status from snapshots:

- **Working**: in the latest snapshot, and reachable.
- **Missing**: in the latest snapshot with `reachable: false`, or no longer in
  the snapshot at all. The web UI says which: "can't reach it" or "stopped
  listing it".

There is no way yet to say a component is reachable but faulty. Error and
Warning come in a later version.

A component that is no longer listed is kept, not deleted. A sensor whose
battery has died often drops out of its gateway's list, and the interesting
thing about it is where it was and when it went. If it is listed again it comes
back as the same component, with its history. A person can forget a Missing
component from the web UI; it comes back if the device lists it again.

A device keeps at most **1,000** components, listed or not. Past that, the
platform forgets the ones that have been missing longest. A device can't list
more than 500 at once, so only components it has stopped listing are ever
forgotten this way.

A device that disconnects keeps its components as they were. Its connection
status already says it has gone, and marking every component Missing at the
same time would bury whichever one actually failed. The snapshot on reconnect
corrects anything that changed.

The same `namespace` and `serial` on two devices are two components. A sensor
moved to another gateway shows on the new one, and as Missing on the old one
until somebody forgets it there.

## Timestamps

`last_seen_at` follows the rules in
[alarms.md](alarms.md#timestamps): a time more than **1 hour** ahead of the
platform's clock, or more than **72 hours** behind it, isn't believed. When a
snapshot has no believable time for a component, the platform keeps the last
one it had. Where it has none, the web UI shows a working component as seen now
while the device is connected, and when the device itself was last seen once it
isn't. A missing one shows when it went missing.

A client that has no clock should leave `last_seen_at` out.

## Rate limit

One snapshot every ten seconds, with a burst of three, per device. The bucket
belongs to this extension alone.

A snapshot over the limit is dropped, and the platform sends `components:sync`
**thirty seconds** later. The snapshot that comes back carries whatever the
dropped one would have said. However many are dropped, only one sync is sent.

## What is stored

Each device's components are stored in PostgreSQL: identity, names, versions,
status, when each was first seen, when the device last heard from
it, and when it went missing. The device page's Components tab, the Components
card on its Details tab and the product's Components page read them. An open
device page updates as snapshots come.

When the latest snapshot came is kept with them, whether or not it changed
anything. The device page says how long ago the device last reported its
components, which is the latest of that, a reading, a state change and an
update's status.

Each change is also recorded as **history** in ClickHouse: a component
appearing, going missing, coming back, changing the version of something it
holds, or being forgotten.
A snapshot that changes nothing adds no history. A NervesHub deployment without
ClickHouse keeps the current components and skips the history.

Deleting a device deletes its components. A device that is restored lists them
again with its next snapshot, as new components. A device moved to another
product takes its components with it, but its history is kept under the
product it was recorded in, so the component's Recent list starts again from
the move, as its metrics do.

Turning the extension off for a product or a device stops new snapshots and
keeps what is stored.

## Readings and state

Besides being listed, a component can report two things:

- **Readings**: numbers it measures, such as a probe's temperature or a lock's
  battery. A stream, kept as history.
- **State**: named values that change now and then, such as a lock's `lock`
  being `locked`, `unlocked` or `jammed`. Every change is kept.

Neither changes a component's status, which stays Working or Missing. Both
are optional: a device sends them for the components that have them.

Readings and state changes name their component by `namespace` and `serial`.
A frame for a component the platform hasn't been sent in a snapshot is
ignored, and the platform sends `components:sync`, at most once every thirty
seconds, so the device can list it.

### State in a snapshot

A snapshot entry may also carry the component's current state. State then
can't drift: a change that was dropped, or made while the device was offline,
is put right by the next snapshot.

```json
{
  "namespace": "zwave",
  "vendor": "0129",
  "model": "8002:0600",
  "serial": "34028-23669-20938-46346-33746-07431-56821-14553",
  "name": "Office lock",
  "state": {"lock": "unlocked"}
}
```

`state` is `{state: value}` and replaces the component's stored state, so a
state left out is no longer shown. Leave the field out to say nothing about
state. Readings are never part of a snapshot.

Each name and value follows the rules for [`components:state`](#componentsstate).
An entry whose `state` isn't an object, has more than **8** states, has a name
that breaks the rule, or has a value that is empty, isn't a string, holds a NUL
or is over 64 characters, rejects the whole snapshot, as anything under
[What is rejected](#what-is-rejected) does.

### `components:readings`

```json
{
  "reports": [
    {
      "namespace": "zigbee",
      "serial": "00:12:4b:00:2a:3f:91:c7",
      "timestamp": "2026-11-24T10:40:00Z",
      "metrics": {"temperature": -18.9, "battery": 87}
    },
    {
      "namespace": "zigbee",
      "serial": "a4:c1:38:5e:20:7b:91:04",
      "timestamp": "2026-11-24T10:41:00Z",
      "metrics": {"co2": 1240, "temperature": 21.4, "humidity": 48}
    }
  ]
}
```

The rules are the ones [metrics.md](metrics.md) sets for a device's own
metrics, applied per component:

- One message may carry **60 reports**, for any mix of components. Send what
  the components measured since the last message, rather than one message per
  reading.
- A report missing a field is skipped, and the rest of the batch is stored.
  So is one whose `namespace` breaks the namespace rule, or whose `serial` is
  empty, over 255 characters, or not text PostgreSQL can store (invalid UTF-8,
  or holding a NUL).
- A `timestamp` more than **24 hours** behind the platform's clock, or more
  than **1 hour** ahead of it, is unreadable, and the report is skipped. A
  clock further ahead would make its readings newer than any the corrected
  clock sent.
- A metric name must match `^[a-z][a-z0-9_]{0,63}$`. At most **20** names per
  report are kept, in sorted order. A value that is not a number is dropped,
  and so is one larger than **10¹⁵** either side of zero.

Pick names a person can read, and the same names for the same quantity on
every model: `temperature` in degrees Celsius, `humidity` and `battery` in
percent, `co2` in ppm.

The platform keeps the latest value of each reading with the component,
merged from every report, so a component that reports its battery less often
than its temperature keeps both. A report older than the stored value of a
reading doesn't replace it. A component keeps at most **20** latest values,
the most recently reported.

The latest values are written at most once every **10 seconds** of the
device's clock for each component, unless a report brings a reading the
component hasn't had before. So a component reporting every second shows a
value up to ten seconds old in the lists, while its charts have every reading.

### `components:state`

```json
{
  "namespace": "zwave",
  "serial": "34028-23669-20938-46346-33746-07431-56821-14553",
  "state": "lock",
  "value": "unlocked",
  "changed_at": "2026-11-24T09:41:00Z",
  "detail": "by keypad, user 3"
}
```

| Field | Required | Notes |
| --- | --- | --- |
| `namespace`, `serial` | yes | The component. |
| `state` | yes | What changed. Matches `^[a-z][a-z0-9_]{0,63}$`. |
| `value` | yes | What it is now. A string of at most 64 characters, with no NUL. |
| `changed_at` | no, but send it | ISO 8601 with an offset. Believed within **1 hour** ahead and **72 hours** behind the platform's clock, as in [alarms.md](alarms.md#timestamps), and otherwise replaced by the time the message arrived. |
| `detail` | no | Who or what changed it, shown beside the change. At most 255 characters, with no NUL. |

A change whose `namespace`, `serial`, `state`, `value` or `detail` breaks
these rules is dropped.

A component may have at most **8** states. Sending the value it already has
does nothing, so a device unsure whether a change arrived can send it again.
A change whose `changed_at` is older than the one stored for that state is
ignored too, so a retried change can't undo a newer one. A value set by a
snapshot has no time from the device, so any change replaces it.

### Rate limits for readings and state

- `components:readings`: one message a second, with a burst of five, per
  device. One token a message, whatever it carries.
- `components:state`: five a second, with a burst of twenty, per device. A
  change over the limit is dropped, and the platform sends `components:sync`
  thirty seconds later; the snapshot that comes back carries the state the
  dropped changes would have.
- Snapshots keep their own bucket, described under [Rate limit](#rate-limit).

### What is stored for readings and state

- The latest readings and current state of each component are kept in
  PostgreSQL with the component, for the lists and the side panel.
- Every reading is kept as history in ClickHouse for **30 days**, for the
  charts, with the device's firmware at the time.
- Every state change is added to the component's history in ClickHouse, which
  is kept for **90 days**. A component's panel draws each state's last day
  from its latest **300** changes; a state that changed more often than that
  shows the time before them as unknown.

## Updates

NervesHub sends and records everything below. A device's page shows how the
update on each of its components is going, as the device reports it. A
deployment group's Overview shows how each artifact its release carries is
going, and a component model's page lists the updates that failed, for a person
to retry.

A deployment release can update what a component holds. A release carries the
device's firmware plus at most one **artifact** per component model and
`versions` key: Power controller `firmware` 1.5.0, Door lock `keypad_config`
8. Each artifact names the key it fills and the version it carries, and a
component is up to date when it reports that version under that key.

NervesHub tells the device what its release wants, and the device does the
rest: it works out which of its components need an artifact, installs them in
the order that suits it, retries what fails, and reports how each one is
going.

```text
server -> device   components:target_versions          {"artifacts": [{"update_id": "..", "namespace": "zigbee", ..}, ..]}
device -> server   components:update_status            {"update_id": "..", "serial": "..", "status": "installing", ..}
device -> server   components:request_target_versions  {}
```

### When updates are sent

A device is sent the list its deployment group's current release carries, and
only once it runs that release's firmware. The orchestrator stages firmware
and nothing else, so it plays no part here.

NervesHub sends `components:target_versions` only:

- **When the device joins**, once the extension is attached, at most three
  times a minute however often it joins or attaches.
- **When its group gets a release without new firmware**, such as one that only
  updates the door locks, or its paused group is resumed. A release with new
  firmware is sent when the device joins again on that firmware.
- **When a person retries** one of its components from the web UI.
- **When a person sends it a version by hand** (see
  [Sending a version by hand](#sending-a-version-by-hand)), or its updates are
  turned back on.

A device can also ask for it with
[`components:request_target_versions`](#componentsrequest_target_versions).

A device in a paused group, or whose firmware updates are Off, is sent
nothing, and keeps what it had, unless a person sent it a version by hand.
Automatic and Device managed devices are sent the same list, since the update
mode only decides how a firmware update starts.

Each message is the whole list, never a change, for the reason snapshots are:
a missed change would leave a device installing something nobody wants any
more. It holds every artifact the release carries, and is empty when the
release carries none, so a device drops what an earlier release asked for.

NervesHub never sends a list just to stop a device. A device that starts a
firmware update stops its component updates itself (see
[What the device does with it](#what-the-device-does-with-it)). A device that
leaves its group, or has its updates turned Off, is sent nothing and finishes
what it has until it next joins.

### Sending a version by hand

A person with `device:push-update` can send one device one of its product's
artifacts, to test a build on it: Send a version in a component's panel on the
device page, or `POST .../devices/:identifier/component_version` with the
artifact's `uuid`. The device must have a component of the artifact's
model.

- The device's updates are turned Off, so it gets nothing from its release,
  firmware included. That includes a Device managed device, which has to be made
  Device managed again afterwards.
- While they stay Off, its list holds only what was sent by hand, one artifact
  per model. As with any list, the device cancels what it hasn't started that
  the list leaves out. Deleting the artifact only keeps it from being sent
  again: a device that already has it on its list isn't told.
- Turning its updates back on sends the release's list again, all of it under
  new `update_id`s, since the device never tries one it cancelled again. A
  device that has no release to follow is sent nothing, and keeps what it has.
  Components already reporting the release's version are left alone, as ever.

### Following an update from outside

`GET .../devices/:identifier/components` says how the updates a device is due are
going, whether its release or a person sent them. An update is `pending` until
the device says something about it, and one that is done isn't listed: the
component reports the version instead, which for a container image can be any of
the artifact's `alternate_versions`. So a component has settled once every update
left on it is `failed` or `unconfirmed`, or none is left.

### Workflow steps

Workflow steps wait for firmware only.

- **A release with new firmware** is staged by its steps, and its components
  with it, since a device is sent its list once it runs the new firmware. A
  step completes once its devices run the firmware, whether or not their
  components have finished.
- **A release without new firmware** skips its group's workflow and goes to
  every device in the group at once, since every device already runs its
  firmware and no step would have anything to wait for. The release dialog
  says so, and suggests trying it on a smaller group first.

Steps that also wait for components, with component failures counting
towards a step's failure tolerance, are left for later.

### `components:target_versions`

```json
{
  "artifacts": [
    {
      "update_id": "6f1c2a9e-3d4b-4f0a-9b1e-7c2d5e8f0a13",
      "namespace": "zigbee",
      "vendor": "1286",
      "model": "SNZB-02D",
      "key": "firmware",
      "version": "0x00001006",
      "label": "1.0.6",
      "format": "zigbee_ota",
      "url": "https://..",
      "size": 233472,
      "sha256": "e20b7c44..91af",
      "expires_at": "2026-12-03T10:42:00Z"
    }
  ]
}
```

| Field | Notes |
| --- | --- |
| `update_id` | A UUID for this artifact on this device. Every status about it carries it. It changes only when the release changes, a person retries it, or a person sends the device a version by hand. |
| `namespace`, `vendor`, `model` | The model the artifact is for. |
| `key` | The `versions` key the artifact fills. |
| `version` | What a component should report under `key` once it runs the artifact, compared exactly as written. |
| `label` | Optional. What a person calls the version (`1.0.6` for `0x00001006`, a tag for a container's digest). For logs and local displays; never compared. |
| `format` | What the artifact is, so the device knows how to install it. See below. |

| `format` | What it is |
| --- | --- |
| `uf2` | A UF2 file, flashed to a microcontroller. |
| `zigbee_ota` | A Zigbee OTA upgrade file, served to the node over the radio. |
| `docker_archive` | A gzipped OCI image layout, from `docker save` or `podman save --format oci-archive`, for `docker load`. See [containers.md](containers.md). |
| `image_reference` | A container image the device pulls from its registry. See [containers.md](containers.md). |
| `binary` | Any other file, handed to the device's application as it is. |

Every format but `image_reference` is a file:

| Field | Notes |
| --- | --- |
| `url` | Where to download it. An HTTPS address that needs no credentials. |
| `size` | In bytes. |
| `sha256` | Lower case hex. The device must check the file against it before installing anything. |
| `expires_at` | When `url` stops working, ISO 8601 with an offset. At least 24 hours after it was sent. |
| `platform` | `docker_archive` only: the one platform the archive holds, `linux/arm64`. |
| `index_digest` | `docker_archive` only: the digest the archive's `index.json` points to. `version` is the image's config digest, which Podman and Docker's classic store report as its ID; Docker's containerd store reports this one instead. Either counts as `version`. |

An `image_reference` names an image instead:

```json
"format": "image_reference",
"reference": "ghcr.io/nerves-hub/nerves-hub@sha256:7d41c0e2..a9f3",
"tag": "2.6.1",
"manifest_digests": ["sha256:0b8e5f..", "sha256:c41a9d.."]
```

`reference` is always pinned by digest, and that digest is `version`. `tag`
is the tag it was looked up from, for the device to apply locally if it wants
to; never pull by it. `manifest_digests` lists the digest of each platform's
manifest when `reference` is a multi-platform index, since Podman may report
its platform's manifest digest rather than the index's. Any of them counts as
`version`.

Artifacts aren't signed, unlike firmware. `sha256` and a pinned digest only
prove the device got what NervesHub named, so anybody who can make a release,
or send one device a version by hand, can send any artifact. A device that needs more checks it against a key of
its own, as a bootloader that only takes signed images does. See
[containers.md](containers.md#on-the-device).

### What the device does with it

For each artifact in the list, the device:

1. Finds its components of that namespace, vendor and model, and ignores the
   artifact if it has none.
2. Leaves out every component already reporting `version` under `key` (or,
   for a `docker_archive`, `index_digest`, and for an `image_reference`, one
   of `manifest_digests`).
3. Checks each of the rest can take it: that it really is that model, and that
   the device can install the format (a Zigbee node's OTA image type, a
   container's platform). One that can't is reported `failed` with
   `not_applicable`.
4. Installs it on the rest, when and in the order it chooses.

The order is the device's because it knows what NervesHub doesn't: which
components share a bus, which ones sleep, what depends on what. A component's
`firmware` usually goes before its other keys, since a new configuration may
need the new firmware.

NervesHub doesn't ask a device which formats it can install. A device that
gets one it can't reports the components it would have applied to as
`not_applicable`, and the rollout shows them so.

An artifact that is no longer in the list is no longer wanted, and nor is
anything in the list once the device starts updating its own firmware. Either
way, the device stops each component that hasn't started `installing` it, and
reports it as `failed` with `cancelled`. One already installing finishes and
reports as usual: stopping a flash half way is worse than finishing it.

An `update_id` the device already has is the same update, not a new one,
however many times the list is sent: the device carries on where it was,
sends the latest status it has for each component, and uses the new `url` if
its own has expired.

### Retries

The device retries, not NervesHub. It decides how many times and how long to
wait in between, and reports each failure it will try again as `retrying`.
Once it gives up, it reports `failed` and never tries that `update_id` on that
component again. A person can retry it from the web UI, or send it
again if it was sent by hand, which sends the artifact with a new `update_id`.

Wait longer between each try, so a fleet doesn't hammer a download that is
failing for all of it, and don't retry `not_applicable`, which will fail the
same way every time.

A component that fails never counts against its device: the device isn't put
in the penalty box, and its other components carry on.

### `components:update_status`

One message per component, as its update moves on:

```json
{
  "update_id": "6f1c2a9e-3d4b-4f0a-9b1e-7c2d5e8f0a13",
  "serial": "00:12:4b:00:2a:3f:91:c7",
  "status": "installing",
  "progress": 40
}
```

| `status` | Means |
| --- | --- |
| `queued` | Accepted, and waiting for others ahead of it. |
| `waiting` | Can't start until the component can be reached: a sleeping Zigbee node, a container whose daemon is down. Send `detail` to say why. |
| `downloading` | The device is fetching the artifact. `progress` is 0 to 100. |
| `installing` | The component is taking it. `progress` is 0 to 100 where the device can tell. |
| `installed` | The device has done its part. See [When an update is done](#when-an-update-is-done). |
| `retrying` | A try failed and the device will try again. Send `reason` and `attempt`. |
| `failed` | It didn't happen, and the device has given up on this `update_id`. Send `reason`, and `detail` for a person. |

| Field | Required | Notes |
| --- | --- | --- |
| `update_id`, `serial`, `status` | yes | |
| `progress` | no | An integer from 0 to 100. |
| `attempt` | no | Which try this is, from 1. |
| `reason` | with `retrying` and `failed` | One of the reasons below. |
| `detail` | no | At most 255 characters, shown beside the status: "bootloader refused the image", "health check failed after 90 s". |

| `reason` | When |
| --- | --- |
| `not_applicable` | The component isn't the model named, or the device can't install the format or platform. |
| `download_failed` | The artifact couldn't be fetched. |
| `checksum_mismatch` | The file didn't match `sha256`, or a pulled image didn't match its digest. |
| `rejected` | The component refused it: a bootloader that checked the image, a node that turned the OTA down. |
| `install_failed` | Writing or loading it went wrong. |
| `rolled_back` | It installed, then didn't come up, and the device went back. A container that failed its health check. |
| `unreachable` | The component stopped answering and the device gave up. |
| `cancelled` | The artifact left the list, or the device started a firmware update, before the component started installing it. |
| `interrupted` | The device restarted part way, and the update can't carry on. |
| `other` | Anything else. Say what in `detail`. |

A status for an `update_id` NervesHub doesn't know, or for a component of
another model, is ignored. Send progress at most once a second per component;
progress has a bucket of five a second, with a burst of twenty, per device,
and a progress status over it is dropped. Never drop `installed`, `retrying`
or `failed`: wait and send them. They have a bucket of their own, ten a second
with a burst of 1,000, as many components as a device can have, so a device
that sends each once never reaches it.

A device that restarts is sent the list again when it joins. It reports where
each update it hadn't finished stands, and retries one that can't carry on or
reports it `failed` with `interrupted`.

### What a person sees

The device page shows the latest status of each component in place of
Working, within about a second of it arriving:

- `progress` is drawn as a bar while a component is `downloading` or
  `installing`. Without it, the page shows only when that began.
- `detail` is what a `waiting` component says it's waiting for: "Asleep,
  starts when it next wakes". Without one, the page says it starts once the
  device can reach the component.
- `reason`, `attempt` and `detail` say why a try failed.

A component the device has said nothing about shows as Working, as if nothing
had been sent for it. So report `queued` or `waiting` for the ones that won't
start straight away.

A component the device can't reach shows as Missing, whatever its update last
said. When the device itself is offline or asleep, the page says so and shows
what it last reported.

Only the latest status of each update is kept, with when the component got to
it and when its download or install began. The same status sent again, such as
after the device rejoins, keeps both times.

### When an update is done

`installed` is the device's word that it did its part. The component's own
word is its version. Once a component is `installed`, the next snapshot that
lists it decides:

- **It reports the artifact's version under the key:** done.
- **It reports another version:** failed, shown as "installed, then still
  reported 1.4.2".
- **It has never reported the key:** sent, can't confirm. Neither done nor
  failed. The rollout counts it apart from both, and the release dialog
  counts these before the release is made.

So a device must send a snapshot after an install, as it does for any change
of version (wait five seconds, as [`components:snapshot`](#componentssnapshot)
says). A component that isn't listed, or is unreachable, in that snapshot is
decided by the next one that lists it reachable.

A component that reports the artifact's version without any `installed`, for
example because something else installed it, is done. NervesHub reads that
from the version it reports, whatever its update last said.

### `components:request_target_versions`

```json
{}
```

Asks for `components:target_versions` again, with fresh URLs: for a device
that needs an artifact after its `expires_at`, such as a sleeping node that
woke up a day later. NervesHub answers at most one a minute per device and
ignores the rest.
