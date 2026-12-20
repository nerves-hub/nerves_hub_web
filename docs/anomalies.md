# Anomalies

An anomaly is one of a device's metrics leaving the range it usually reads. The
basic detector judges it against the device's own history; the peers detector
keeps a device whose metric sits far from those of the devices like it
(Outliers, `NervesHub.Insights.Outliers`) as an anomaly of its own kind. Neither
is a health status: a device can be healthy and still have memory climbing well
above where it usually sits.

The code is `NervesHub.Anomalies` (the records and who sees them),
`NervesHub.Anomalies.BasicDetector` and `NervesHub.Anomalies.PeersDetector`
(the two detectors that ship here).

## Records and their lifecycle

Each anomaly is one row of `device_health_detections`: one device, one metric,
one episode. A device has at most one open anomaly per metric and detector,
which a partial unique index keeps.

The table is to keep other kinds of detection too, so each row has a `kind`: an
`anomaly`, or an `outlier` for the peers detector's. Every read and write in
`NervesHub.Anomalies` is limited to those two (`Anomaly.kinds/0`), and so are
the devices list's reasons, so a detection of a kind this release doesn't know
is never shown as an anomaly, ended with one, or given to a detector. Flapping
connections are kept in the same table by `NervesHub.HealthDetections`; see
[health_detections.md](health_detections.md).

Until December 2026 the table was `device_anomalies`. The migration that
renamed it left a view by that name, of the anomalies and outliers only, for
nodes still on the previous release, and a trigger that made a peers episode
they raised through it an outlier. `DropDeviceAnomaliesView` dropped both.

An anomaly is **suspected** when the detector first sees it, and **confirmed**
once it has held long enough: 12 hours for the basic detector, a day for the
peers detector, and whenever its own rules say for a detector in another
application. It keeps a copy of the range it left (`usual_low`,
`typical`, `usual_high`), so how far it is from usual reads the same however the
device's range moves afterwards.

It ends in one of six ways (`end_reason`):

| Reason | When |
| --- | --- |
| `recovered` | The metric came back inside its usual range for an hour. |
| `reset` | The device moved to other firmware. It's judged again once the new firmware has a day of readings. |
| `offline` | The device stopped reporting for two hours. |
| `dismissed` | A person said what it was (below). |
| `switched_off` | Its product was switched off, from on or from preview. Nothing judges a product that's off, so it would otherwise stay open. |
| `moved` | The device moved to another product, which judges it afresh from its own readings. The Activity entry stays with the organization it was raised in. |

A member with `anomaly:dismiss` dismisses an open anomaly of any detector but
the peers detector from the device's Health tab, its peek in the devices list
or the Detections tab of the product's Health signals page, as either:

- **Expected change:** it changed on purpose.
- **Not a problem:** nothing was wrong. It counts as a false alarm.

Either way the metric's usual range is learned again from readings after the
dismissal, so it isn't raised again for the level it reached, and they can leave
a note of up to 280 characters.

Once an anomaly has ended some other way, a member with `anomaly:feedback` can
say once from the Health signals page whether it was **useful** or **not useful**
(`rating`, with `rated_by_id` and `rated_at`). The peers detector's can't be
rated, nor can a dismissed one, whose dismissal already says what it was. The
rating has columns of its own rather than more values of `feedback`, because a
node still on the previous release loads `feedback` as an `Ecto.Enum` and fails
on a value it doesn't know. `/status/anomalies` counts both kinds of answer for
each detector.

While the product is on, every stage, ending, dismissal and rating of any
detector but the peers detector is written to the device's Activity. In any
mode, each but a rating is announced on the device's topic as
`anomalies:updated` so an open Health tab reloads. The peers detector's
anomalies do neither, but a person can dismiss one from the device's Health
tab, which writes an Activity
entry (`outlier_dismissed`) while the product is on. A dismissed outlier
relearns nothing. Instead the peers detector raises nothing new for that
device and metric until a check doesn't find it while the device is
reporting, when it's back with its peers, or finds it on other firmware
than it was dismissed on, when its peers are other devices. Either way the
dismissal is cleared (`cleared_at`). Switching outliers or the product's
anomalies off clears every dismissal too, since nothing checks them while
they're off. Dismissing one needs `anomaly:dismiss` and a member who sees
every device, since its peers are drawn from all of them.

## Who sees them

