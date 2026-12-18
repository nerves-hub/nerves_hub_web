# Health Detections

A health detection is something about a device that someone may need to
look at, raised by a detector and kept as one row of `device_health_detections`
from when it starts until it ends. Anomalies and outliers are detections
too (see [anomalies.md](anomalies.md)). This document covers the ones
`NervesHub.HealthDetections` keeps, flapping connections, failing updates,
thresholds and alarms, and how a device's health status is worked out from
all of them.

## Health status

A device's health status is the worst level among its detections that
count (`HealthDetections.Status`). What each kind counts as is the
product's to choose (`products.health_status`, `HealthStatusSettings`):

| Setting | Counts | Default | Can be |
| --- | --- | --- | --- |
| `threshold_warning` | A threshold at its warning level, as soon as it opens | Warning | Warning or Unhealthy |
| `threshold_alert` | A threshold at its alert level, as soon as it rises | Unhealthy | Warning or Unhealthy |
| `flapping` | A flapping connection, once confirmed | Warning | Nothing, Warning or Unhealthy |
| `update_failure` | Failing updates, once confirmed | Warning | Nothing, Warning or Unhealthy |
| `anomaly` | An anomaly, once confirmed | Nothing | Nothing, Warning or Unhealthy |
| `outlier` | An outlier, once confirmed | Nothing | Nothing, Warning or Unhealthy |

