# Anomalies

An anomaly is one of a device's metrics leaving the range it usually reads. It
is judged against the device's own history, not its peers (that's Outliers,
`NervesHub.Insights.Outliers`), and it isn't a health status: a device can be
healthy and still have memory climbing well above where it usually sits.

The code is `NervesHub.Anomalies` (the records and who sees them) and
`NervesHub.Anomalies.BasicDetector` (the detector that ships here).

## Records and their lifecycle

Each anomaly is one row of `device_anomalies`: one device, one metric, one
episode. A device has at most one open anomaly per metric and detector, which a
partial unique index keeps.

An anomaly is **suspected** when the detector first sees it, and **confirmed**
once it has held for 12 hours. It keeps a copy of the range it left (`usual_low`,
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

A member with `anomaly:dismiss` dismisses an open anomaly from the device's
Health tab, as either:

- **Expected change:** it changed on purpose.
- **Not a problem:** nothing was wrong. It counts as a false alarm.

Either way the metric's usual range is learned again from readings after the
dismissal, so it isn't raised again for the level it reached, and they can leave
a note of up to 280 characters.

While the product is on, every stage, ending and dismissal is written to the
device's Activity. In any mode, each is announced on the device's topic as
`anomalies:updated` so an open Health tab reloads.

## Who sees them

A product's anomaly setting (`products.anomalies`) is one of three modes:

| Mode | Devices judged | Who sees what's raised |
| --- | --- | --- |
| `off` (the default) | No | Nobody. |
| `preview` | Yes | Server admins on the device's Health tab, and any `server_role` at `/status/anomalies`. No Activity entries are written. |
| `on` | Yes | The product's members. |

A server admin puts a product into preview, or takes it out, at
`/status/anomalies`, which any `server_role` can read. Turning anomalies on, or off
again, is the product's own call, from the Anomalies card on its General settings
(`product:update`). The card is hidden while the product is in preview, and a
server admin can't change a product that's on.

What preview raised isn't hidden afterwards. Taking a product out of preview
ends its open anomalies, and once its members turn it on, the Health tab's
Anomalies lane shows those within the span its charts cover, with any note a
server admin left when dismissing one. They have no Activity entries.

Switching a product off ends its open anomalies as `switched_off`, with an
Activity entry for each if it was on. Once it's off, a detector can't raise
another there (`suspect/2` returns `{:error, :off}`), even from a check that
began before the switch.

Every read for a person goes through `Devices.Visibility.where_visible/2`, so a
member limited to tagged devices sees only those devices' anomalies.

## The basic detector

The basic detector judges memory used (`mem_used_mb`), CPU, the three load
averages and disk used, upwards only. Temperature is left out: it follows the
weather.

### Usual ranges, twice a day

`Workers.ComputeAnomalyBands` runs at 03:00 and 15:00 UTC, one job per product
that isn't off, and once for a product as it's switched on or put into preview,
so its devices are checked from the next quarter-hour. Each job skips a product
the basic detector can't raise anomalies in (see "Where it raises them"). Each job works out its
product's ranges in one `INSERT … SELECT` into ClickHouse's `anomaly_bands`, so
no readings pass through Elixir.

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
hours of 15-minute means for the devices above their range and those with an
open anomaly.

A metric is suspected when:

- 3 reported means in a row (K) are each above the top of the range by at least
  one range-width (U), and by at least the metric's minimum step (M times the
  step);
- they're on the firmware the range was learned on;
- the newest mean is still above the range.

The width is never less than the metric's resolution, so a flat range still has
some. The anomaly starts at the first of the means above the range.

| Metric | Resolution | Minimum step |
| --- | --- | --- |
| CPU | 1 point | 5 points |
| Load average | 0.1 | 0.5 |
| Memory used | 25 MB | 50 MB |
| Disk used | 1 point | 2 points |

An open anomaly is checked against the range it kept. It recovers after 4
reported means in a row back inside, resets on other firmware, goes offline
after two hours with no reading, and is confirmed 12 hours after it started.

Both jobs run on the `anomalies` Oban queue, one at a time, unique per product.
A ClickHouse error cancels the run rather than retrying: the next one covers it.
With analytics off, nothing is judged.

### Where it raises them

An instance sets where the basic detector raises anomalies with
`ANOMALIES_BASIC_DETECTOR` (`BasicDetector.raises_in?/1`):

| Value | The basic detector raises anomalies in |
| --- | --- |
| `on` (the default) | every product that isn't off |
| `preview` | products in preview only |
| `off` | no product |

`preview` is for an instance that runs another detector (below): the basic one
stays as a baseline that only server admins see.

Whatever the setting, the basic detector keeps checking the anomalies it already
has open until they end, or they'd stay open with nothing to end them. Where it
can't raise, it works out no ranges, and a product with none of its anomalies
open costs no ClickHouse query.

So a product that's on when the setting changes to `preview` or `off` keeps its
open basic anomalies until they end. Its members saw them raised, so they keep
seeing them, and the Activity entries for how they end, rather than have them
vanish partway. None come from preview, as a product leaves preview only by being
switched off, which ends its open anomalies.

With `preview`, a device in a preview product can have two anomalies open for
the same metric, one from each detector. Only server admins see them.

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
| `judged_product_ids/0` | The IDs of the products to judge: every one that isn't off. |
| `open_for_product/2` | A product's open anomalies from one detector, to judge. |
| `dismissed_since/2` | What people dismissed in a product, to learn ranges again from after it. |
| `suspect/2` | Raise a suspected anomaly. `{:error, :already_open}` if that detector has one open for the device and metric, `{:error, :off}` if the product is off. |
| `record_check/2` | Record what a check saw of an open anomaly. |
| `confirm/2` | Confirm an open anomaly. `{:error, :not_suspected}` if it's already confirmed. |
| `finish/3` | End an open anomaly as `recovered`, `reset` or `offline`. |

An anomaly that has ended, or a device not in the product, is
`{:error, :not_found}`. Only a changeset, for attributes a write refuses, comes
back as a struct.

A detector elsewhere in the cluster:

- names itself in `detector` and `detector_version`, so its anomalies are told
  apart from the basic detector's and counted on their own at
  `/status/anomalies`;
- has at most one anomaly open per device and metric, beside any the basic
  detector has open, and ending one leaves the other;
- calls `confirm/2` 12 hours after an anomaly started, as the basic detector
  does;
- judges only the products `judged_product_ids/0` returns. `suspect/2` refuses a
  product that's off, and switching a product off, or moving a device out of
  it, ends every detector's anomalies there.

Changing one of these functions' names, arguments or what they return breaks
that application.