A product's anomaly setting (`products.anomalies`) is one of three modes:

| Mode | Devices judged | Who sees what's raised |
| --- | --- | --- |
| `off` (the default) | No | Nobody. |
| `preview` | Yes | Server admins on the device's Health tab and the product's Health signals page, and any `server_role` at `/status/anomalies`. No Activity entries are written. |
| `on` | Yes | The product's members. |

A server admin puts a product into preview, or takes it out, at
`/status/anomalies`, which any `server_role` can read. Turning anomalies on, or off
again, is the product's own call, from the switch at the top of the Anomalies
section of its Health signals page's Settings tab (`product:update`). The switch
is saved with the metrics watched, and asks first either way. It's hidden while
the product is in preview, and a server admin can't change a product that's on.

What preview raised isn't hidden afterwards. Taking a product out of preview
ends its open anomalies, and once its members turn it on, the Health tab's
detections table lists those within the span its charts cover, with how a
server admin dismissed any. They have no Activity entries.

An instance can have anomalies off altogether, with `ANOMALIES_ENABLED=false`
(`Anomalies.enabled?/0`). Then no product's devices are judged and nobody sees
an anomaly, whatever the product's mode. The Anomalies section is gone from
the Health signals page's Settings tab and `/status/anomalies` can't put a
product in preview. Each
product keeps its mode and its anomalies, so turning anomalies on again carries
on from there. Which detectors raise them is a separate setting: see "Where it
raises them" below.

Switching a product off ends its open anomalies as `switched_off`, with an
Activity entry for each if it was on. Once it's off, a detector can't raise
another there (`suspect/2` returns `{:error, :off}`), even from a check that
began before the switch.

Every read for a person goes through `Devices.Visibility.where_visible/2`, so a
member limited to tagged devices sees only those devices' anomalies, and none of
the peers detector's: a device's peers are drawn from every device, including
those the member can't see.

## In the devices list

Where a product's anomalies are visible, open anomalies are reasons a device
needs attention, beside the problems (unhealthy, failing updates):
**Anomaly** for those of the device's own detectors and **Outliers** for the
peers detector's, which can be narrowed to a family of metrics the product
compares. They
share one row of reasons with the problems. The Needs attention
tab, its **All** reason and the product sidebar's Devices line all count every
device the tab lists, suspected anomalies included. With no reason picked it
shows two sections, Problems then Unusual, and the Unusual section lists the
devices whose anomalies are only suspected last, under "Not confirmed yet".

A device's peek shows its anomaly, with the Health tab's two dismissals but no
note, or how it's an outlier, and lists any problem the device also has and its
other open anomalies under "Also needs attention for".

## The Health signals page

Anomalies are listed on a product's Health signals page
(`/org/:org_name/:product_name/health`,
`NervesHubWeb.Live.Product.HealthSignals`), whose sidebar link counts the
devices that aren't healthy, whatever made them so. The old
`/anomalies` address redirects to its Detections tab with Anomalies picked.
The tab lists every detection the member may see in one list (see
[health_detections.md](health_detections.md)); a rail beside it picks
Anomalies, where they're visible, and Outliers, where they're shown, alone
or with other kinds. It
reads through the person's scope like every other read, so a member limited
to tagged devices sees only theirs, and leaves out a deleted device's.

- **Anomalies:** open, split by what each does to health (the suspected
  last), each with what the metric reads now against its usual range, when it
  started and its last day. The last day is read from ClickHouse in a task
  and shows a dash when there is nothing to draw, or when analytics is off or
  doesn't answer. Ended, by the day each ended, with how it ended and the
  dismissal or rating it got, or the Useful and Not useful buttons.
- **Outliers:** the strips of one group's devices for each metric, over the
  peers detector's episodes. Where the product's anomalies are off, the
  peers detector keeps none, so the list is the devices `Outliers.find/3`
  finds unlike the others in the group instead, each with a line of its
  furthest metric.

The list filters by metric, firmware version and device, and with
Anomalies picked its footnote names the devices updated in the last day,
which aren't judged until their new firmware has a day of readings. A note
over the list says how far the usual ranges have got with the metrics
watched now (`Anomalies.ranges_status/2`, read from Postgres): not worked
out yet, being worked out again after a save, or when they were last
updated. It counts the basic detector where it raises anomalies in the product,
and any other detector that recorded ranges for the product in the last day.
The page, the product included, reloads every minute.

