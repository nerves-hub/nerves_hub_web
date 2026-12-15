# Health Detections

A health detection is something about a device that someone may need to
look at, raised by a detector and kept as one row of `device_health_detections`
from when it starts until it ends. Anomalies and outliers are detections
already (see [anomalies.md](anomalies.md)). This document covers the ones
`NervesHub.HealthDetections` keeps, which so far is one kind: flapping
connections.

Detections count toward nothing yet. A device's health status is still
worked out from its health profile's thresholds by
`NervesHub.Devices.HealthEvaluation`.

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

The product's Health signals page has a Flapping connections tab: the open
ones, confirmed then suspected, with their drops over the last day on a
strip, and the ones that ended in the last day; or every one that ended in
the last 30 days. The Settings tab has a Flapping connections section, where
a member with `product:update` changes the numbers or turns flapping off.
Beside the numbers is how many devices they would have suspected and
confirmed over the last week (`HealthDetections.replay_flapping/3`), shown
only to a member who sees every device.

Every read for a person goes through `Visibility.where_visible/2`, so a
member who sees only some devices sees only theirs.
