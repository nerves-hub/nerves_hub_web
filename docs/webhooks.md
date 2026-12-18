# Webhooks

An organization can send its devices' events to HTTP endpoints you run: a
device connecting or disconnecting, health and metrics reports, and the
progress and outcome of firmware updates. Each webhook sends the events of
every product in the organization, including products added later, or of the
products you choose. Webhooks are set up on the organization's
**Integrations** page, or through the [API](#managing-webhooks-with-the-api),
by members with the `manage` role.

This document is the contract for receivers. Event types and the shape of each
event's `data` only grow: keys may be added, and are never renamed or removed
without a new event type. Write receivers to ignore keys they do not know.

## Deliveries

Each event is a `POST` with a JSON body:

```json
{
  "type": "device.connected",
  "timestamp": "2026-10-13T09:41:07.123456Z",
  "data": {
    "org": { "name": "acme" },
    "product": { "name": "thermostat" },
    "device": { "identifier": "nh-0f1e2d", "firmware": { "...": "..." } },
    "connection": { "...": "..." }
  }
}
```

`timestamp` is when the event happened, not when it was sent. Every event
carries `org`, every event about a device carries `product` and `device`, so
one endpoint can serve several products.

Headers follow the [Standard Webhooks](https://www.standardwebhooks.com)
specification:

| Header | Value |
| --- | --- |
| `webhook-id` | The event's id, such as `msg_0199dd3c-…`. The same on every retry of the event. |
| `webhook-timestamp` | When this attempt was sent, in Unix seconds. |
| `webhook-signature` | `v1,` followed by the base64 HMAC-SHA256 signature. |
| `content-type` | `application/json` |
| `user-agent` | `NervesHub-Webhooks/1.0` |

Answer with any `2xx` status to accept a delivery. Only the status is read;
the body is ignored. Answer quickly and do the work afterwards: a delivery
that has not been answered within 15 seconds counts as failed.

### Verifying signatures

Each webhook has its own signing secret, shown (to members with the `manage`
role) as **Copy** beside the webhook. It looks like `whsec_` followed by
base64.

The signature is the HMAC-SHA256, keyed with the base64-decoded part of the
secret after `whsec_`, of:

```text
<webhook-id>.<webhook-timestamp>.<raw request body>
```

Sign the raw body exactly as received. Parsing the JSON and encoding it again
can change it and break the signature.

The Standard Webhooks libraries do all of this, including comparing in
constant time and refusing old timestamps. In Python, for example:

```python
from standardwebhooks.webhooks import Webhook

payload = Webhook(secret).verify(request.body, request.headers)
```

Or in JavaScript:

```js
import { Webhook } from "standardwebhooks";

const payload = new Webhook(secret).verify(rawBody, headers);
```

Without a library, check that `webhook-timestamp` is within a few minutes of
your clock, then compare your signature with each space-separated entry in
`webhook-signature` using a constant-time comparison.

**Send test event**, in the webhook's ⋯ menu on the Integrations page, sends a
`webhook.test` event to the webhook straight away and shows how your endpoint
answered. It is a good way to check verification before subscribing to real
events.

### Retries, ordering and duplicates

A delivery that fails (a status outside `2xx`, a timeout, or a connection
error) is retried after about 5 seconds, 1 minute, 5 minutes, 30 minutes and
2 hours. After the sixth attempt the delivery is dropped.

Redirects are not followed. A `3xx` counts as a failure; update the webhook's
URL instead.

Deliveries are **at least once** and **unordered**. A retry can arrive after
a later event, and in rare cases an event is delivered twice. Use
`webhook-id` to discard duplicates, and `timestamp` to order events.

### When an endpoint keeps failing

While an endpoint is failing, the Integrations page shows it as **Failing**
with the latest error. Deliveries in the 30 seconds after a failure are not
sent and count as failed attempts, so an endpoint that is down does not hold up
deliveries to other endpoints.

A webhook is turned off, and each product it was sending events for gets a
notification, when its endpoint:

- has accepted no delivery for 24 hours, or
- answers `410 Gone`, which tells NervesHub to stop.

Deliveries for a webhook that is turned off are dropped, not saved for later.
Turn it back on from the Integrations page once the endpoint is fixed.

### Where a webhook can point

URLs must be `https://` or `http://`, with no username or password. Use
`https://`: the signature proves where a delivery came from, but does not hide
its contents.

Unless the instance allows private destinations
(`WEBHOOKS_ALLOW_PRIVATE_DESTINATIONS`, see
[runtime configuration](runtime_configuration.md#webhooks)), webhooks can only
reach public addresses. Loopback, private, link-local and other reserved
addresses are refused, including host names that resolve to them.

## Events

A webhook subscribes to any of these. `webhook.test` is only sent on request.

| Type | When |
| --- | --- |
| `device.connected` | A device finished connecting and is online. |
| `device.disconnected` | A device's connection closed, or NervesHub closed it after the device stopped sending heartbeats. |
| `device.health_reported` | A device sent a health report. |
| `device.metrics_reported` | A device sent a batch of metrics readings. |
| `device.health_status_changed` | A device's health status moved, such as from healthy to warning. |
| `device.firmware_update.scheduled` | An update was sent to a device. |
| `device.firmware_update.progress` | A device reported how its update is going. |
| `device.firmware_update.finished` | A device's update attempt ended. |
| `device.firmware_validated` | A device confirmed that its firmware is good. |
| `error_group.created` | A device reported an error not seen before in its product. |
| `error_group.reopened` | An error that was marked resolved happened again. |
| `deployment_group.workflow_step.started` | A deployment group's workflow began a step, or began it again after a retry. |
| `deployment_group.workflow_step.awaiting_approval` | A workflow reached a step that waits for somebody to approve it. |
| `deployment_group.workflow_step.completed` | A workflow step finished, or an approval step was approved. |
| `deployment_group.workflow_step.failed` | Too many of a step's devices failed to update, or for a monitor step got worse after updating, and the workflow stopped. |
| `deployment_group.workflow_step.skipped` | Somebody skipped a workflow step. |

### The device

Every device event's `data.device` identifies the device and the firmware it
is running, as far as NervesHub knows:

```json
{
  "identifier": "nh-0f1e2d",
  "firmware": {
    "uuid": "6bb3bf62-4d9a-5a21-9a8b-38e6e8c8f6d1",
    "version": "1.4.2",
    "platform": "rpi4",
    "architecture": "arm"
  }
}
```

`firmware` is `null` for a device that has never reported its firmware. Below,
`device`, `org` and `product` are left out of each example.

### `device.connected`

```json
{
  "connection": {
    "id": "0199dd3c-2f6e-7b1a-9d0e-3c5c2a1b4f00",
    "established_at": "2026-10-13T09:41:06.871203Z"
  }
}
```

`connection.id` is the same in the matching `device.disconnected`.

### `device.disconnected`

```json
{
  "connection": {
    "id": "0199dd3c-2f6e-7b1a-9d0e-3c5c2a1b4f00",
    "established_at": "2026-10-13T09:41:06.871203Z",
    "disconnected_at": "2026-10-13T11:02:44.510022Z",
    "reason": "Deep sleep",
    "reason_code": "deep_sleep",
    "expected_wake_at": "2026-10-13T11:07:44.498310Z"
  }
}
```

`reason_code` says why the connection ended, when NervesHub knows, and is
`null` when it does not. Match on it rather than on `reason`, which is the
same thing written for people and may be reworded.

| `reason_code` | `reason` | When |
| --- | --- | --- |
| `light_sleep`, `deep_sleep` | Light sleep, Deep sleep | The device said it was going to sleep. See [devices that sleep](device_sleep.md). |
| `rebooting` | Rebooting | The device said it was rebooting. |
| `stale_connection` | Stale connection | The device stopped sending heartbeats and NervesHub closed its connection, which is how a device that lost power or network is noticed. |
| `duplicate_connection` | Reconnected | The device connected again before NervesHub noticed this connection had gone. The event is sent as the new connection starts, and `disconnected_at` is when the old one was last seen. |
| `reconnect_requested` | Reconnect requested | Someone asked the device to reconnect, from the web UI or the API. |
| `key_revoked` | Device key deactivated | The shared secret key the device authenticated with was deactivated. |
| `platform_update` | Server restarted | The NervesHub node holding the connection shut down, as during a deploy. |

`reason` was the only field before `reason_code` was added, and
`"Stale connection"` and `"Reconnected"` keep the text they had then.

`expected_wake_at` is when a device that went to sleep said it would be back,
and is `null` otherwise, including for a sleeping device that gave no time.

### `device.health_reported`

```json
{
  "metrics": { "cpu_temp": 47.2, "mem_used_percent": 31.0 },
  "alarms": { "Elixir.MyApp.DiskFull": "/data is 97% full" },
  "metadata": { "site": "north-yard" }
}
```

`metrics` are the readings NervesHub stored: numbers only, as floats. Names
longer than 64 bytes, readings past the instance's per-report limit
(20 by default), and new names past the product's limit (50 names besides the
default set between all its devices, each held for 30 days after a device last
reported it) are left out.
`alarms` and `metadata` are passed on as the device sent them.

By default, devices send a health report every hour, and every minute while
somebody has the device's page open.

### `device.metrics_reported`

```json
{
  "reports": [
    { "timestamp": "2026-10-13T09:40:00Z", "metrics": { "fps": 59.0 } },
    { "timestamp": "2026-10-13T09:41:00Z", "metrics": { "fps": 60.0 } }
  ]
}
```

Only devices using the metrics extension send these; other devices include
their metrics in health reports. Each report's `timestamp` is when the device
took the readings. Reports NervesHub did not store, such as one whose
timestamp is more than a day from NervesHub's clock, are left out, and each
report's `metrics` leave out the readings `device.health_reported` would.

### `device.health_status_changed`

```json
{
  "status": "unhealthy",
  "previous_status": "healthy",
  "reasons": {
    "warning": {},
    "unhealthy": {
      "cpu_usage_percent": {
        "value": 75,
        "threshold": 90.0,
        "operator": "gte",
        "period_seconds": 3600,
        "aggregation": "share"
      }
    }
  },
  "detections": [
    {
      "kind": "threshold",
      "key": "cpu_usage_percent",
      "level": "unhealthy",
      "since": "2026-12-09T03:10:00Z",
      "direction": "up",
      "threshold": 90.0
    },
    {
      "kind": "flapping",
      "key": "connection",
      "level": "warning",
      "since": "2026-12-09T04:25:00Z"
    }
  ]
}
```

`status` and `previous_status` are each one of `unknown`, `healthy`,
`warning` or `unhealthy`. `previous_status` is `null` the first time a device
is judged.

A device's status is the worst of its detections that count: thresholds of
its health profile, flapping connections, and, where the product counts
them, anomalies and outliers. `detections` lists them, the one that has
counted longest first. Each has its `kind` (`threshold`, `flapping`,
`anomaly` or `outlier`), its `key` (the metric, or `connection` for a
flapping connection), the `level` it counts as (`warning` or `unhealthy`),
and `since`, when it began to count. A threshold also has its `direction`
(`up` when it went over, `down` when it went under) and the `threshold` it's
past at its level, and an anomaly its `direction`. It's empty when nothing
counts, and then the status is `healthy`, or `unknown` for a device not
judged yet. See [health_detections.md](health_detections.md).

`reasons` names each metric over a threshold of the device's health profile,
as its last report was judged, with the threshold in force at the time, and
is `null` when none is. With an `aggregation` of `share`, `value` is the
percentage of the measurement period's readings that crossed the threshold;
with `count`, it is a number of occurrences. On an instance without an
analytics database, or a product without a health profile, devices are judged
on their latest readings alone, and their reasons carry only `value` and
`threshold`.

The event is sent when the status changes. A device that stays at `warning`
while what holds it there changes sends nothing.

### `device.firmware_update.scheduled`

```json
{
  "firmware": { "uuid": "1d9e47a8-…", "version": "1.5.0" },
  "initiated_by": "deployment_group",
  "deployment_group": { "name": "production" }
}
```

`initiated_by` is `"deployment_group"`, `"user"` for an update a person sent
from NervesHub, or `"device"` for a device that manages its own updates and
asked for one. `deployment_group` is `null` for an update a person sent.

### `device.firmware_update.progress`

```json
{
  "status": "downloading",
  "progress": 42,
  "firmware": { "uuid": "1d9e47a8-…", "version": "1.5.0" }
}
```

`status` is one of `received`, `started`, `downloading`, `updating` or
`completed`. `completed` means the firmware is installed and the device is
about to restart into it; the update has not finished until the device comes
back on it. `progress` is a percentage for `downloading` and `updating`, and
otherwise `null`. While a device downloads, an event is sent when the stage
changes and then at most every 15 seconds. `firmware` is the firmware being
installed.

### `device.firmware_update.finished`

```json
{
  "update_id": "019ad6c2-5f3e-7b1a-9c4d-2e8f0a6b3c71",
  "outcome": "failed",
  "reason": "fwup error: signature verification failed",
  "source_firmware": { "uuid": "6bb3bf62-…", "version": "1.4.2" },
  "target_firmware": { "uuid": "1d9e47a8-…", "version": "1.5.0" },
  "deployment_group": { "name": "production" }
}
```

| `outcome` | Meaning |
| --- | --- |
| `succeeded` | The device came back running the new firmware. |
| `failed` | The device reported that the update failed. |
| `ignored` | The device declined the update. |
| `rescheduled` | The device asked for the update to be sent again later. |
| `expired` | The device stopped reporting progress for 30 minutes. |
| `abandoned` | The device reconnected still running its old firmware, without saying why. |

`update_id` names the update attempt, and is the ID the device was sent with
the update. It's `null` for a success with no attempt behind it, when the
device took firmware it was never sent. `reason` is whatever the device said, if anything,
cut to 200 characters. `source_firmware`, `target_firmware` and
`deployment_group` are `null` when not known, and a firmware's `version` is
`null` once it has been deleted.

A device can carry on with an update that has expired, or that it reconnected
without, and report on it later. So `expired` and `abandoned` are sent only
once a pause after the attempt has passed without the device reporting on it
again: the deployment group's `unanswered_update_pause_minutes`, 15 by default,
and up to 5 minutes more. A report within the pause picks the attempt back up,
and the event is whichever outcome it then reaches. A report after the pause
picks it up too. If the device then takes the firmware, `succeeded` follows
the `expired` or `abandoned` already sent for the same attempt, with the same
`update_id`. Any other outcome sends nothing more.

### `device.firmware_validated`

The device marked the firmware it is running as good, typically after
restarting into a new update and passing its own checks. There is nothing
beyond `device`.

### `error_group.created` and `error_group.reopened`

Devices that use the error reports extension report errors, which NervesHub
groups into issues ([Device Error Reports](error_reports.md)).
`error_group.created` is sent when a device reports an error not seen before
in its product. `error_group.reopened` is sent when an error that was marked
resolved happens again. A muted error keeps counting but does not reopen, so
it sends neither.

These are about an error rather than one device, so they carry `org`,
`product` and `error`, and no `device`:

```json
{
  "error": {
    "id": 4182,
    "kind": "error",
    "source": "logger",
    "reason": "** (RuntimeError) connection refused",
    "top_frame": "MyApp.Worker.handle_info/2 (lib/my_app/worker.ex:42)",
    "occurrence_count": 3,
    "first_seen_at": "2026-10-14T09:12:03.512000Z",
    "last_seen_at": "2026-10-14T09:12:04.007000Z"
  }
}
```

`id` is the error's id in NervesHub, the same for every event about it.
`occurrence_count` is how many times it has happened across the product's
devices so far. Reports from a busy fleet are counted together every second
or so, so a new error can already count more than one. `top_frame` is `null`
when the device sent no stack frames. `reason` is what the device said, so
treat it as untrusted text.

### Deployment workflow events

A deployment group with a workflow rolls a release out a step at a time. Each
step is announced as it moves:

- `deployment_group.workflow_step.started` when the workflow reaches a step,
  and again when somebody retries a failed one.
- `deployment_group.workflow_step.awaiting_approval` when it reaches an
  approval step. An approval step sends this in place of `started`.
- `deployment_group.workflow_step.completed` when every device the step covers
  is on the release's firmware, when a monitor step has watched for as long
  as it means to, or when the orchestrator moves on from an approval step
  somebody approved. The step after it starts straight away, so its `started`
  follows.
- `deployment_group.workflow_step.failed` when more of the step's devices
  failed to update than it tolerates, or for a monitor step, when more of the
  devices it watches got worse after updating. Nothing more is updated for
  the release until the step is retried or skipped.
- `deployment_group.workflow_step.skipped` when somebody skips the step.

The last step of every workflow, which updates the devices no earlier step
took, starts but never completes: devices keep joining the deployment group,
so it is never done.

These are about a deployment group rather than one device, so they carry
`org`, `product` and the workflow, and no `device`:

```json
{
  "deployment_group": { "name": "production" },
  "release": {
    "number": 4,
    "firmware": {
      "uuid": "6bb3bf62-4d9a-5a21-9a8b-38e6e8c8f6d1",
      "version": "1.5.0"
    }
  },
  "workflow": { "steps": 3 },
  "step": {
    "id": 812,
    "number": 1,
    "name": "Canary",
    "type": "update_devices",
    "status": "error",
    "started_at": "2026-10-14T09:12:03Z",
    "finished_at": "2026-10-14T09:40:51Z"
  },
  "user": null,
  "failed_devices": 3
}
```

`workflow.steps` is how many steps the release's workflow has, the last one
included. `step.type` is `update_devices`, `approval_required`, `monitor` or
`catch_all` (the last step), and `step.status` is the step's status once it moved:
`in_progress`, `completed`, `error` or `skipped`. `step.name` is the name the
workflow definition gave the step, or one NervesHub made up when it gave
none. `user` is who retried, approved or skipped the step, as `{"name": ...}`,
and `null` when the workflow moved on its own. `failed_devices` is set only
on `failed`: how many devices could not take the update, or for a monitor
step, how many got worse.

### `webhook.test`

Sent only by **Send test event**, to the one webhook being tested. It is about
the webhook rather than a device, so it carries `org` and no `product` or
`device`.

```json
{
  "message": "A test event sent by Jane Doe from NervesHub."
}
```

## Managing webhooks with the API

An organization's webhooks can also be managed through the NervesHub API,
under `/api/orgs/{org_name}/webhooks`. Every endpoint needs
the organization `manage` role, reading included, because a webhook's URL can
carry the receiver's credentials. The full request and response schemas are
in the API documentation at `/api/docs`, under **Webhooks**.

| Request | Does |
| --- | --- |
| `GET /webhooks` | Lists the organization's webhooks. |
| `POST /webhooks` | Adds one, from `url`, `events` and optionally `description`, `products`, `all_products` and `enabled`. |
| `GET /webhooks/{id}` | Gets one, with its delivery state (`failing_since`, `last_error`, `disabled_reason`). |
| `PATCH /webhooks/{id}` | Changes `url`, `description`, `events`, `products`, `all_products` or `enabled`. |
| `DELETE /webhooks/{id}` | Removes it. |
| `POST /webhooks/{id}/regenerate_secret` | Replaces the signing secret. |
| `POST /webhooks/{id}/test` | Sends a `webhook.test` event and returns `delivered`, `status` and `error`. |

Products are named, as in the rest of the API. A webhook with
`"all_products": true` (the default) sends every product's events, including
products added later. To send only some, pass `"products": ["thermostat",
"doorbell"]`: naming products sets `all_products` to `false` unless the request
says otherwise. Responses list the products in `products`, which is empty for
a webhook sending every product's events.

The signing secret is only returned by `POST /webhooks` and
`regenerate_secret`, never when listing or getting a webhook. A caller that
has lost it regenerates it.