## The metrics a product watches

Each product watches up to seven metrics (`Anomalies.metrics/1`), kept in order
on the product as `anomaly_metrics`. Each one goes one way: a rise is the
problem, or a fall. Each also has two numbers in the metric's own unit:

- **Minimum change**: the least a mean has to be past the edge of a device's
  usual range to count, so a narrow range doesn't make a small move look like a
  change.
- **Resolution**: the step the metric moves in, and the narrowest a usual range
  is taken to be, so a flat range still has a width.

A product that never chose its own list stores none and watches the defaults
(`Anomalies.default_metrics/0`), so a later change to them reaches it:

| Metric | Goes | Resolution | Minimum change |
| --- | --- | --- | --- |
| CPU (`cpu_usage_percent`) | up | 1 point | 5 points |
| Load average, 5 min (`load_5min`) | up | 0.1 | 0.5 |
| Load average, 15 min (`load_15min`) | up | 0.1 | 0.5 |
| Memory used (`mem_used_mb`) | up | 25 MB | 50 MB |
| Disk used (`disk_used_percentage`) | up | 1 point | 2 points |

Temperature isn't among them: it follows the weather. Nor is the 1 minute load
average, which a product can add.

`Anomalies.save_metrics/3` saves a product's list whole, in one transaction:

1. It stores the list, or nothing if it's the defaults, and moves the product's
   `anomaly_metrics_version` on.
2. It ends every open anomaly, from any detector but the peers one, of a metric
   that was removed or now goes the other way, as `switched_off`, with Activity
   entries if the product is on. One whose minimum change moved stays open: an
   open anomaly is judged against the range it kept.
3. It queues the basic detector's ranges for the new version (below), where
   analytics is on and the basic detector raises anomalies in the product.
4. It writes an entry to the product's audit log naming the old list and the
   new.

A list the same as the one watched now, in the same order, changes nothing.

A caller that began from a version of the list passes it (`version:`), and a
save over a list that has moved on since is refused as `{:error, :stale}`
rather than undoing someone else's.

Every detector judges a product only against ranges it worked out with the
product's current version, so nothing is raised under a list that has been
saved over, and nothing under the new one until its ranges are ready. A check
that began before a save can still come back after it, so `suspect/2` refuses a
metric the product no longer watches that way (`{:error, :not_watched}`), and
nothing the save ended opens again. Each detector records the version it last
worked ranges out with in `anomaly_range_runs` (`Anomalies.record_ranges/3`),
so a page can say when a save has taken effect.

### The Settings tab

The Health signals page's Settings tab (`NervesHubWeb.Components.AnomalySettings`)
lists the metrics with which way each is watched and its minimum change. A
member with `anomaly:configure` edits it as a draft, and so does a server
admin while the product is in preview. Saving opens a dialog that says what
each change does, including how many open anomalies it ends
(`Anomalies.open_counts/2`), then saves the whole list with the version the
draft began from. Anyone else who sees the page reads it. A role limited to
tagged devices can't hold `anomaly:configure`, since a save acts on every
device.

The tab gives the basic detector's timings (how much history a range is
learned from, how soon new ranges are ready after a save, and how long before
an anomaly is suspected and confirmed) only where it raises anomalies in the
product (`BasicDetector.raises_in?/1`).
Elsewhere a detector in another application raises them, with timings of its
own that the page doesn't know, so the tab says how anomalies are judged
without numbers.

Two things are read from ClickHouse's `device_metrics` in tasks
(`Anomalies.MetricStats`), and only for a member who sees every device, since
they're drawn from all of them:

- Beside each metric, how wide each device's usual range of it was last week:
  the median, over devices with a day of readings, of the spread between the
  10th and 90th percentile of its 15-minute means. A minimum change wider than
  the widest device's range is marked, since only a move far past any device's
  range would alert. A metric that held still on every device says so instead,
  since there's no width to size the minimum change against.
- Adding a metric picks from the names the product's devices reported in the
  last 7 days, with how many devices sent each, and checks the one picked
  before it can be added. A metric that only went up on nearly every device
  is a running total, and one that drops to about zero once a day is a daily
  count; neither has a usual range to leave, so neither can be added. One that
  moves both ways, or holds steady, can, with a minimum change suggested from
  last week's ranges and a resolution from the smallest step its readings
  moved in. The resolution is never more than the minimum change, so that
  step is kept beside it (`step`), and raising the minimum change later gives
  the resolution back.