An alarm, once confirmed, counts as its name's rule says, in the product's
alarm settings rather than here (see [Alarms](#alarms)). With no rules, as
every product starts, no alarm counts.

An anomaly or an outlier counts only while the product's anomalies are on
(not in preview), and an outlier only while outliers are on too
(`Status.counting/1`). With nothing counting, a device is Healthy if its
last evaluation judged any metric (`metrics_judged`) and Unknown if not. A
device whose first verdict would be Unknown gets no `device_health` row at
all, and a missing row reads as Unknown everywhere.

The row keeps the detections that count as `causes`, the one that has
counted longest first, each with its `id`, `kind`, `key`, the `level` it
counts as, and `since`, when it began to count (a threshold when it opened,
anything else when it was confirmed); a threshold adds its `direction` and
`threshold`, an anomaly its `direction`, an outlier its `family`. An
alarm's `key` is its name.
`status_since` is when the status itself last moved. `status_reasons`
still holds the thresholds the last evaluation found, which the readings
on the Health tab mark.

### When it's worked out

Whatever changes a detection works the status out again in the same
transaction: health evaluation as each report arrives, the flapping
detector, each update's outcome as it's recorded, the anomaly and outlier
detectors (`suspect`, `confirm`, `finish`), a device raising or clearing an
alarm and the minute alarm check, dismissals, and a device moving to
another product. Each locks
the device's health row before it changes or reads its detections
(`Status.lock_all/1`), or, for a device with no row yet, an advisory lock
on its id, so whichever writes last has seen every change before it, and
two can't each hold a lock the other waits for. One query takes every
advisory lock a change needs, in order, and every device whose status
changed is saved in one INSERT (`Status.update/2`), however many devices
the change touched. A device's move takes it
before the device's own row. Anything that locks a product and then a
health row locks the product `FOR NO KEY UPDATE`, which leaves the key
share lock a detection's insert takes on its product free.

A change to a whole product (what counts in it, its alarm rules, its anomalies or outliers
turned on or off, or the hourly peers check ending its outliers because
they're off for the platform) queues `Workers.RefreshHealthStatus`, which
works out again only the devices with a detection open or one counting.

Once the transaction commits, a change is recorded in ClickHouse's health
history, sent to the product's integrations as
`device.health_status_changed` when the status moved, and broadcast to an
open device page, which reloads the badge and the Why list. An update's
outcome is recorded inside transactions this code doesn't own, some of them
nested, so a change made there is announced by a job inserted in the same
transaction (`Status.announce_after_commit/1`, `Workers.AnnounceHealthStatus`
on the `health_status` queue), which runs only once it commits.

### Where it shows

The badge names the detection that drives the status, after a dot
("Warning · Memory over 85%"), the one at the status's level that has
counted longest, and adds "+N" for the others at that level. Hovering it
lists them all with when each began. An alarm is named by the last
dotted part of its name ("SensorTimeout alarm"), and given whole in the
list. It's the same badge in the devices
list, the device peek, and the Details and Health tabs. A row a node on
the earlier release wrote has no `causes`, so the badge names its
threshold reasons instead. Every member who sees the device sees its
causes, including a member who sees only some devices and is shown no
other outlier: an outlier that counts is named "Unlike its peers", which
names no other device, value or group.

The Health tab's Now card lists why under the readings: each detection
that counts, then the open ones that don't (not confirmed yet, or a kind
that doesn't count in the product), then the device's confirmed anomalies
that don't count.

Its History card draws the device's status over the span its charts show,
from `device_health_history`, above its connection and a table of its
detections over the same span (`HealthDetections.Timeline`). A device that
is offline or asleep keeps its last status. The band draws time asleep as
a pale tint of it, and other time offline as a neutral hatch, and hovering
either names the status it kept.
Each stretch of the band names the detections that made it that status,
and hovering one lights their rows. Each row says what the detection did
toward the status (a threshold by level, with when it was Unhealthy; any
other kind while confirmed, if it counts in the product) and where it is
now, with a bar for when it was open: striped while suspected, or for a
threshold, coloured by the level it counted at; a failing updates bar also
marks each failure. An alarm's row names it whole, with what the device
said about it, how often it was raised and the rule it counts by. The table
lists thresholds, flapping connections, failing updates and alarms,
anomalies where they're visible, and outliers where
they're on too, for a member who sees every device. If the history can't
be read, the band is left out and the rest stands.

Any open detection can be dismissed from its row, from the Now card, or
for an anomaly from its callout. All of them open one dialog, which asks
whether it was expected or not a problem, with an optional note, and says
what the device's status becomes. A threshold, a flapping connection,
failing updates or an alarm need `health_detection:dismiss`, an anomaly or
an outlier `anomaly:dismiss`.

Several can be dismissed at once, of one kind or of several, with one
answer and one note kept on each (`HealthDetections.dismiss_all/4`). It
reads each one again through the member's scope, leaves alone any that
ended meanwhile, and dismisses the rest in one transaction: each writes
its own Activity entry as a single dismissal does, and each device's
status is worked out once. Anomalies and outliers among them go through
`Anomalies.open_visible/2` and `Anomalies.dismiss_locked/4`, so they keep
to the product's anomalies mode as one dismissed alone does. The page
checks the member's permission for every kind among them first, and one
kind they may not dismiss refuses them all.

Every product's Health signals page opens on its Overview tab: how many
devices are at each status, with what drives each count; then the five
devices Unhealthy or Warning longest, Unhealthy first, each with what else it has
open; then each kind and metric open, with how many devices it makes
Unhealthy and Warning and how many open ones don't count. Alarms are
listed by name, one row for each name a rule makes count, and one row for
all the names that don't. Each of those rows opens the Detections tab on
its kind, narrowed to its metric or alarm (`detail=`) when it has one;
flapping connections, failing updates and the alarms that don't count
open on the whole kind. A row whose detections that tab doesn't list for
the member has no link. It reads
Postgres alone, through the member's scope, so a member who sees only
some devices sees only theirs. A member who sees every device also gets
the change since yesterday under each count, read from
`device_health_history` in ClickHouse. The sidebar's link to the page
counts the same devices its summary does, Unhealthy and Warning together,
red while any is Unhealthy.

Anomalies and outliers are on the Overview only where the Detections tab
lists them for the member: anomalies where they're visible, and the
outliers the peers detector keeps unless that tab lists the ones it finds
instead. So while the product's anomalies are in preview, a member who
isn't a server admin gets neither, as a row, as a device's other open
detection, or on the History tab. Neither counts toward a status in
preview (`Status.counting/1`), so no count or status badge names them
either.

The History tab, for a member who sees every device where analytics is
on, covers the last 7, 30 or 90 days in the member's time zone. From
`device_health_history`: how many devices were Unhealthy and Warning at
their worst each day and over the period, and the median time from a
device leaving healthy to its being healthy again. A history row's status
holds until the device's next row, so a device that went Warning before the
period counts on each day it stayed so. The table keeps 90 days, so a device whose
status hasn't changed for longer has no row left: one that's Unhealthy or
Warning now counts at that status over the whole period. From `device_health_detections`:
what each detector opened (beside the same length of time before), how
many are still open, ended and dismissed, and how many devices it made
Unhealthy and Warning, by what it counts as in the product now. It has a
card for each kind the Overview lists but alarms. The chart
marks the day a firmware version was first sent out by a deployment
release.

The Detections tab lists every detection the member may see, of every
kind the product has on, in one list (`HealthDetections.DetectionList`,
drawn by `Components.Detections`). Open, it's split by what each does to
its device's health: making devices Unhealthy, making them Warning, not
counting, and not confirmed yet, each showing five until asked for the
rest, from the device's `causes`; or by device (`group=device`), under each
device's status. Ended (`view=ended`), it's every one that ended in the
last 30 days, by the day it ended, saying how it ended and what it did to
health while it was open. Each row has the device, what it is, a strip of
its recent history and its stage, with an X that dismisses it for a
member with the kind's permission, through one dialog for every kind. Filters narrow it by
health, by a metric, alarm name, network or firmware sent (`detail`,
depending on the kind), by the device's firmware and by identifier.

Open and by detection, each row the member may dismiss has a checkbox, as
does each section (every one in it, past Show more) and the header. While
any are selected, a bar floats at the foot of the page with how many,
Select all (up to 500, `DetectionList.selectable/3`, which reads only the
kinds the member may dismiss) and Dismiss, which opens a dialog for all
of them. It names up to five, each with when it can be raised again and
what its device's status becomes; more, it counts them by kind and by how
their devices' statuses change. On a phone, Select beside the filters
shows the checkboxes, and tapping a card selects it until Done. The
selection is cleared whenever the list changes (kind, filters, grouping,
view), and a reload drops any that ended. The kinds' own groupings have
Dismiss all on each card instead: an alarm name's card takes every device
raising it, and a firmware's card the devices it lists, only those of the
last failure picked when one is.

A rail beside the list counts the open ones of each kind, split by what
they do to health. A click picks or unpicks a kind (`kind`, comma
separated), and every kind is listed while none is picked. One kind picked
alone brings its own tools: failing updates group by the firmware they can't take
(`group=firmware`), alarms group by name (`group=alarm`), anomalies show
each one's last day and how far their usual ranges have got, and outliers
put the strips of a group's devices over the list. Where the peers
detector keeps no outliers (anomalies are off for the product,
`Anomalies.judged?/1`), or keeps them in preview for a member who isn't a
server admin (`Anomalies.visible?/2`), outliers list the ones
`Outliers.find/3` finds instead. Those aren't detections, so they're
picked alone: picking them unpicks the other kinds, and picking another
kind unpicks them. A link
to one of the tabs each kind had before opens this tab on that kind. Every
read takes the member's scope.

The Health signals page's Settings tab opens on Health status, where a
member with `product:update` chooses what each kind counts as, beside how
many of each are open now on the devices they see
(`HealthDetections.open_counts/2`). Saving goes through
`HealthDetections.save_health_status/3`, which writes the product's audit
log.

Every signal is switched and tuned in a section of the same tab: Thresholds,
Flapping connections, Failing updates, Anomalies (its switch at the top, see
[anomalies.md](anomalies.md)), Outliers (whether devices are compared with
their peers, and on which metrics) and Alarms. Health status sums up the
alarm rules and links to them, since alarms count by name rather than as
one kind. Thresholds lists its profiles; each other
section's link says whether it's on, or how many metrics it watches. The
product's General settings have none of them.

## Flapping connections

A device is flapping when it keeps dropping its connection and coming back.
It needs analytics, since drops are read from connection history in
ClickHouse (`HealthDetections.available?/0`), and nothing else: it doesn't
follow a product's anomalies mode or `ANOMALIES_ENABLED`.

### What counts as a drop

A drop is a connection that ended for a reason that wasn't planned
(`DisconnectReason.planned_values/0`). Going to sleep, rebooting, a revoked
key, someone asking the device to reconnect and the server shutting down
during a deploy are planned, so they don't count. A connection closed for
stopping its heartbeats, replaced by a new one, or closed with no reason
known does.

`Connections.unplanned_drops/3` reads them in one query per product. It
skips connections established more than a week before the window it's
asked for, to keep ClickHouse to a few partitions, so a drop that ends a
connection that old isn't seen.

### How one opens and ends

`Workers.CheckFlapping` runs every five minutes and queues one job per
product with flapping on and devices. Each check
(`FlappingDetector.check/2`) uses the product's numbers:

| Setting | Default | Range |
| --- | --- | --- |
| `drops` | 3 | 2 to 100 |
| `window_minutes` | 60 | 15, 30, 60, 120 or 360 |
| `confirm_minutes` | 90 | 5 to 1,440 |
| `hold_hours` | 2 | 1 to 48 |

| Stage | When |
| --- | --- |
| Suspected | The device dropped `drops` times within `window_minutes`. |
| Confirmed | `confirm_minutes` after the drop that raised it, the device dropped again within the last window. |
| Ended, recovered | A suspected one that wasn't confirmed when due, or any open one once the device has held one connection for `hold_hours`. An offline device hasn't, so it stays open. |
| Ended, dismissed | Someone with `health_detection:dismiss` said it was expected or not a problem. |
| Ended, switched off | The product's members turned flapping off. |
| Ended, moved | The device moved to another product. |

Dismissing one writes a `flapping_dismissed` entry to the device's
Activity tab, naming who dismissed it. A dismissed one keeps its device
quiet until the device holds one connection for `hold_hours`, when the
detector sets its `cleared_at`, or until flapping is turned off. Only
drops after a device's last detection ended, or after a dismissed one
cleared, count toward a new one, so the burst that raised one can't raise
another.

A check writes in one transaction under a share lock on the product, and
`HealthDetections.save_flapping/3` saves under an update lock, so a check
can't open one in a product whose members have just turned flapping off.
Every change to the settings is written to the product's audit log.

### What a row holds

Flapping rows have `kind` `flapping`, `detector` `flapping` and `key`
`connection`, so `NervesHub.Anomalies` never reads them. The columns the
table shares with anomalies mean:

| Column | For a flapping connection |
| --- | --- |
| `started_at` | The first drop of the burst that raised it. |
| `detected_at` | The drop that raised it. |
| `latest` | How many times the device has dropped since `started_at`. |
| `peak` | The most drops within one window. |
| `last_outside_at` | The last drop. |
| `typical`, `usual_high` | How many times a day the device dropped over the week before it started. |
| `usual_low` | 0. |
| `metadata` | `drops`, the Unix times of its drops over the last day (up to 200), and `interface`, the network the last one was on (`wifi`, `ethernet` or `cellular`). |
| `cleared_at` | For a dismissed one, when its device settled. |

### Where it shows

The product's Health signals page lists them on its Detections tab, under
Flapping connections, each with a strip of when it was suspected and
confirmed over the last day, and narrows them to a network (`detail`). The Settings tab has a Flapping connections section, where
a member with `product:update` changes the numbers or turns flapping off.
Beside the numbers is how many devices they would have suspected and
confirmed over the last week (`HealthDetections.replay_flapping/3`), shown
only to a member who sees every device.

Every read for a person goes through `Visibility.where_visible/2`, so a
member who sees only some devices sees only theirs.

## Failing updates

A device has failing updates when it keeps failing to take the firmware it's
sent. The detector reads only Postgres, so it works with analytics off, and
it's on for every product until its members turn it off
(`products.update_failures`, `UpdateFailureSettings`, saved only through
`HealthDetections.save_update_failures/3`).

### What counts as a failure

Every final outcome of an update passes through `UpdateHistory.record/3`,
which calls `UpdateFailureDetector.record/3` in the same transaction. An
update the device reported as failed, one that timed out (`expired`), and
one it came back from still on other firmware (`abandoned`) are failures.
An `abandoned` one counts as `reverted` while the device's last join said
its firmware had reverted. An update the device declined (`ignored`) or put
off (`rescheduled`) changes nothing. A success ends the open one, unless the
device says its firmware reverted, when it changes nothing either.

A new release keeps counting the same run: the detection is the device's,
not the firmware's, and keeps the last 10 firmware it was sent with how
many times each failed.

### How one opens and ends

| Setting | Default | Range |
| --- | --- | --- |
| `enabled` | true | |
| `confirm_after` | 3 | 2 to 20 |

| Stage | When |
| --- | --- |
| Suspected | The device's first failure since it last took firmware. |
| Confirmed | `confirm_after` failures in a row. A new number applies from the device's next failure. |
| Ended, recovered | The device took firmware. |
| Ended, reset | Nothing is left to take: the device left the deployment group that sent it, or the group's release is the firmware the device runs. An update sent by hand, with no group, never resets. `Workers.CheckUpdateFailures` looks every five minutes. |
| Ended, dismissed | Someone with `health_detection:dismiss` said it was expected or not a problem. |
| Ended, switched off | The product's members turned failing updates off. |
| Ended, moved | The device moved to another product. |

Dismissing one writes an `update_failure_dismissed` entry to the device's
Activity tab. A dismissed one keeps its device quiet while it's sent the
same firmware: a failure to other firmware sets its `cleared_at` and opens
a new one, and a success sets it, so the next failure does. The penalty box
is separate: a deployment group still holds a device back after its
failures, dismissed or not.

Each outcome takes a shared advisory lock on the product's settings before
it reads them, and a save takes it exclusively, so an outcome can't open
one in a product whose members have just turned failing updates off. A
batch of outcomes (`FirmwareUpdates.record_unanswered_outcomes/1`) takes
its products' locks, then its devices' health rows, in order, before
recording any. Every path that records an outcome locks the attempts it
ends or reopens before the health row, so a join on new firmware locks
the device's unanswered attempts first (`FirmwareUpdates.lock_for_outcome/1`).

### What a row holds

Failing updates rows have `kind` `update_failure`, `detector`
`update_failure` and `key` `firmware_update`.

| Column | For failing updates |
| --- | --- |
| `started_at`, `detected_at` | The first failure. |
| `latest` | How many failures in a row. |
| `latest_at`, `last_outside_at` | The last failure. |
| `metadata` | `failures` (the last 50, each `[unix, how]`), `counts` by how, `target` and `source` (`uuid` and `version` of the firmware it was sent and ran), `targets` (the last 10 sent, each with its `failures`), `deployment_id`, and the last failure's `how`, `reason` and, for one that timed out, `progress`. |
| `cleared_at` | For a dismissed one, when its device took firmware or was sent other firmware, or the product's members turned failing updates off. |

The `AddUpdateFailureDetections` migration opened one for each device
failing when it ran, from its update attempts since its failure counter
last went back to zero, the latest within 30 days, and counted the
confirmed ones toward status as Warning. It wrote no health history for
them.

### Where it shows

The Health signals page lists them on its Detections tab, under Failing
updates. Each row has the device, its stage, how the last one ended, and a
strip of its failures over 14 days, with an X that dismisses it for a
member with `health_detection:dismiss`. A select narrows it to the devices failing to
reach one firmware (`detail` in the URL), and By firmware groups them
instead (`group=firmware`, drawn by `Components.FailingUpdates`): a card
for each, with how many attempts to send it
failed since its release and how many devices took it
(`UpdateFailures.release_stats/2`, only for a member who sees every device,
since a deployment group's pages are closed to the others), and chips that
narrow the card to how each device's last failure ended (`last`).

The devices list's Needs attention tab lists a device with a confirmed one
under Failing updates (the `failing` reason); a device in the penalty box
is found by the Updates filter. Its peek leads with it, and says when the
deployment group sends the firmware again while the device is in the
penalty box. The device's Firmware History tab puts a strip under the run
of failures a confirmed one is about
(`UpdateFailures.for_runs/3`): which failure in a row confirmed it and what
it counts as while it's open, with Dismiss, or how it ended and who
dismissed it. The Settings tab has a Failing updates section, where a
member with `product:update` changes the number or turns it off, beside how
many devices it would have suspected and confirmed over the last 30 days
(`UpdateFailures.runs/3`, shown only to a member who sees every device).
Every read for a person goes through `Visibility.where_visible/2`
(`HealthDetections.UpdateFailures`).

## Thresholds

A threshold detection is a device's metric over a threshold of its health
profile. Health evaluation keeps them as it judges each report
(`HealthDetections.ThresholdDetector`), so they're event based, not a
scheduled check: each metric it finds over a threshold has one open, and
the rest have none.

### How one opens and ends

- **Open:** a metric's warning or alert level engages. It's confirmed from
  the start, since it opens on the evaluation's verdict, which has already
  judged the metric over a threshold: from a window of readings, or from the
  report alone for the legacy check.
- **Level:** `warning` or `unhealthy`, moved on the same row as the alert
  level engages and lets go.
- **End:** `recovered` when the metric is back within its warning threshold,
  `offline` when the device reports none of it in its window,
  `switched_off` when the metric leaves the device's health profile, and
  `moved` when the device moves to another product. Each is judged at the
  device's next report, so a device that stops reporting keeps what it has
  open, as it keeps its status.
- **Dismissed:** someone with `health_detection:dismiss` said it was
  expected or not a problem, from the device's Health tab. It stops
  counting at once, and writes a `threshold_dismissed` entry to the
  device's Activity tab. Nothing opens for that metric again until the
  metric is back within its warning threshold, or leaves the profile, when
  the detector sets its `cleared_at`; the next time it crosses opens a new
  one.

An evaluation reads the device's open threshold detections, and writes only
what its verdict changes, in the transaction that saves the verdict. Nearly
every evaluation changes nothing.

The migration that added them opened one for each threshold a device's
stored status named then, started when that status was saved, so a device
that doesn't report again still has them.

### Where the thresholds are set

The Health signals page's Settings tab has a Thresholds section, under
Health status, for a member who sees every device: a profile's thresholds
are judged against every device it applies to. It lists the product's
health profiles, Default first, each with how many devices it applies to,
and edits the one picked as a draft that a member with `product:update`
saves whole. Beside each metric is how many of its thresholds are open now.
The product settings' old Device health address (`/settings/health`) opens
the Thresholds section.

### What a row holds

Threshold rows have `kind` `threshold`, `detector` `threshold` and `key` the
metric's.

| Column | For a threshold |
| --- | --- |
| `direction` | `up` when high is unhealthy, `down` when low is. |
| `level` | `warning` or `unhealthy`, now or when it ended. |
| `stage` | Always `confirmed`. |
| `started_at`, `detected_at`, `confirmed_at` | When it engaged. |
| `latest_at` | When its level or thresholds last changed. |
| `metadata` | `levels`, its level changes as `[unix_seconds, level]`, oldest first (the last 100), and `warning` and `alert`, the metric's thresholds when it last changed. |

It has no usual range, latest reading or peak, so those columns are empty.

## Alarms

Every alarm a device raises (see [alarms.md](alarms.md)) is also kept as a
detection, one for each alarm name on a device
(`HealthDetections.AlarmDetector`). It's event based, like thresholds: a
raise or a clear changes it in the transaction that changes the device's
`device_alarms`, which locks the device's health row first. Alarms don't
need analytics.

### How one opens and ends

Each product has its own numbers (`products.alarms`, `AlarmSettings`):

| Setting | Default | Range |
| --- | --- | --- |
| `confirm_minutes` | 10 | 0 to 1,440 |
| `clear_minutes` | 15 | 1 to 1,440 |

| Stage | When |
| --- | --- |
| Suspected | The alarm was raised. |
| Confirmed | The alarm has stayed raised for `confirm_minutes` since the device raised it (0 confirms it at once), or it has been raised a third time. |
| Ended, recovered | The alarm has stayed clear for `clear_minutes`. A raise before then carries the same detection on. |
| Ended, dismissed | Someone with `health_detection:dismiss` said it was expected or not a problem. |
| Ended, moved | The device moved to another product. |
| Ended, switched off | Its product ignores its name now (see [Ignored alarms](#ignored-alarms)). |

`Workers.CheckAlarms` runs every minute, and confirms or ends the ones that
are due, stamped when they were due rather than when it ran. Times are the
device's own where it gave a believable one, so an alarm raised offline
and reported on reconnect is suspected and confirmed from when it was
raised. A device that's offline keeps its alarms, so their detections stay
open and counting until it's back.

The check also clears a detection whose alarm is still marked raised but is
no longer in `device_alarms`, as of the check, and it ends `clear_minutes`
later like any other. A node on an earlier release, during a rolling deploy,
changes `device_alarms` without telling the detections.

A device holds at most 10 alarm names: those with a detection open,
dismissed and not cleared yet, or made in the last day, other than the
names its product ignores. Each new name opens
one, so a device sending ever new names would otherwise add rows without
end. A raise of a new name past that opens no detection, though the alarm is
still kept in `device_alarms`. The node logs a warning, and the device's
product gets an `alarm_names_limit` notification naming the first alarm it
didn't keep, at most once a minute for a device. One name opens at most 48
episodes a day, one every half hour. After that, a raise carries its latest
episode on, reopening it if it ended recovered, so an alarm that keeps
coming back stays one detection rather than a row each time. A move opens
one for each alarm the device has raised, however many episodes it opened
that day, up to its limit of names, and tells the new product about the rest.
The instance can change both limits (`ALARM_DETECTIONS_MAX_NAMES_PER_DEVICE`
and `ALARM_DETECTIONS_MAX_EPISODES_PER_DAY`, see
[runtime_configuration.md](runtime_configuration.md#alarm-detections)).

Dismissing one ends the detection and doesn't clear the alarm on the device.
It writes an `alarm_dismissed` entry to the device's Activity tab.
The alarm stays quiet on that device: its raises and clears go on the
dismissed row, and nothing new opens until it has stayed clear for
`clear_minutes`, when the check sets its `cleared_at`.

The migration that added them opened one for every alarm raised then, up to
a device's limit of names, started when it was raised, and confirmed if that
was at least 10 minutes before.

### Where it shows

The product's Health signals page lists them on its Detections tab, under
Alarms. One that ended because its name is now ignored reads Ignored. Each
row names the alarm whole, with what the device said about it, how often
it was raised and whether it has cleared, and a strip of when it was
suspected and confirmed over the last day. The note under the list says how many of the
product's rules ignore alarms, built-ins included, linked to its settings,
and the list narrows to one alarm name (`detail`). The open ones can be
grouped by name instead (`group=alarm`, read by
`HealthDetections.AlarmList`, drawn by `Components.AlarmDetections`): a
card for each name, those that count as
Unhealthy once confirmed first, then Warning, then those that don't count,
and within each the name the most devices raise. A card says which rule
decides the name, how many devices raise it, and what it makes them now,
with a link to the rules, then lists those devices with what each said
about it and a strip of each stretch its alarm was raised over the last
day, five of each stage until asked for the rest. A member with
`health_detection:dismiss` dismisses one from its row. Every read goes
through `Visibility.where_visible/2`, so a member who sees only some
devices sees only theirs.

### What it counts as

A product's alarm rules say what a confirmed alarm counts as, by name. A
rule names an alarm exactly, or the start of names when it ends in `*`
(`SoilProbe.*`). An exact rule wins over a prefix, and a longer prefix over
a shorter one. A name no rule matches counts as `default`, Nothing until
the product's members change it. A product has at most 50 rules of its own.

The Health signals page's Settings tab has an Alarms section, where a
member with `product:update` edits the rules, the default and the minutes
as a draft and saves them whole (`HealthDetections.save_alarms/3`), written
to the product's audit log. A member who sees every device also gets the
names raised in the last 30 days, how many devices each rule covers, and
how many devices last week's alarms would have made Warning and Unhealthy
under the saved and the edited rules (`HealthDetections.AlarmStats`, from
Postgres).

### Ignored alarms

A rule can ignore the alarms it matches instead of saying what they count
as. An ignored alarm opens no detection: it never counts toward the
device's health or its 10 names. The device still reports it, so it's
still in `device_alarms`, on the device's Details tab (last, marked
Ignored) and in the devices list's alarm filter.

Every product also has built-in rules, kept in code
(`AlarmSettings.built_in_rules/0`) rather than in `products.alarms`. There's
one, which ignores `NervesHubLink.UpdateInProgress`: NervesHubLink raises
it when a device is updating its firmware, so it says nothing the update
doesn't, and would otherwise take one of each updating device's names. A
product's own rule for the same name takes its place, and one that does
just what the built-in does is dropped as it's saved. Built-ins don't count
toward the 50 rules, and the Settings tab lists them after the product's
own, marked Built in, with no way to remove them.

A rule stores ignoring as `ignore: true`, with `counts_as` Nothing, rather
than as a fourth value of `counts_as`. A node on an earlier release, during
a rolling deploy, loads the rule as Nothing and opens detections for it,
where an unknown `counts_as` would fail to load the product at all.

Saving rules that ignore a name ends its open detections as switched off,
and clears its dismissed ones, in the save's transaction, and the devices'
status is worked out again. A raise or clear of an ignored name that still
has a detection open does the same, and so does the minute check, for one
opened before the save or by a node on an earlier release. Saving rules
that stop ignoring a name queues `Workers.OpenAlarmDetections`, which opens
a detection for each device with the name raised and none open, from when
it was raised, up to the device's limit of names.

The Settings tab gives the count of devices with an ignored rule's names
raised now, from `device_alarms`, in place of the 30 days of detections a
rule that keeps them shows. A rule the draft starts ignoring says how many
open detections saving it ends.

### What a row holds

Alarm rows have `kind` `alarm`, `detector` `alarm` and `key` the alarm's
name.

| Column | For an alarm |
| --- | --- |
| `started_at`, `detected_at` | The first raise. |
| `confirmed_at` | When it was confirmed. |
| `latest` | How many times the alarm was raised since `started_at`. |
| `last_outside_at` | The latest raise. |
| `latest_at` | The latest raise or clear. |
| `metadata` | `raised`, whether the alarm is raised now; `description`, what the device last said about it; and `edges`, its raises and clears as `[unix_seconds, "raised" or "cleared"]`, oldest first (the last 200). |
| `cleared_at` | For a dismissed one, when the alarm settled. |

Its `direction` is always `up`, and it has no usual range or peak.