Where a metric is watched for a fall, the device's Health tab, its
detections table and the Detections tab's ended list say it fell, rather than climbed.

## The basic detector

The basic detector judges the metrics each product watches, each its own way.

### Usual ranges, twice a day

`Workers.ComputeAnomalyBands` runs at 03:00 and 15:00 UTC, one job per product
that isn't off, and once for a product as it's switched on or put into preview,
so its devices are checked from the next quarter-hour. Saving a product's
metrics queues a job of its own, with the product's new version, so a save
while a refresh is running still gets a run. Each job skips a product the basic
detector can't raise anomalies in (see "Where it raises them"), and a save's job
skips a product saved again since, whose newer save queued its own. Each job
works out its product's ranges with the product's current metrics in one
`INSERT … SELECT` into ClickHouse's `anomaly_bands`, so no readings pass
through Elixir.

Each range is stamped with the version of the product's metrics it was worked
out with (`metrics_version`). The version is part of the table's sort key, so a
refresh that began before a save and wrote its rows after it never replaces the
new version's rows when ClickHouse merges them.

A range is the 10th to 90th percentile of a device's 15-minute means of a metric
over the last 7 days (with the median as `typical`), counting only:

- readings on the firmware the device runs now;
- readings after its last gap of more than two hours, so a device that was off,
  or came back changed, learns its range again;
- readings after the latest dismissal of that metric on that device;
- readings under 10^15, which no metric reaches.

A device needs a day of means (96) for a range.

### Checks, every 15 minutes

`Workers.CheckAnomalies` runs at 5, 20, 35 and 50 minutes past the hour, after the
analytics buffer has written the quarter that just ended. It reads the last two
hours of 15-minute means for the devices past their range and those with an
open anomaly. It reads only ranges of the product's current version.

Below, "past" a range is above its top for a metric that rises, and below its
bottom for one that falls. A metric is suspected when:

- 3 reported means in a row (K) are each past the range by at least one
  range-width (U), and by at least M times the metric's minimum change;
- they're on the firmware the range was learned on;
- the newest mean is still past the range.

The width is never less than the metric's resolution, so a flat range still has
some. The anomaly starts at the first of the means past the range, and its peak
is the furthest past the range it has been.

An open anomaly is checked against the range it kept and the way it went, even
once its product no longer watches the metric that way: saving the list ends
those. It recovers after 4 reported means in a row back inside, resets on other
firmware, goes offline after two hours with no reading, and is confirmed 12
hours after it started.

It recovers at the edge of its range, not part of the way back to where it was
raised. Replaying two months of the same fleets in December 2026, recovering a
quarter of the way back ended the anomalies that sat on a narrow range's edge
for days. But it also ended 2 of the 14 known changes it caught while they were
still there, and on one fleet raised 2.5 times as many anomalies.

Both jobs run on the `anomalies` Oban queue, one at a time. A check is unique
per product, and a ranges job per product and version of its metrics.
A ClickHouse error cancels the run rather than retrying: the next one covers it.
With analytics off, nothing is judged.

### Where it raises them

The basic detector raises anomalies in every product that isn't off, unless
the instance sets `ANOMALIES_BASIC_DETECTOR=false` (`BasicDetector.raises_in?/1`).
An instance that runs another detector (below) turns the basic one off and
leaves anomalies on (`ANOMALIES_ENABLED`), so products' members see only the
other detector's. With anomalies off for the instance, no product is judged, so
it neither raises anomalies nor checks the ones it has open.

With anomalies on, whatever `ANOMALIES_BASIC_DETECTOR` is set to, the basic
detector keeps checking the anomalies it already has open until they end, or
they'd stay open with nothing to end them. Where it can't raise, it works out no
ranges, and a product with none of its anomalies open costs no ClickHouse query.

So a product that's on when the basic detector is turned off keeps its open
basic anomalies until they end. Its members saw them raised, so they keep
seeing them, and the Activity entries for how they end, rather than have them
vanish partway.

With the basic detector on beside another, a device can have two anomalies open
for the same metric, one from each detector.

### Where the constants came from

Before the detector was written, its rules were replayed over the stored
15-minute means of three fleets (A, B and C here), refreshing the ranges as the
jobs do, and scored against 15 known changes in their devices' behaviour.

Alerts per device per week, the known changes caught, and how long after a
change began it was caught:

| K | U | M | A | B | C | Caught | Median | 90th percentile |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 2 | 1 | 1 | 0.128 | 0.133 | 0.046 | 14 of 15 | 0.50 h | 2.0 h |
| 2 | 1.5 | 1 | 0.107 | 0.112 | 0.046 | 14 of 15 | 0.50 h | 6.0 h |
| **3** | **1** | **1** | **0.066** | **0.046** | **0.016** | **14 of 15** | **0.75 h** | **2.5 h** |
| 4 | 1 | 1 | 0.049 | 0.032 | 0.007 | 14 of 15 | 1.00 h | 2.8 h |

K = 3 catches as many changes as K = 2 with about half the alerts, a quarter of
an hour later. A range from the 5th to 95th percentile caught 13 of 15.

The change it always misses is a second rise of a load average on a device whose
7-day range already took in the first. None of the detectors here forecasts a
device's readings, which is what catching it would take. One could run in another
application in the cluster, writing through the same functions as the basic
detector.

Each anomaly names its detector and version (`detector`, `detector_version`).
The version goes up with any change to the rules, so how often each version's
anomalies were dismissed can be compared at `/status/anomalies`.

## Detectors in other applications

Another application in the cluster can run a detector of its own and write
through the same functions as the basic one, over `:erpc`. Each takes and
returns plain data (maps, lists, atoms, numbers, strings and `DateTime`s), so a
node without NervesHub's modules can use it. Their docs say so, and
`NervesHub.AnomaliesTest` ("called over :erpc") pins what they take and return.

| Function | What it's for |
| --- | --- |
| `judged_product_ids/0` | The IDs of the products to judge: every one that isn't off, or none where the instance has anomalies off. |
| `judged_products/0` | The same products, each with the metrics it watches (key, direction, resolution, minimum change) and their version. |
| `record_ranges/3` | Record that the detector worked out a product's ranges with a version of its metrics. Never moves back to an older version. |
| `open_for_product/2` | A product's open anomalies from one detector, to judge. |
| `dismissed_since/2` | What people dismissed in a product, to learn ranges again from after it. |
| `suspect/2` | Raise a suspected anomaly. `{:error, :already_open}` if that detector has one open for the device and metric, `{:error, :off}` if the product is off or the instance has anomalies off, `{:error, :not_watched}` if the product doesn't watch the metric that way. |
| `suspect_all/2` | Raise many suspected anomalies in a product, in one transaction with one insert per 1,000. A list of what `suspect/2` would return for each, in the order given. |
| `record_check/2` | Record what a check saw of an open anomaly. |
| `record_checks/1` | Record what a check saw of many open anomalies, in one read and one write per 1,000. A map of each ID to what `record_check/2` would return. |
| `confirm/2` | Confirm an open anomaly. `{:error, :not_suspected}` if it's already confirmed. |
| `confirm_all/1` | Confirm many open anomalies, in one transaction with one write per 1,000. A map of each ID to what `confirm/2` would return. |
| `finish/3` | End an open anomaly as `recovered`, `reset`, `offline` or `switched_off`. |
| `finish_all/1` | End many open anomalies, in one transaction with one write per 1,000. A map of each ID to what `finish/3` would return. |

An anomaly that has ended, or a device not in the product, is
`{:error, :not_found}`. Only a changeset, for attributes a write refuses, comes
back as a struct.

A detector elsewhere in the cluster:

- names itself in `detector` and `detector_version`, so its anomalies are told
  apart from the basic detector's and counted on their own at
  `/status/anomalies`;
- has at most one anomaly open per device and metric, beside any the basic
  detector has open, and ending one leaves the other;
- calls `confirm/2` when its own rules confirm an anomaly, which needn't be
  when the basic detector would;
- judges only the products `judged_product_ids/0` returns. `suspect/2` refuses a
  product that's off, and switching a product off, or moving a device out of
  it, ends every detector's anomalies there;
- judges each product's metrics as `judged_products/0` gives them, each its own
  way, and only against ranges it worked out with the product's current
  `metrics_version`. When the version moves on, it works its ranges out again
  and says so with `record_ranges/3`. Saving a list ends every detector's open
  anomalies of a metric no longer watched that way, and `suspect/2` refuses
  one afterwards, even from a check that began before the save.

Changing one of these functions' names, arguments or what they return breaks
that application.

## The peers detector

The peers detector (detector `peers`) keeps what Outliers finds as anomalies, so
the devices list can count and filter them as it does every other reason a device
needs attention. A device's peers are the devices on the same firmware build with
the same amount of memory, compared hour by hour over the last day; how far is
too far is `NervesHub.Insights.Outliers`' rule. An hour counts when the device
is 4 spreads or more from its group's median, the way the metric is flagged
(higher, lower or either), and by at least the metric's minimum difference.
It's an outlier when at least half of its hours count, in a group of at least
10.

`Workers.CheckPeers` runs `Outliers.find/3` once an hour for each product that
isn't off, at minute 10 so the hour that just ended has been written out, and
turns what it finds into anomalies:

- A device and metric found with nothing open is suspected, unless the device
  has sent no reading in two hours.
- Found again a day later, it's confirmed.
- Found on other firmware than the anomaly's, it ends `reset`, and a new one is
  raised in its new group.
- No longer found, it ends `reset` when its readings are on other firmware, and
  `recovered` otherwise. One still 4 spreads out but under a minimum raised
  since it was last found (each episode keeps the setting it was last found
  by, in `metadata["setting"]`) ends `switched_off` instead: the device
  didn't go back to its peers, the setting moved.
- Found or not, it ends `offline` once the device has sent no reading in two
  hours: `find/3` looks back a day, so it goes on finding a device for hours
  after it stops.

Its range is its group's: `typical` is the group's median, and `usual_low` to
`usual_high` is how far from it a device can sit before it counts as far out.
`latest` is the device's median over the day, and `direction` says whether it's
above (`up`) or below (`down`) its peers. It judges only the metrics the
product compares (`Outliers.metrics/1`), each the way its settings say
(`Outliers.settings/1`), and never a device's size (memory size, disk size,
free disk).

A product compares `cpu_usage_percent`, `mem_used_percent`, `load_5min` and
`disk_used_percentage` until its members list their own, in the Outliers
section of the Health signals page's Settings tab, at most ten metrics, each
on its own. Each metric is flagged higher than its peers, lower, or either,
and by at least a minimum difference in its own unit (points for a
percentage). The built-in metrics start with a minimum (10 points for CPU,
memory and disk, 100 MB of memory, 0.5 of load, 15 °C of temperature, disk
and temperature only higher), and a metric a device names itself with none,
either way. These are starting guesses, to be checked against production
readings. `products.outlier_metrics` holds the names, empty meaning the
defaults, and `products.outlier_metric_settings` how each is judged: a node
on an earlier release writes only the names, so a name with no settings is
judged by its metric's defaults (`Outliers.default_setting/1`). A product
saved with more than ten, from when a family counted as one, still compares
them all, but can't save until it's down to ten.

A metric is checked against last week's readings (`Outliers.last_week/3`)
before it can be added, and one no group of ten reported can't be. The check
reads, for each device that stood out, the largest minimum that would still
flag it each way, so a row whose direction or minimum changes says what it
would have flagged without reading again (`Outliers.flagged_last_week/2`).
Saving (`Anomalies.save_outliers/3`, `product:update`, refused as `:stale`
if `products.outlier_metrics_version` moved on since the draft began) ends
at once, as `switched_off`, the open peers anomalies that can't be found any
more: those of a metric no longer compared, and those the other way from a
metric now flagged one way only. It clears their dismissals, and writes the
product's audit log. A raised minimum is left to the next hourly run, since
only readings can say who falls under it. Each hourly run ends any still open
on a metric or direction no longer compared the same way before it judges
(`Anomalies.end_peers_not_compared/1`), so one a save raced doesn't end as
recovered.

It follows the product's anomaly mode like the basic detector, rather than the
Outliers section of Insights, which shows outliers whatever the mode. It also
needs outliers on for the product and the platform (`Outliers.enabled?/1`).
Turning them off for the product, from the same section, asks first and ends
its open peers anomalies `switched_off` at once; with them off for the platform, the
next hourly run does, while the instance has anomalies on. None is raised while
they're off, and the devices list stops showing them at once.

It writes no Activity entry, at any stage or when its anomalies end because
the product's anomalies were switched off, outliers were switched off for the
product or the platform, or the device moved.
