# Changelog

## v2.6.1

A security release with one fix, for CVE-2026-141264. A device connecting with a shared secret could make the server create atoms until the node stopped, and build a struct of its choosing and inspect it. Anyone holding a device's or a product's shared secret could do that, and any user who can create a product can make one. Instances with `DEVICE_SHARED_SECRETS_ENABLED=true` are affected and should upgrade. It is off by default. Nothing else has changed since 2.6.0.

### Upgrading

- **A shared secret token has to hold a string identifier.** The token a device signs must hold `{identifier, signed_at_ms, max_age}`: a non-empty UTF-8 identifier and two non-negative integers. NervesHubLink, nerves-hub-link-agent, nerves-hub-link-esp32 and the AtomVM client send that and need no change. A client that sends anything else, such as the two element payload of Plug.Crypto 1.1, is refused as an invalid signature. (CVE-2026-141264, [GHSA-wqmq-2fr6-3c3f](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-wqmq-2fr6-3c3f))

### Security

- Medium: A device connecting with a shared secret could hand the server any Erlang term as its identifier. The token was verified with `Plug.Crypto.verify/4`, which decodes the signed payload once the HMAC matches, and the key behind that HMAC is the shared secret the device holds. Each connection attempt created every atom the payload named, and atoms are never collected, so the node stopped once the atom table was full. With a product key, a struct sent as the identifier reached the device lookup and was inspected in an unhandled `Ecto.Query.CastError`. Command execution through that was not demonstrated. The token is now read straight from its bytes, so no term is built and no atom is created. Affects 2.0.0 to 2.6.0 when `DEVICE_SHARED_SECRETS_ENABLED=true`. (CVE-2026-141264, [GHSA-wqmq-2fr6-3c3f](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-wqmq-2fr6-3c3f))

## v2.6.0

Devices can report the components attached to them, such as microcontrollers, Zigbee nodes and containers, and a release can update those components. Every firmware update attempt is now kept as one record in PostgreSQL, which the penalty box, update history and a device's new firmware timeline all read. Products get API keys of their own for automation, and the API gains endpoints for deployment group releases. Battery devices can say they're going to sleep and show as asleep instead of offline. Every product page in the web UI has been rebuilt to its design.

Read Upgrading first. One migration copies update history out of ClickHouse before the first node serves anything, custom roles and API clients are held to stricter rules, and agents that put updates off have to send the delay in minutes.

### Upgrading

- **A migration copies update history from ClickHouse.** `inflight_updates` becomes `device_update_attempts`, which keeps each attempt after it ends. A migration then copies the outcomes in ClickHouse's `device_update_history` into it, as far back as `UPDATE_ATTEMPTS_DAYS_TO_KEEP` days (365 by default). The copy runs on the first node to boot, before it serves anything, and the other nodes wait for it. `SELECT count() FROM device_update_history` shows how many rows it reads. With analytics on, a ClickHouse it can't reach fails the migration. With analytics off it copies nothing. Don't drop `device_update_history`, which is still written. (#3409, #3414)
- **Finish the rolling deploy quickly.** Nodes still on 2.5.4 read and write `inflight_updates` through a view of the updates in progress. Until they're replaced, a status report from a device with no update in progress fails on them, and so does scheduling two updates for one device at once. Not every outcome they record during the rollout reaches the new history. They also don't wait out the new pause after an unanswered update, and a device whose update succeeds on one keeps counting the failures it had since the migration. (#3409, #3410, #3412, #3414)
- **Every device's penalty box count starts again from the migration.** Failures are now counted from update attempts. An update the device never answers counts once it expires, where it used to count only after the device reported on it, and an attempt counts from when it ended. (#3410)
- **Hard-deleting a device deletes its update history.** ClickHouse kept it. Ended attempts are deleted after `UPDATE_ATTEMPTS_DAYS_TO_KEEP` days. (#3409, #3414)
- **Agents that put an update off must send `delay_for` in minutes.** A `rescheduled` status report's `delay_for` was read as milliseconds and is now read as minutes, as NervesHubLink sends it and as `update_rejected` uses it. Builds of nerves-hub-link-esp32, nerves_hub_link_atomvm_esp32 and nerves-hub-link-agent from before 25 November 2026 send milliseconds, so a one minute delay (60,000) would hold the device back for about 41 days. Update those agents first. (#3367)
- **Custom roles need `deployment_group:release:manage` to work with releases.** Creating and editing releases, approving, skipping and retrying workflow steps, and retrying or deleting deltas need it, in the web UI, Slack and the API. `deployment_group:update` now covers only a group's settings. Manage and Admin have the new permission, and a migration gives it to every custom role that has `deployment_group:update`. Creating a deployment group needs it as well as `deployment_group:create`, so a role with create but not update can't create groups until an admin adds it. Saving a custom role on a node still on 2.5.4 drops the permission. If roles might be edited during the rollout, run this afterwards: `UPDATE org_roles SET permissions = ARRAY(SELECT DISTINCT p FROM unnest(permissions || ARRAY['deployment_group:release:manage']) AS p ORDER BY p) WHERE 'deployment_group:update' = ANY(permissions) AND NOT 'deployment_group:release:manage' = ANY(permissions)`. (#3338)
- **Custom roles need each bulk action's own permission.** The devices list's bulk actions check `device:push-update`, `device:set-deployment-group`, `device:toggle-updates` and `device:clear-penalty-box`, as the device page does. `device:update` alone used to be enough. Turning a deployment group's delta updates on or off in the web UI needs `deployment_group:toggle_delta_updates`, as it already did in the API. The built-in roles can do what they did before. (#3285, #3312)
- **The API's devices and support scripts lists refuse what they used to ignore.** A page holds at most 100 records, and a larger `pagination[page_size]` is lowered to 100, so a client that stops at the first page shorter than it asked for stops early. A page or page size that's zero, negative or not a whole number gets a 422, as does a filter key the list doesn't take, a value its filter doesn't have, an unknown `sort`, or a `sort_direction` other than `asc` or `desc`. `filters[display_deleted]=include` and `only` now list soft-deleted devices, as the spec always said. (#3373, #3379, #3382)
- **A throttled CLI sign-in request gets a 429.** It carries `Retry-After` and the API's JSON error body, where it used to be a plain-text 403. Polling a sign-in after its token has been collected answers `200 {"status": "collected"}`, where it used to be a 404. (#3336)
- **Webhooks subscribed to `device.disconnected` get more events.** A device that reconnects before the server notices its old connection has gone now raises one for the old connection, with the reason `Reconnected`. The event goes out as the new connection starts, and its `disconnected_at` is when the old connection was last seen. (#3297)
- **`device.firmware_update.finished` arrives later for `expired` and `abandoned`.** These outcomes are recorded once the device has had its pause to report late, so by default the webhook comes up to 20 minutes after the attempt ended. (#3412)
- **Sentry tracing keeps every web request and Oban job by default.** They were sampled at `SENTRY_TRACING_RATE` (5%). Lower `SENTRY_REQUEST_TRACING_RATE` or `SENTRY_JOB_TRACING_RATE` if that's more than you want sent. A rate that isn't a number from 0 to 1, such as `5%`, now stops the node at boot. (#3318)
- **Applications that call NervesHub through `Dispatcher.Remote` can deploy before or after.** A NervesHub node on 2.5.4 answers the new traced call with `:undef` and the caller falls back to the old one. For device traces to be kept or dropped as a whole, the calling application has to send its sampling decision in the trace state. `get_devices_by_org_id_and_product_id_with_pager/3` now honours `display_deleted`, as the API does. (#3319, #3332, #3382)
- **Duplicate device pins are deleted.** A migration keeps the oldest of each user's pins of the same device and adds a unique index. (#3378)

### Themes

- **Device Components**: An early release. Devices report what's attached to them, with readings and state, and releases carry the files and container images to update them
- **Update Attempts**: One record per firmware update attempt, kept in PostgreSQL, with an ID that devices send back in their reports
- **Automation**: Product API keys, and an API for deployment group releases
- **Sleeping Devices**: Devices that sleep show as asleep, and every connection records why it ended
- **Web UI**: Devices, firmware, archives, deployment groups, Insights, errors, notifications and product settings rebuilt to their designs, with phone layouts
- **API**: Lists that are paged, sorted and filtered strictly, and a spec tested against what the server sends
- **Tracing**: A page load, a device message and a health evaluation each arrive in Sentry as one trace

### Security

- A CLI sign-in's API token stayed in every web node's cache after the CLI collected it, until the sign-in expired. A node that hadn't yet heard it was collected would hand it out again to anyone with the session token, and a Confirm submitted twice could create two tokens on two nodes. The token is now handed out once and then dropped from every node, and each sign-in's changes go through one web node. A CLI that misses the response carrying the token has to sign in again. (#3336, #3340)
- `POST /api/orgs/:org_name/products/:product_name/devices/auth` matched a certificate against devices in every product of the org, so a caller asking about one product got back devices from the others. It now matches only devices in that product. (#3337)
- A member with `device:update` but not `device:tags` could change a device's tags through the API by sending them inside a `device` object. Only a custom role could be in that position. (#3334)
- Two API actions checked nothing beyond a valid token: listing an org's products, and creating a CA certificate verification token. Both now require membership of the org. Every LiveView callback and controller action has to declare its authorization, or the build fails. (#3285)
- `pagination[page]=0` on the API's devices list skipped the limit and returned every device in the product, and any page size was accepted (#3373)
- A device could get a metric name of any size into a product notification, and the webhook and chat messages sent for it, by padding the name with combining marks. The example a notification keeps is now cut by bytes. (#3432)
- flop, db_connection, ex_aws and ex_aws_s3 are updated for security advisories, among them CVE-2026-130411 in flop. NervesHub never passes Flop a pagination cursor, so that one wasn't reachable from a request. (#3358)

### Added

- Product API keys, for automation that shouldn't borrow a person's token. A key belongs to one product, holds the View or Manage role or one of the organization's custom roles, and works with the JSON API and the event stream. It can't hold a role that grants more than its creator's. A URL naming another product or organization gets a 404. Keys are made and deactivated on a new API keys tab in product settings, and the audit log names the key for everything it does. (#3303, #3313, #3315)
- An API for deployment group releases, at `/api/orgs/:org_name/products/:product_name/deployments/:name/releases`: list them, read one, create one, and change whether one is required or what its connecting code is. `PUT /deployments/:name` with `firmware` or `archive` still makes a release. (#3338)
- Device components, as an early release. With the new `components` extension a device reports what's attached to it, such as a microcontroller, a Zigbee or Z-Wave node or a USB peripheral, each with the version of everything it holds. The device page has a Components tab and each product a Components page, and a component left out of a report shows as missing until it returns or someone forgets it. The extension is off by default for products. See `docs/components.md`. (#3353)
- Components can report readings, such as temperature or battery, and named states, such as a lock being unlocked. The web UI shows the latest of each, with a sparkline per reading and a timeline per state. (#3354)
- Linux devices can report their Docker or Podman containers as components. See `docs/containers.md`. (#3417)
- Component artifacts: the files a product's components are updated to. Each component model has a page listing the versions uploaded beside the versions devices report. Zigbee OTA and UF2 files are read on upload and checked against the model, and anything else is a plain file. Uploading and deleting need the new `component_artifact:upload` and `component_artifact:delete` permissions, which Manage has. These files aren't signed. (#3419)
- A container model's versions can be container images, uploaded as an OCI archive or looked up in their registry and pinned to the digest found (#3426)
- A deployment release can carry component artifacts, picked in the New release dialog or named by UUID in the releases API. A release that changes only components skips the group's workflow and goes to every device on its firmware at once. `GET /api/orgs/:org_name/products/:product_name/component_artifacts` lists a product's artifacts. (#3422)
- NervesHub sends a release's component artifacts to each device that runs the release's firmware, and records the status the device reports for each component. The device picks which components need each artifact and installs them. A deployment group's Overview shows how each artifact is going, and a model's page lists the updates that failed, with Retry all. (#3424, #3425)
- A device can say it's going to sleep, by pushing `sleeping` with an optional mode and duration. It then shows as asleep with when it's due back, or as overdue, in the devices list, the device page and the side panel, and the Connection filter has an Asleep choice. Sleeps, reboots and other planned disconnects no longer count toward flapping or the disconnects health metric. The API's devices have a `sleep` field, and `device.disconnected` webhooks gain `reason_code` and `expected_wake_at`. See `docs/device_sleep.md`. (#3349)
- Each update is sent with an `update_id`. A client that sends it back with `fwup_progress`, `update_progress` and `status_update` has its reports applied to that attempt or to none, and one that sends `current_update_id` when it joins carries on with that update. `device.firmware_update.finished` webhooks carry `update_id`. Older clients ignore it and are handled as before. (#3413)
- A device that reports on an update after the server gave up on it picks that attempt back up, instead of starting one with no firmware. After an update expires or is abandoned, the deployment group waits before sending the device anything new: 15 minutes by default, set from 0 to 60 as `unanswered_update_pause_minutes` in the group's settings or the API. (#3412)
- Telemetry events `[:nerves_hub, :devices, :update, :reopened]` and `[:nerves_hub, :devices, :update, :report_ignored]`, logged and counted in StatsD, show which clients go quiet during an update (#3412, #3413)
- `UPDATE_ATTEMPTS_DAYS_TO_KEEP` sets how long an ended update attempt is kept, 365 days by default (#3409)
- The product sidebar shows what needs attention on each page: unhealthy devices, releases waiting for approval, open errors and notifications. Its header counts the devices online, and the product name opens a switcher that searches the organization's products. Below `xl` it collapses to a rail of icons. (#3288)
- The account page lists the ways an account signs in. Google can be connected or disconnected, and a password set, changed or removed, though never the last way in. An account that signs in only with Google can turn on two-factor authentication without a password. Changing how an account signs in, and turning on two-factor authentication, need a sign-in in the last ten minutes. Access tokens move to their own tab at `/account/tokens`. (#3289)
- Add a device from a dialog over the devices list. It can use the product's shared secret, make the device a secret of its own, or take its certificate, and it names the deployment groups the device's tags match. `/devices/new` opens the dialog. (#3309)
- A device's Health tab shows when it was connected: a lane of its online and offline time over the span the charts show, with why each connection ended (#3351)
- Sending a file to a device's console shows how it's going, up to the server and then to the device. A device with console 2.1.0 acknowledges each chunk it saves. (#3361)
- A deployment group has a Stats tab: for one release or all of them, what the updates downloaded, how attempts ended and how long they took (#3312)
- `SENTRY_REQUEST_TRACING_RATE` and `SENTRY_JOB_TRACING_RATE` set the share of traces kept for web requests and for Oban jobs (#3318)

### Changed

- The device page's Firmware History tab is one timeline: every update sent to the device, with the firmware it installed inside it. Three or more unsuccessful attempts in a row at the same firmware fold into one entry. It replaces the Installed firmware / Update attempts switch. (#3415)
- Update history is read from PostgreSQL. A device's update attempts, the firmware page's failed installs, a deployment group's Stats tab and Insights' update outcomes and adoption trends no longer need ClickHouse. A firmware change no update sent, such as a revert, counts toward adoption but not as an update. An attempt reopened after it expired counts once, as it finally ended. (#3414)
- New design for a product's devices list. It has tabs for All, Online, Needs attention, Updating and Offline, a side panel for any device, Filters and Columns panels, a bar of bulk actions for selected devices, and a phone layout. Health, connection, connection type and firmware version filters take several choices. (#3292)
- New design for the firmware list and firmware page. The list says which builds are in use and where. A firmware's page shows the devices running it, updating to it and failing to install it, the deployment groups releasing it, and its deltas. (#3290)
- New design for the archives list and archive page. The list says which deployment groups deliver each archive, and an archive's page shows how many devices get it. An archive any release has used can't be deleted, and the pages say so before anyone tries. (#3295)
- New design for the deployment group pages. The list puts groups waiting on someone first. A group's page has Overview, Releases, Stats, Activity and Settings tabs, and New release and Edit release open in dialogs. The workflow diagram is gone. Pause, Resume and moving devices in or out ask first. (#3312, #3316)
- The Insights page is rebuilt. It opens on what the fleet is made of, counted from PostgreSQL so it shows with analytics off, then trends over 24 hours, 14 days, 4 weeks or 90 days, then the devices that need a look. Each bar segment and table cell links to the devices list filtered to what it counts. (#3291)
- Insights' Stands out card judges health only on devices seen in the last 7 days, and names a version only when at least 3 of its devices aren't healthy. It used to name old versions for devices that went offline long ago. (#3307)
- A device with no connection on record reads "Last seen unknown" instead of "Never connected", and counts as not seen in 14 days. These are devices that last connected before 2.5.0 began recording each device's latest connection. (#3307)
- New design for a product's settings page. Each extension shows how many devices have it on. Turning an extension off, deactivating a shared secret, and allowing or revoking device-managed updates for every device ask first. Deleting a product asks for its name, and the web UI refuses while the product has devices. The API's delete is unchanged. (#3296)
- New design for a product's Device health settings. A profile is edited as one draft and saved in one transaction, with a preview of how many devices saving would move between healthy, warning and unhealthy. Each metric shows the fleet's median and p95, and can suggest thresholds from a week of readings. (#3300, #3317)
- New design for a product's errors list and error page. The list has Unresolved, Muted and Resolved tabs with search and a firmware filter, and Resolve and Mute can be undone. The error page charts events since the error was last resolved and shows events by firmware and the devices hit most. (#3298)
- New design for a product's notifications. Each is a card under the day it last happened, linked to the device, deployment group or integration it's about. A problem on many devices is one card that opens to them. Notifications have a `kind`, and their text is written when shown, so wording changes reach old notifications. (#3299)
- The sidebar's user menu is one component everywhere it appears, with Account, Access tokens, Organizations, Documentation, a theme control and Log out (#3352)
- Text fields, selects, tooltips, dialogs and the sidebar match the design system. The sidebar is 280px wide, form fields and dialogs are white in light mode, dark menus sit lighter than the cards under them, and faint text in light mode has more contrast. (#3305, #3308)
- The sign-in and registration pages have the marketing site's circuit board as their backdrop (#3294)
- The web UI calls the instance by `FRIENDLY_PLATFORM_NAME` wherever it said NervesHub, including upload errors the API returns (#3347)
- The penalty box counts a device's failed updates from its update attempts: those that ended `failed`, `expired`, `abandoned` or `ignored` since the device's attempts were last reset. A `rescheduled` attempt doesn't count. (#3410)
- A reschedule's `delay_for` is read in minutes, with a minimum of 5. Putting an update off no longer counts toward the penalty box, where three reschedules used to put a device in it. (#3367)
- A refused LiveView event raises instead of showing a flash, so the page reconnects. Installing the Slack app without the permission gets a 401 on an instance with no Slack app, where it was a 404. (#3285)
- The device import API refuses a manifest it can't read with a 422 that lists every bad entry. A missing or empty `header.uniqueId` is a 422 too. (#3337)
- Polling a CLI sign-in has its own rate limit of 120 requests a minute per address on each web node. It shared 30 a minute with everything else, which one `nh` sign-in used up by polling every two seconds. The general IP throttle, which nothing else reached, is removed. (#3336, #3339)
- With Sentry tracing on, traces are sampled by the kind of work that starts them. Health checks, static files, device heartbeats, Oban's polling queries and lone `begin`, `commit` and `rollback` traces are never sent. Extension reports, update progress reports, health evaluations and analytics buffer flushes are kept at `SENTRY_TRACING_RATE` or 1%, whichever is lower. (#3318, #3326, #3327, #3333, #3394)
- A page load in the web UI is one trace: the request, the LiveView's connected mount, and the async loads and component updates that follow. A `DeviceLink` call to another node carries the caller's trace and its sampling decision. Health evaluations and ClickHouse queries are traced, and device spans carry the device, product and organization IDs. (#3319, #3326, #3327, #3328, #3330, #3332, #3372, #3376)
- The web UI's and the API's devices lists are built on one query, page before they load associations, and use a new index on `devices (product_id, identifier)`. A page of the API's list of a 12,000-device product went from 396 ms to 48 ms. Given no sort, both sort by identifier. (#3368, #3371, #3380)
- A deployment group's orchestrator rules out devices already on the release before it looks up their firmware. On a large group whose rollout had finished, the query took 7 to 14 seconds a run. (#3311)
- Insights' fleet composition, the sidebar's device counts, the organization pages' device counts, and the firmware version lists behind the devices filters each scan a product's devices once. They took seconds on a product of 565,000 devices. (#3324, #3350)
- `pinned_devices` is indexed by user and by device (#3370)
- A finished update is no longer broadcast to every device in its deployment group. A rollout to N devices made about N × N calls that did nothing. (#3393)

### Fixed

- A device told to update by its deployment group could answer before the update was committed, which crashed its channel and could abandon the update (#3310)
- A device that reconnected before the server noticed its old connection had gone left that connection open in its history for up to an hour, with no disconnect webhook. The old connection is now closed when the new one starts, as of when it was last seen. (#3297)
- An archive download no longer leaves a device looking like it's updating. For up to 30 minutes the device was refused every update, its deployment group skipped it, and the download counted as an update attempt. (#3366)
- The device page crashed for a device with an update in progress that has no firmware. A page left open also kept an ended update's version and start time and showed them for the next update. (#3397)
- Saving a release or a group's settings failed with a 500 when one of its deltas couldn't be queued. Deltas are now queued after the save, and a release waiting on them starts as `preparing` so it isn't sent as whole firmware. (#3338)
- The device import API answered 201 and then imported nothing when one entry of the manifest couldn't be read (#3337)
- `devices/auth` returned a 500 for a body without a `certificate` string. It's now a 422. (#3337)
- The API's devices and support scripts lists returned a 500 for an unknown filter, a page that wasn't a whole number, or a `metrics_value` that wasn't a number, and quietly dropped some filters. `filters[only_updating]=true` was ignored and `filters[has_no_tags]=false` still filtered. (#3373, #3379)
- `filters[display_deleted]` on the API's devices list did nothing: `include` acted as `exclude`, and `only` returned nothing (#3382)
- Paging through either devices list sorted by last seen, connected since or tags could show one device twice and another never (#3381)
- The OpenAPI spec at `/api/openapi` describes what the API sends. It had device create at a route that doesn't exist, wrong status codes, fields no endpoint sends and others it didn't list. Record timestamps are no longer called `date-time`, since they carry no offset. No response changed. (#3335)
- The devices list's Pinned only filter has done nothing since 2.3.0 (#3375)
- Pinning a device from two tabs added it twice, after which it couldn't be unpinned (#3378)
- The avatars of the people viewing a device all showed the picture of whoever was looking at the page (#3356)
- An organization page whose session was no longer valid crashed instead of sending the browser to sign in (#3421)
- An account that signs in only with Google couldn't save its name, was shown password fields, and crashed the account page when its email was changed (#3289)
- An "identifier already in use" notification is cleared once a device with that identifier connects. Counts on the Notifications page have thousands separators, and a soft-deleted device links to its page. (#3304)
- Dropping a file on a device's console held up typing until the device had saved every 1 KB chunk. Files go in 64 KB chunks, and a drop that also carried text or a link no longer throws. (#3361)

### Dependencies

- **bandit**: 1.14.1 -> 1.15.0 (#3323)
- **bcrypt_elixir**: 3.3.2 -> 4.0.0 (#3392)
- **ch**: 0.9.2 -> 0.9.4 (#3428)
- **comeonin**: removed (#3392, #3431)
- **db_connection**: 2.10.2 -> 2.10.3 (#3358)
- **ecto**: 3.14.3 -> 3.15.0 (#3428)
- **ecto_ch**: 0.11.1 -> 0.11.2 (#3428)
- **ecto_sql**: 3.14.0 -> 3.15.0 (#3428)
- **eqrcode**: 0.2.1 -> 0.3.0 (#3400)
- **ex_aws**: 2.7.0 -> 2.8.3 (#3358, #3403, #3406)
- **ex_aws_s3**: 2.5.9 -> 2.6.1 (#3358, #3406)
- **finch**: 0.24.0 -> 0.25.0 (#3342)
- **flop**: 0.29.1 -> 0.29.2 (#3358)
- **group**: 0.3.1 -> 0.3.2 (#3345)
- **hackney**: 4.10.2 -> 4.12.5 (#3344, #3403)
- **hammer**: 7.5.1 -> 7.6.0 (#3360)
- **igniter**: 0.8.5 -> 0.9.0 (#3360, #3402)
- **lazy_html**: 0.1.14 -> 0.1.16 (#3359, #3401)
- **libcluster**: 3.6.0 -> 3.6.1 (#3405)
- **live_flow**: removed (#3312)
- **lucide**: 1.70.0 -> 1.84.0 (#3279, #3302, #3391, #3420)
- **opentelemetry_api**: 1.5.0 -> 1.5.1 (#3402)
- **phoenix**: 1.8.16 -> 1.8.17 (#3346)
- **phoenix_live_view**: 1.2.13 -> 1.2.15 (#3346, #3359)
- **plug**: 1.20.3 -> 1.20.4 (#3322)
- **postgrex**: 0.22.4 -> 0.23.0 (#3364)
- **sentry**: 14.0.1 -> 14.1.0 (#3402)
- **swoosh**: 1.29.3 -> 1.30.0 (#3344)

## v2.5.4

A security release, with two new features: organizations can define their own roles, and users can turn on two-factor authentication, which an organization can require. The security fix stops a device certificate from an unregistered CA tying up a device node and the database forever. Anyone holding a client certificate from a public CA could do that, without an account. Every instance should upgrade. Read Upgrading first: once a member has a custom role, you can't go back to 2.5.3.

### Upgrading

- **Don't roll back to 2.5.3 once anyone has a custom role.** Five migrations run, and they only add tables and columns: custom roles, starred organizations, audit log kinds and two-factor authentication. 2.5.3 doesn't know about custom roles, so a member holding one has no role it understands. For the same reason, finish the rolling deploy before giving anyone a custom role. (#3075)
- **Two-factor authentication needs `SECRETS_ENCRYPTION_KEY`.** The key encrypts each user's authenticator secret, so two-factor authentication is only offered when it's set. Changing the key afterwards leaves users who have it on with only their recovery codes, and there's no admin reset yet. (#3277)
- **The API's member endpoints can return `role: null`.** `GET /api/orgs/:org_name/users` and `GET /api/orgs/:org_name/users/:user_email` return each member's `role`, which used to be `admin`, `manage` or `view`. For a member with a custom role, `role` is now `null`, and the role's name is in a new `custom_role` field. A client that expects one of the three built-in roles needs to handle that. (#3075)
- **A device refused because its CA isn't registered sees a different alert.** It gets `handshake_failure` where it got `unknown_ca`, and the reason on the `nerves_hub.ssl.fail` telemetry event and log line is `ca_not_registered`. Update any alert or filter that matches on the old reason. ([GHSA-8j48-4mg5-7v6v](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-8j48-4mg5-7v6v))

### Security

- High: A device certificate whose CA isn't registered in NervesHub kept its TLS handshake running forever, querying the database thousands of times a second, long after the device had disconnected. The certificate's chain has to end at a root the device endpoint trusts, and unless `DEVICE_SSL_CACERTFILE` is set, the endpoint trusts the public web roots. So a client certificate from a public CA was enough, without an account, and a handful of connections could make NervesHub unavailable until each node was restarted. The advisory has a workaround for instances that can't upgrade straight away. Affects 1.0.0 to 2.5.3. ([GHSA-8j48-4mg5-7v6v](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-8j48-4mg5-7v6v), CVE-2026-125275)

### Added

- Custom roles. An organization's admins create them from the Roles tab in its settings, each a set of permissions from a catalog, and give them to members and invites. Admin, Manage and View stay in every organization, unchanged. Editing a role applies straight away to the pages, consoles and shells its members have open. (#3075)
- A custom role can be limited to devices with certain tags, matching any or all of them. Its members see only those devices, wherever devices are listed or opened. Pages built from all of a product's devices, such as Insights, deployment groups and firmware, are closed to them. A console, shell or device page they have open closes when a tag change takes the device out of their reach. (#3077, #3079)
- Custom roles work in the JSON API. Each write checks the same permission the web UI does, and reads need only membership. (#3076)
- Two-factor authentication with an authenticator app, turned on from the account page, with ten single-use recovery codes. Once it's on, every way of signing in asks for a code. Users are emailed when it's turned on or off, and when new recovery codes are made. (#3277, #3278)
- An organization's admins can require two-factor authentication of every member. A member without it is sent to set it up when they open the organization, and until they do, its API, consoles, shells, device event streams and Slack actions refuse them. Pages and consoles they have open close when the requirement starts applying. (#3277, #3278)
- Star organizations on the home page. Once you belong to five or more, starred ones are shown in full and the rest go in a table. (#3264)
- Each entry on a device's Activity tab has an icon for the kind of event it records (#3271)
- The device page has a phone layout. It scrolls as one under tabs that stick to the top, tables become a card per row, and the console and system shell get a typing mode with the Esc, Tab, Ctrl and arrow keys a phone keyboard lacks. On a phone, every product page's sidebar is a drawer. (#3272)

### Changed

- Every tab of the device page matches its design. Health charts mark the product's thresholds and the spans the device was offline, Firmware History can show how each update attempt ended, Errors shows an issue's latest occurrence on the device, and Activity is grouped by day. Times on the page are in the viewer's time zone, in 12-hour format. (#3272)
- The organization pages match their designs, and so do the buttons, badges, hairlines, type sizes and card corners they share with the rest of the web UI. Faint text in dark mode now meets 4.5:1 contrast. (#3265)
- The Group release row on a device's Details tab says why the device isn't on the release: it's in the penalty box, its firmware updates are off, or the group is paused. It used to say "Device is up to date". (#3286)
- View members can no longer download archives from the web UI. That needs the new `archive:download` permission, which Manage has, as the API already required. Archives can carry secrets the way firmware can. (#3075)
- Any member can list and show an organization's members through the API, as they can in the web UI. It used to need Admin. (#3076)
- Changing a device's tags needs the new `device:tags` permission. Manage has it, so the built-in roles can do what they did before. (#3077)
- The API's password sign-in (`/api/users/auth`) refuses an account with two-factor authentication on, and says to sign in through the browser or use an access token (#3277)
- The ClickHouse check for stale device connections runs hourly, on its own worker, instead of every minute. It was the largest read on a busy ClickHouse. A connection whose disconnect never reached ClickHouse can show as open in its history for up to an hour. (#3267)
- Health evaluation's ClickHouse query uses about half the CPU it did (#3266)

### Fixed

- Opening a device's page no longer changes its update state. The page ran the same check a device's update request does, which could clear an update in progress, put a device that had reached its failure limit in the penalty box, and sign a firmware URL nobody used. (#3286)
- The organizations home page crashed when a pinned device connected or disconnected (#3269)
- Dragging a file over a device's console threw an error on every movement (#3268)

### Dependencies

- **dialyxir**: 1.4.8 -> 1.4.9 (#3282)
- **eqrcode**: added at 0.2.1 (#3277)
- **hackney**: 4.9.1 -> 4.10.2 (#3276)
- **live_flow**: 0.3.2 -> 0.3.3 (#3280)
- **nimble_totp**: added at 1.0.0 (#3277)
- **oban_web**: 2.13.1 -> 2.13.2 (#3281)

## v2.5.3

A security release. It fixes six vulnerabilities, published as advisories (one critical, three high, one medium and one low), and several smaller holes found while fixing them. Every instance should upgrade. Read Upgrading first: Google sign-in can stop creating accounts, a migration takes devices off other products' deployment groups, and the device API now ignores fields it used to save.

### Upgrading

- **Check how your instance lets people sign up.** `SIGN_UP_METHODS` replaces `OPEN_FOR_REGISTRATIONS` and takes `password`, `google` or `none`. `OPEN_FOR_REGISTRATIONS=true` still opens both the sign-up form and Google sign-in. With `GOOGLE_CLIENT_ID` set and neither variable set, Google sign-in now creates accounts only for people with a pending invite, and the node warns about it when it starts. Set `SIGN_UP_METHODS=google` to let anyone with a Google account sign up, or `SIGN_UP_METHODS=none` to keep sign-up to invites and stop the warning. An unknown value stops the node from starting. ([GHSA-r92p-gg92-gmwm](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-r92p-gg92-gmwm))
- **A migration takes devices off other products' deployment groups.** Such a device was being sent that product's firmware, which could be another org's. The migration logs each device it takes off, with the group it was in. It also logs each device whose org doesn't own its product, and changes nothing about them. From 2.5.3 those devices are refused when they connect. To let one connect again, set its `product_id` to a product of its own org, or delete it. The advisory has queries to find both kinds before upgrading. ([GHSA-rpp7-x9hm-jrmr](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-rpp7-x9hm-jrmr))
- **The device API saves only what a user may set on a device.** Creating or updating a device saves `identifier` (on create), `description`, `tags`, `update_mode`, `connecting_code` and `managed_updates_allowed`, and ignores any other field. It used to save whatever the request held, including `org_id`, `product_id` and `deployment_id`. A device still joins a matching deployment group when it connects. ([GHSA-rpp7-x9hm-jrmr](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-rpp7-x9hm-jrmr), #3260)
- **Devices that ask for very expensive shared secret keys are refused.** A device that authenticates with a shared secret may ask for at most 10,000 PBKDF2 iterations and a 64 byte key. NervesHubLink, nerves-hub-link-agent and nerves-hub-link-esp32 send 1,000 and 32, and only NervesHubLink lets an app change them. A refused device is logged as `:key_derivation_out_of_range`. (#3256)
- **Reload pages with a console open after a rolling deploy.** The device console and local shell now connect with the session cookie instead of a token in the page. While nodes run both versions, one whose page came from a node on the other version can't connect until the page is reloaded. ([GHSA-c7jf-qcx9-xxf8](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-c7jf-qcx9-xxf8))

### Security

Each advisory says how to check whether your instance was affected, and what upgrading doesn't undo.

- Critical: CLI sign-in links gave an API token to whoever sent them. Starting a CLI sign-in needs no account, so anyone could start one, send its link to a NervesHub user, and receive an API token for that user's account once they clicked Confirm. A CLI sign-in can now only be found by typing in its code. Affects 2.5.0 to 2.5.2. ([GHSA-9vr9-463q-46qp](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-9vr9-463q-46qp), CVE-2026-119446)
- High: Google sign-in, and the link in a confirmation email, signed people in to an account someone else had registered with their address, and that person could keep signing in with its password. Google sign-in also created accounts when registrations were closed and didn't check that Google had verified the address, and the API's password sign-in gave API tokens to accounts whose email wasn't confirmed. Affects 2.3.0 to 2.5.2. ([GHSA-r92p-gg92-gmwm](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-r92p-gg92-gmwm), CVE-2026-120999)
- High: A user who could manage devices in any org, and anyone with an account can create one, could write into another org through IDs in API requests and web UI forms. They could put a device on the other org's deployment group and be sent its firmware, move devices into its product, and add signing keys, products or provisioned devices to it. Affects 1.0.0 to 2.5.2. ([GHSA-rpp7-x9hm-jrmr](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-rpp7-x9hm-jrmr), CVE-2026-120730)
- High: The devices page's bulk move let a user move devices into an org where they had only the `view` role. The devices joined that org's deployment groups and were sent its firmware. The move now needs `manage` in that org. Affects 1.0.0 to 2.5.2. ([GHSA-2j7r-q3vm-8j34](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-2j7r-q3vm-8j34), CVE-2026-120295)
- Medium: Members with the `view` role could upload or delete device certificates, change a device's tags and location, add devices to a deployment group or take them off one, and start or delete firmware delta builds, from controls the web UI showed them. Uploading a certificate let them connect as the device. They could also read local shell output in Data History, which now records it by size only. Affects 1.0.0 to 2.5.2. ([GHSA-gxj7-m8x6-r644](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-gxj7-m8x6-r644), CVE-2026-120286)
- Low: Removing a member, or lowering their role, didn't affect the pages, consoles, local shells and device event streams they already had open, and the token the console connected with was valid for 24 hours, signed out or not. Affects 2.0.0 to 2.5.2. ([GHSA-c7jf-qcx9-xxf8](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-c7jf-qcx9-xxf8), CVE-2026-120997)
- A connected device could join another device's topic and receive its firmware update URLs, support scripts and local shell input. A device can now only join its own. (#3254)
- A device could ask for any number of PBKDF2 iterations and any key length when authenticating with a shared secret, and hold a CPU for minutes with one request, with or without the secret (#3256)
- The account details form changed the password when a request carried one, without asking for the current password (#3257)
- The redirect after signing in could be sent to another site by a URL that a browser reads differently from the server's allow-list check, such as one with a backslash or credentials in it (#3257)
- Tokens in request paths are recorded as `[FILTERED]` in the request log and in traces. These include the token the CLI polls its sign-in with, which collects the API token once someone confirms, and the links in password reset, invite and confirmation emails. (#3259)

### Changed

- Downloading firmware needs the `manage` role in the web UI, as it already did in the API, since firmware images can carry secrets. `view` members no longer see the Download button. Creating or deleting a product through the API needs `manage` rather than `admin`, and managing certificate authorities in the web UI needs `manage` rather than `admin`, as each already did in the other. (#3258)
- A CLI sign-in's URL is `/auth/cli`, where you type in the code the CLI shows. Before you confirm, the page shows when the sign-in started, the address it came from and the description the CLI sent. Clients need no change, though `nh` 0.1.x still tells you to check that the code matches the browser's. Each address can start ten CLI sign-ins, and each user can try ten codes, every ten minutes on each web node. ([GHSA-9vr9-463q-46qp](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-9vr9-463q-46qp))
- A new email address on the account page takes effect when you follow the link sent to it, not straight away ([GHSA-r92p-gg92-gmwm](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-r92p-gg92-gmwm))
- Following a confirmation link confirms the address, and no longer signs you in unless you're already signed in to that account ([GHSA-r92p-gg92-gmwm](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-r92p-gg92-gmwm))
- Google sign-in accepts only an address Google has verified. It signs in to an existing account with that address only after the account's owner links the two, by signing in with the account's password, or resetting it, after the Google attempt. ([GHSA-r92p-gg92-gmwm](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-r92p-gg92-gmwm))
- The API's password sign-in refuses an account whose email isn't confirmed, as the web sign-in does. A password reset confirms the account. ([GHSA-r92p-gg92-gmwm](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-r92p-gg92-gmwm))
- Registering from the link in an invite email creates the account already confirmed. Registering from the link the members page shows, or from an invite emailed before 2.5.3, leaves it unconfirmed and emails a confirmation link. ([GHSA-r92p-gg92-gmwm](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-r92p-gg92-gmwm))
- Signing out closes the device consoles and local shells open in that session ([GHSA-c7jf-qcx9-xxf8](https://github.com/nerves-hub/nerves_hub_web/security/advisories/GHSA-c7jf-qcx9-xxf8))
- Changing `managed_updates_allowed` through the device API writes an audit entry, as the device page's toggle does, and a value that isn't a boolean gets a 422. Device responses include it. (#3260)

### Fixed

- Moving a device through the API to an org that doesn't exist returned a 500. It now gets the same 401 as an org you can't manage, so the answer doesn't show whether the name is taken. (#3255)
- The device API's create and update read a device's fields from the `device` object, as the API docs show. Sent that way, a create was refused for having no identifier and an update saved nothing. Fields at the top level still work. The docs no longer list `deployment_group_id` and `updates_enabled`, which were never saved. (#3260)
- Setting a device to `automatic` through the API clears its update attempts and has its deployment group consider it straight away, as the web UI's update mode buttons do, and the audit entry names the mode. Before, the device waited for its next reconnect. A `null` mode now gets a 422. (#3261)

## v2.5.2

A device's health and metrics reports no longer wait on health evaluation, and a fleet that reconnects all at once spreads its first reports over a minute. Connections held through `Dispatcher.Remote` stay up when a platform node is slow to answer. Devices of a deleted org or product can no longer connect, and each archive's file is stored under its org and product. The web UI uses one set of design tokens and components, has new sign-in, organization and error pages, and serves its own fonts. Read Upgrading before a rolling deploy.

### Upgrading

- **New archives are stored under their org and product.** Their files go to `/archives/<org id>/<product id>/<uuid>.fw`. Archives uploaded before this keep their files where they are, and the migration only adds a column. During a rolling deploy, an archive uploaded through an upgraded node can't be downloaded through a node still on 2.5.1 until that node is replaced. If another org already overwrote one of your archive files, it stays overwritten, so upload that archive again. (#3233)
- **Upgrade NervesHub before anything that calls it through `Dispatcher.Remote`.** Such an application can now pass the device's `User-Agent` with `DeviceLink.connect/3`, but a NervesHub node still on 2.5.1 raises `:undef` for that call, and it isn't retried. `connect/2` still works, and records the client library as unknown. (#3234)

### Added

- Record which client library and version each device connects with, from the `User-Agent` of its websocket upgrade. NervesHubLink, nerves-hub-link-agent, nerves-hub-link-esp32 and nerves_hub_link_atomvm_esp32 are recorded by name, and any other client can opt in with a `custom#` prefix. No client sends the header yet, so connections are recorded as unknown until one does. See `docs/device_client_identification.md`. (#3234)

### Changed

- Health and metrics reports queue their health evaluation on the node they arrive at and return straight away. A fixed number of evaluations run at once (`HEALTH_EVALUATION_CONCURRENCY`, by default half the analytics pool and at most 10), and one that has waited more than `HEALTH_EVALUATION_MAX_AGE_SECONDS` (60) is dropped. Before, a slow ClickHouse timed out the report, crashed the device's extensions channel, and the rejoin asked for another report. See Health evaluation in `docs/runtime_configuration.md`. (#3249)
- A device that connects while nobody has its page open is asked for its first health and metrics reports at a random point in the next minute, not straight away (`FEATURES_HEALTH_FIRST_CHECK_WINDOW_SECONDS`, `FEATURES_METRICS_FIRST_CHECK_WINDOW_SECONDS`). Connection metadata comes with that report, so for such a device it can lag a reconnect by up to a minute. (#3249)
- Every page of the web UI takes its colours, corners, shadows, card padding, headings, buttons and badges from one set of tokens and components, and every icon is a Lucide glyph (#3242)
- New design for the sign-in, register, password reset, invite, email confirmation and CLI sign-in pages. An expired or used password reset link now opens the reset page with a notice, instead of the sign-in page. (#3243)
- New design for the organizations home page: what needs attention first, then pinned devices, then each org's products, with its own layout on phones. On pages without the sidebar, the user menu moves to the top right. (#3245)
- An organization's pages share one layout, with Products, Users, Signing keys, Certificates, Integrations and Settings as tabs (#3246)
- New design for the 400, 404 and 500 pages. The 400 and 500 pages show the request ID, and the 500 page links to `STATUS_PAGE_URL` when it's set. (#3247)
- Serve Inter from NervesHub instead of Google Fonts, and use JetBrains Mono for mono text. An instance that couldn't reach Google fell back to the system font, and each page load sent the viewer's IP address to Google. (#3236)

### Fixed

- Keep device connections up when a platform node is slow to answer through `Dispatcher.Remote`. A timed-out call is no longer retried on the next node, which doubled the work, since the first node is still running it. An unanswered call no longer crashes the extensions channel or closes the socket: the extensions channel drops that one message, and the device channel closes so the device rejoins. Both are logged as warnings. (#3248)
- The sign-in page's Remember me checkbox keeps you signed in for 60 days. It did nothing before, and the tick was lost after a wrong password. (#3243)
- Raise at most one product notification a minute per device for metric names that are too long or too many, as documented. The limit was one a second. (#3251)
- Creating your first org no longer leaves the org behind without a product when the product name is refused (#3245)
- Text fields lost contrast when focused, Tab skipped the device table's checkboxes, and colours picked for dark mode left icons and text faint in light mode (#3242)
- The 400, 404 and 500 pages had no logo, showed `#{...}` in the tab title, and ignored the light theme (#3247)
- The maintenance page is now in Inter for every viewer, not only those who have it installed (#3236)

### Security

- Store each archive's file under its org and product. Files were stored by the UUID in the uploaded archive, so another org could overwrite or delete your archive's file by uploading one with the same UUID. (#3233)
- Refuse devices whose org or product has been deleted, however they authenticate, and close their connections when the deletion happens, including when removing an account deletes its orgs. Just-in-time provisioning no longer creates devices in a deleted product. Deleting a large org sends all of its connected devices to reconnect at once, and each is refused. (#3235)
- After a wrong password, the sign-in page no longer writes the password back into its HTML (#3243)

### Dependencies

- **lazy_html**: 0.1.13 -> 0.1.14 (#3240)
- **lucide**: 1.66.0 -> 1.70.0 (#3252)
- **mimic**: 2.4.2 -> 2.5.0 (#3237)
- **process_hub**: 0.7.0 -> 0.8.0 (#3239)

## v2.5.1

Device nodes can renew their TLS certificate without a restart, nodes can find each other over DNS, and `MAINTENANCE_MODE` takes the whole platform offline behind a maintenance page. A device whose connecting code fails now raises a product notification. The Docker image no longer runs as root and no longer sets a default `SECRET_KEY_BASE`. Read Upgrading before deploying, because either change can stop a node booting.

### Upgrading

- **The Docker image no longer runs as root.** It runs as uid 65532 and can only write to `/app/tmp` and the system temp directory. Run it as root again with `--user 0` or your orchestrator's equivalent if you need time to make the changes below. (#3224)
  - A node that serves devices on the default `DEVICE_PORT` of 443 fails to boot with `:eacces` unless the container runtime allows unprivileged low ports, as Docker does. Elsewhere, set `DEVICE_PORT` to 1024 or above and map 443 to it.
  - A `FIRMWARE_UPLOAD_PATH` volume written by an older image is owned by root. Run `chown -R 65532:65532` on it before upgrading.
- **`SECRET_KEY_BASE` must be set.** The image used to set it to `nokey`, so a web node that was missing the variable booted and signed sessions with a known key. It now refuses to boot, and so does a one-off `bin/nerves_hub eval` on a node running the `all` or `web` role. (#3224)
- **Fewer tools in the image.** `unzip` and all setuid binaries, such as `su` and `mount`, are gone. Anything you run inside the container that relies on them needs another route. (#3224)
- **One migration runs outside a transaction.** It builds four indexes concurrently, two of them on `devices`, which doesn't block writes but can take a while on a large table. If it stops partway, for example because the node was killed during boot, it can be run again. First drop any index it was building with `DROP INDEX CONCURRENTLY`: a concurrent build that fails leaves an invalid index behind, and the migration's `IF NOT EXISTS` would skip it. (#3218)
- **Upgrade the nodes behind `Dispatcher.Remote` first.** Device authentication now takes the hostname from the TLS handshake as a second argument. An application that calls NervesHub nodes through `NervesHub.DeviceLink.Dispatcher.Remote` passes it once that application is on 2.5.1, and a node still on 2.5.0 can't answer the call. Upgrade the NervesHub nodes before it. (#3216)

### Added

- Maintenance mode: `MAINTENANCE_MODE=true` takes the whole platform offline. A node in this mode serves only a maintenance page and its health checks, and connects to no database. `STATUS_PAGE_URL` adds a link to your status page. See Maintenance mode in `docs/runtime_configuration.md`. (#3223)
- Nodes can find each other over DNS (`CLUSTER_STRATEGY=dns`), such as a Kubernetes headless Service, instead of Postgres `LISTEN/NOTIFY`. Postgres stays the default, and both can run at once while a cluster moves over. See Clustering in `docs/runtime_configuration.md`. (#3228)
- Device nodes can take their TLS key and certificate from a provider application in the cluster, and install each renewal without a restart or dropping connected devices (`DEVICE_TLS_FROM_CLUSTER`, off by default). See Renewing the certificate without a restart in `docs/runtime_configuration.md`. (#3205)
- Orgs can claim the hostnames their devices connect to, and a device asking for a hostname that only other orgs have claimed is refused. There's no admin page yet, so a server admin sets them from a console with `NervesHub.Accounts.set_org_device_hostnames/2`. Claim a hostname before devices start using it, because an unclaimed one is open to every org. (#3216)
- Search the device Logs tab, filter it by level and time, and scroll back past the newest lines, up to 1000 (#3199)
- A product setting, also in the product API, that gives new devices the device-managed updates grant (#3214)
- Allow or disallow device-managed updates, or turn an extension on or off, for every device in a product from product settings (#3214)
- Raise a product notification when a device's connecting code fails. Devices sent the same code share one notification, which names the first device to fail and what it printed, and reaches Slack, Teams, Discord and webhooks like any other product notification. (#3229)
- Log the client address and requested hostname when a device TLS handshake ends in an alert. `LOGGER_EXCLUSIONS=nerves_hub.devices.handshake_failed` turns it off. (#3208)

### Changed

- A `nil` return from connecting code is no longer a failure by itself. Code fails when the client reports an error, or when the output shows that the code raised. Before, a client that sends `result` had every `nil` return counted as a failure, including code ending in an `if` with no `else`. Code that raised on an older nerves_hub_link release, which doesn't send `result`, counted as a success. (#3229)
- Report firmware delta build failures to Sentry on the final attempt only (#3225)
- Add four indexes that production databases had picked up by hand, and drop `devices_deployment_id_index`, which one of them covers (#3218)

### Fixed

- Log connecting code failures with the device identifier and output, which were left out (#3229)
- Name the device in the log line for a `duplicate_device_identifier` auth failure (#3206)
- Remove soft-deleted devices whose identifier contains a space, and keep going past a device that can't be removed (#3207)
- Bulk actions on every matching device tell each device about its change only after it commits, and one device failing no longer stops the rest (#3215)
- Reject email addresses the mailer can't send to on sign-up, email changes and org invites, and cancel emails to stored ones instead of failing every attempt (#3227)
- Keep the cause when unpacking an archive fails during a firmware delta build (#3225)
- Wrap a long `misc` value on the firmware page instead of letting it run off the edge (#3231)

### Security

- Check permissions on the extension toggles in product settings and on the device settings tab. A view-only member could change them by sending the event. (#3214)
- fwup in the Docker image is built with libarchive 3.8.11. fwup 1.17.1 pins 3.8.9, and 3.8.10 and 3.8.11 are security releases. (#3224)
- Each image build starts from the newest Ubuntu 26.04 snapshot and installs current packages. A cached layer could previously keep packages from an earlier build. (#3224)
- Update `phoenix_html` to 4.4.0 for [EEF-CVE-2026-117645](https://osv.dev/vulnerability/EEF-CVE-2026-117645) and `ssl_verify_fun` to 1.1.9 for [EEF-CVE-2026-117666](https://osv.dev/vulnerability/EEF-CVE-2026-117666). Neither flaw is reachable in NervesHub. (#3217, #3219)
- Update `ecto` to 3.14.3 for [EEF-CVE-2026-118391](https://osv.dev/vulnerability/EEF-CVE-2026-118391). NervesHub doesn't build the queries it affects. (#3230)

### Dependencies

- **bandit**: 1.14.0 -> 1.14.1 (#3203)
- **ecto**: 3.14.2 -> 3.14.3 (#3230)
- **hackney**: 4.8.5 -> 4.9.1 (#3209)
- **hammer**: 7.5.0 -> 7.5.1 (#3211)
- **libcluster**: 3.5.0 -> 3.6.0 (#3228)
- **live_flow**: 0.2.3 -> 0.3.2 (#3203)
- **lucide**: 1.61.0 -> 1.66.0 (#3221, #3226)
- **phoenix_html**: 4.3.0 -> 4.4.0 (#3217)
- **phoenix_test**: 0.13.1 -> 0.14.0 (#3222)
- **sentry**: 14.0.0 -> 14.0.1 (#3219)
- **slipstream**: 1.2.2 -> 1.3.0 (#3210)
- **swoosh**: 1.29.0 -> 1.29.3 (#3220)
- **tailwind**: 0.5.1 -> 0.5.2 (#3202)
- **tidewave**: 0.9.1 -> 0.9.2 (#3212)

## v2.5.0

NervesHub can now manage more than Nerves devices. Alongside fwup it accepts ESP-IDF application images, AtomVM packbeams and RAUC bundles, each behind its own setting. Deployment groups gain workflows for staged rollouts, required releases, and a mode where the device decides when to update. Devices can report metrics, alarms and errors through new extensions, and the device list has a query language for finding them. Organizations can send device and workflow events to webhooks, Slack, Microsoft Teams and Discord, and act on devices from Slack.

More fleet-scale data now lives in ClickHouse, and device nodes use a good deal less memory.

### Upgrading

- **Elixir 1.20 and OTP 29.** Building from source needs Elixir 1.20 and OTP 29. The Docker image uses Elixir 1.20.4 and OTP 29.1.2, which fix CVEs in `public_key`, `ssl` and `inets`. It also moves to Ubuntu 26.04 (`resolute`) and builds fwup 1.17.1. (#2716, #3111, #3166)
- **Some migrations drop data.** Device health history, the PostgreSQL device metrics table and the old `device_connections` table are dropped, not migrated. Metric history now lives in ClickHouse and starts empty. Once these migrations have run, rolling back to 2.4.0 isn't supported. (#2765, #2996, #3006)
- **One migration locks `devices`.** Dropping the old device metrics table takes an exclusive lock on `devices`. The migration gives up after 5 seconds instead of stalling every other query, so on a busy database it can fail. If it does, deploy again at a quieter time. (#2996)
- **Duplicate Google account ids block a migration.** A unique index on `users.google_id` can't be built while two active users share one, which happened when a Google account's email changed. Find them before upgrading with `SELECT google_id, array_agg(id) FROM users WHERE google_id IS NOT NULL AND deleted_at IS NULL GROUP BY google_id HAVING count(*) > 1`. For each, keep the user that should sign in with that Google account, and delete the others or set their `google_id` to `NULL`. (#3190)
- **Rolling deploys.** Until every node runs 2.5.0, messages between nodes on different versions can be lost. That covers device consoles and local shells, live device updates in the UI, health reports and orchestrator events. It recovers when the rollout completes. Any other application in the cluster that runs `group` needs 0.3.1 in the same deploy. (#2851, #3132, #3133, #3135, #3141)
- **ClickHouse is still optional**, but connection history, metric history, error reports, Product Insights and the Data History tab all need it. Without `CLICKHOUSE_URL`, devices keep reporting metrics through the health extension.
- **Support script names are unique per product**, ignoring case. The migration renames newer duplicates by appending their id, as in `Reboot (412)`, and the oldest keeps its name. Anything that runs a renamed script by name needs its new name. (#3189)
- **Firmware versions must be valid SemVer.** Firmware and archive uploads with any other version are rejected. Existing rows are left alone, and `mix nerves_hub.versions.report_invalid` lists them. (#2858)
- **New products require unique firmware versions** per platform and architecture. Existing products keep the old behavior, and the setting can be changed on any product. (#2864)
- **Invitations must be accepted.** Inviting someone who already has an account no longer adds them to the org straight away. Everyone gets an invitation to accept or decline, including users added through the API. (#2718, #3027)
- **`updates_enabled` is deprecated.** Devices now have an `update_mode` of `automatic`, `device_managed` or `off`. The API still returns `updates_enabled`, derived from `update_mode`, for this release. (#2978)
- **Stricter HTTP parsing.** Bandit 1.13 answers 400 to an HTTP/1.1 request with no `Host` header, and 1.14 to a malformed request line. HTTP/1.0 health checks are unaffected. (#3169, #3195)
- **Removed settings.** `DASHBOARD_ENABLED`, `DEPLOYMENT_CALCULATOR_INTERVAL_SECONDS`, `DEVICE_DEPLOYMENT_CHANGE_JITTER_SECONDS`, `DEVICE_CONNECTION_MAX_AGE_DAYS` and `DEVICE_CONNECTION_DELETE_LIMIT` were parsed but never used, and are no longer read. Every variable that is read is now documented in [docs/runtime_configuration.md](docs/runtime_configuration.md). (#2955)

### Themes

- **More Firmware Formats**: ESP-IDF application images (with delta updates), AtomVM packbeams and RAUC bundles, each off by default
- **Deployment Workflows**: Staged rollouts with approvals, required releases, connecting code per release, and group locks
- **Device-Managed Updates**: A device can choose when to take the firmware its deployment group offers
- **New Extensions**: Metrics, alarms, error reports and network identities, plus batched log lines and extension version negotiation
- **Finding Devices**: An advanced query syntax, customizable columns, bulk tagging, bulk import, and bulk actions across every matching device
- **Insights and History**: Product Insights, firmware update history, a device Data History tab, and configurable health profiles
- **ClickHouse**: Metrics, connection history, device messages, alarm history and error reports moved off PostgreSQL
- **UI**: A light theme, Tailwind 4, a CMD-K command palette, product notifications, and dates in the viewer's timezone
- **API**: A complete OpenAPI spec with new docs, plus endpoints for logs, metrics, shared secrets, scripts, archives and firmware downloads
- **Device Connections**: Lower memory use on device nodes, TLS 1.3 session resumption, PROXY protocol v2, and a MessagePack serializer
- **Integrations**: Webhooks for device and workflow events, a Slack app with notifications, device actions, slash commands and link previews, and notifications to Microsoft Teams and Discord

### Added

- Support for multiple firmware update tools (#2903, #2904)
- ESP-IDF application image support, off by default (#2905), with delta updates (#2940)
- AtomVM packbeam support, off by default (#2941, #2969)
- RAUC bundle support, off by default (#2946, #2957, #2958, #2959)
- Deployment workflows for staged firmware rollouts (#2988, #3009, #3011)
- Required releases for deployment groups (#3047)
- Connecting code on deployment releases (#3048), and show a group's connecting code in a modal (#3059)
- Device-managed firmware updates (#2978)
- Lock a deployment group to prevent devices being reassigned (#2850)
- Deployment group notes (#2822), and an optional description and notes on releases (#2556)
- Bulk actions for deployment groups and manual firmware updates (#2509)
- Import devices into a deployment group by CSV (#2995)
- Runtime setting to make deployment queues LIFO by default (#2632)
- Metrics extension, with metric history stored in ClickHouse (#2996)
- Alarms extension, sent by the device as alarms change (#3072)
- Error reports as an opt-in device extension (#2982)
- Network identities: record the iroh, NetBird and other network identities a device, user or org holds, with a page to manage them (#2896, #2897, #2899, #2900)
- Let a device send a batch of log lines in one message (#2962)
- Tell a device which extension versions it can have (#2963)
- Notify a product when a device can't start an extension (#3012)
- Configurable health profiles (#2992)
- Product Notifications (#2543), with a count in the sidebar (#2748)
- Webhooks for device events (#3117) and deployment workflow steps (#3138), set up on a new Integrations page or through the API. See [docs/webhooks.md](docs/webhooks.md)
- Connect Slack workspaces to an organization (#3119). This needs a Slack app and `SECRETS_ENCRYPTION_KEY`; see [docs/slack.md](docs/slack.md)
- Post device notifications to Slack channels (#3120)
- Reboot and identify devices from Slack (#3122)
- Answer `/nerveshub` slash commands in Slack (#3123)
- Approve a waiting deployment workflow, or retry or skip a failed step, from Slack (#3138)
- Preview device and deployment group links posted in Slack (#3142)
- Edit Slack workflow messages once their step is dealt with (#3149)
- Receive Slack events over Socket Mode, for instances Slack can't reach (#3150)
- Post device notifications to Microsoft Teams (#3148) and Discord (#3152) channels
- Optionally hard-delete soft deleted devices with `CLEAN_UP_SOFT_DELETED_DEVICES` (#2543)
- Product Insights (#2772), including flapping connections (#2785), links into the device list (#2790), 24 hour and 4 week ranges (#2798) in the viewer's timezone (#2799), and a firmware version chart (#3021)
- Track device firmware history (#2665)
- Capture firmware update history and surface devices failing to update (#3058)
- Record device messages and show them on a Data History tab (#2925, #2961)
- A query syntax for advanced device filtering (#2792, #2793, #2829, #2830, #2837, #2989, #2990)
- Filter devices by firmware version (#3020) and firmware validation status (#3018)
- Advanced query strings on the device index API (#2993)
- Customize the columns in the device list (#2763)
- Bulk actions on all listed devices, including every match for a filter (#2625)
- Bulk import devices (#2619)
- Add and remove tags in bulk from the device list (#3032)
- Tag autocomplete for devices, deployments and support scripts (#2784)
- Device CSV export follows the current filters (#2949)
- Store firmware checksums, plus checksums for each 1MB partial (#2571)
- Per-product setting requiring unique firmware versions (#2864)
- Track which CA signed each device certificate (#3024)
- Record the address devices connect from (#2926)
- Redirect devices pointed at the management host to the device websocket host (#2924)
- A MessagePack serializer for device connections (#2759)
- Issue TLS 1.3 session tickets to devices, including behind a PROXY protocol v2 balancer (#3100)
- Configure device websocket compression from the environment (#3015)
- A light theme (#2599, #2605, #2608, #2609, #2761)
- CMD-K command palette for logged-in users (#2872)
- Render dates and times in the viewer's timezone (#3023)
- Drag the device details boxes around (#3069)
- Pick the device location map's style (#3114)
- Set your own logo URL (#2487)
- A copy button for the device identifier (#2921)
- A drop overlay when dragging firmware onto the firmware list (#3030)
- Allow users to remove themselves from an org (#2681)
- "Updated by" and "Updated at" for support scripts (#2979), and record the language a script is written in (#3014)
- A browser-based login flow for the CLI (#2720)
- Login redirects to related NervesHub URLs (#2807)
- API: list a user's organizations (#2546)
- API: download firmware (#2610, #2613)
- API: show, create, update and delete support scripts (#2723)
- API: fetch device logs (#2939) and metric history (#3113)
- API: manage per-device shared secrets (#3108)
- API: upload and fetch archives (#3139)
- API: return a firmware's `misc` and `vcs_identifier` metadata (#3140)
- API: name a JITP profile's product with `product_name` (#3186)
- API: sorting, pagination and filtering on the device index (#2718)
- API token auth for the user console and local shell channels (#2741)
- Stoplight for the API docs, now at `/api/docs` (#2736, #2745)
- Verify a self-signed database certificate (#2568)
- Verify a ClickHouse behind a private CA (#3033)
- Configurable session cookie name (#3034)
- Serve presigned downloads from a configurable hostname (#3035)
- Rate limit the API by a forwarded client IP behind a proxy (#2927)
- A health check endpoint on device nodes (#2680)
- `POD_ID` support in the release `env.sh` (#2670)
- Support for the Featurebase in-app messenger (#2679)

### Changed

- Find the device console on demand instead of keeping it in `:group` (#3132)
- Health and Metrics no longer hold a `:group` key per device (#3133)
- Find the local shell on demand instead of keeping it in `:group` (#3135)
- Use the `:group` library for targeted device-to-UI messages (#2851)
- Upgrade `group` to 0.3.1 and cap its replica oplog (#3141), and heartbeat its peers every 5 seconds instead of every second (#3145)
- Make support script names unique per product, ignoring case (#3189)
- Make a JITP profile's description and tags optional (#3185)
- Move device metrics to ClickHouse (#2996)
- Split device health into status, alarms and connection metadata (#3006)
- Only track the most recent device connection in PostgreSQL (#2569), and drop the old `device_connections` table (#2765) and connection columns on `devices` (#2778)
- Batch writes to ClickHouse (#2932)
- Version connection history rows at microsecond resolution, strictly increasing (#2901, #2933)
- Clean up stale connections in ClickHouse separately (#2783)
- Allow `AnalyticsRepo` settings to be configured at runtime (#2617)
- Skip ClickHouse migrations when analytics is disabled (#2606)
- Retire firmware instead of deleting it (#3029)
- Order firmware by SemVer precedence (#2857, #2859, #2860, #2862)
- Validate firmware and archive versions are valid SemVer (#2858)
- Reject firmware that needs a newer fwup with a clear message (#3111)
- Send the firmware size and checksums when pushing an update to a device (#2930)
- Send a device only the signing keys its update tool can use (#3010)
- Generate a delta when adding a device (#2513)
- Give each release its own delta status (#3057)
- Refuse a release that matches the current release (#3050)
- Remove duplication between deployment groups and releases (#2547)
- Exclude devices with updates disabled from deployment progress (#2696)
- Full integration of all firmware update statuses (#2709)
- Enhance `InflightUpdate` with more information (#2689)
- Record each deployment release in the audit log once (#3053)
- Require users to accept organization invitations (#3027)
- Sign in Google users by their Google account id, so a user whose Google email changes keeps the same account (#3190)
- Combine adding and inviting org members in the API (#2718)
- Return 404 for missing records in the web UI (#3019)
- Send emails from a background job (#3017)
- Stagger the health and geo timers across the fleet (#2966), and let the device channel own the health check pace (#2980)
- Improve device connection performance (#2558, #2564, #2578, #2594)
- Faster device counts (#2967), and nicer online/offline counts (#2694)
- Simplify and speed up device health queries (#2581)
- Device list loads filter data once (#2936), re-subscribes only changed devices (#2935), and skips health payloads it doesn't render (#2934)
- Stream the device export over HTTP (#2631)
- Reduce what `DeviceSocket` and its channel store (#2634)
- Cut device node memory: zlib contexts and allocator retention (#2943), VM allocator tweaks (#2653), and drop `MALLOC_CONF` (#2981)
- Remove Memento in favor of ETS and PubSub (#2740)
- Set Oban `peer` to false on device nodes (#2638), and simplify the Oban queues (#2662)
- Move SSL config to the web endpoint, with the health check ahead of SSL enforcement (#2738)
- Write firmware uploads directly to the temp dir (#2791), and use Briefly for LiveView uploads (#2584)
- Unify CA certificate ownership checks across the UI and API (#2734)
- Improved org and product selector (#2533, #2541)
- Update Tailwind to v4 (#2540), use color variables (#2542), and tidy classes with `canonical_tailwind` (#2561)
- A revamp of the device metrics page (#2614)
- Improve device health metadata display (#2895)
- Rework how support scripts are selected and run from the device page (#2794)
- Simplify the filter and settings sidebars (#2797)
- Sticky device list headers (#2773)
- Show extension display names instead of raw keys (#3071)
- Hide the device map when geo is disabled (#3068)
- Show memory used when a device reports no percentage (#3097)
- Richer deployment group API responses (#2548)
- A full pass over the OpenAPI specs, which are now valid (#2727, #2733, #2735, #2739, #2744, #3013)
- Sentry OTEL tracing configuration (#2534, #2535)
- Remove the old, unused dashboard (#2585), and other unused web code and assets (#2597, #2731, #2747)
- Context cleanup: dead code, deduplication, and Repo access moved out of the web layer (#2873, #2874, #2876, #2877, #2878, #2879, #2880, #2881, #2882, #2883, #2884)
- Extract a transport-independent `DeviceLink` contract (#2893)
- Document every runtime environment variable (#2955)
- Add `AGENTS.md` (#2853) and Tidewave dev tooling (#2889)
- Upgrade hackney to 4.7 to fix four security advisories (#3045), Bandit to 1.14 for several more (#3169, #3195), and fix 9 of 12 npm Dependabot alerts (#3046)
- Bump Sentry to 14, keeping `SENTRY_ENABLE_LOGGING` working (#3165)
- Bump jemalloc to 5.4.0, which fixes a segfault when a thread exits (#3167)
- Remove 11 Hex dependencies, replacing Timex, phoenix_view, phoenix_html_helpers, uuidv7 and Joken with code of our own or Ecto's (#3168)
- Bump Elixir to 1.20.4 and Erlang to 29.1.2 (#2716, #3166)

### Fixed

- Hide device shared secrets from view-only members (#3052)
- Stop former members reaching a deleted org's devices (#3082)
- Scope the certificate authority edit page to its org (#3025)
- Fix cases where a logged in user could cause atom exhaustion (#2655)
- Redact the password hash (#2828)
- Reject firmware uploaded to the wrong product (#2907)
- Reject web addresses in user names during registration (#2919)
- Copy signing keys again when a device moves to another org (#3083)
- Fix several paths where memory grows and is never released (#2942)
- Fix runaway duplicate PubSub subscriptions and a memory leak (#2588)
- Stop caching a derived key for every shared-secret connect (#3095)
- Time out the device TLS handshake when PROXY protocol is off (#3096)
- Fix the device events stream never forwarding update progress (#2902)
- Use the same key names and types in all `firmware_update_progress` messages (#2801)
- Don't crash device join when `firmware_metadata` is nil (#2700)
- Don't crash the device page before a device reports its firmware (#3051)
- Fix four deletions that crashed on foreign keys (#3031)
- Stop long audit log descriptions from crashing their callers (#2923)
- Exclude soft deleted devices from product and org device counts (#2948)
- Don't mistake an unloaded `deployment_group` for a real one (#2987)
- Ignore deleted firmware when matching a device's firmware by UUID (#3101)
- Save the first connect code when adding a device (#3081)
- Return a 422 when an API device move fails (#3092)
- Fix the device audit log download (#3080)
- Count org admins when removing a user from any users page (#3084)
- Show the sign-in failure page when a Google name fails validation (#3085)
- Register CA certificates that have no Authority Key Identifier (#3115)
- Accept expired and not-yet-valid CA certificates when registering a CA, and say why ownership verification failed (#3146)
- Accept a self-signed device certificate that was uploaded for the device (#3184)
- Report why a device's certificate chain was refused, instead of logging the platform as unavailable (#3187)
- Take a deleted device out of its deployment group and disconnect it (#3153)
- Refuse to send an update to a device that is already updating, instead of crashing (#3173)
- Give devices fresh update attempts after an orchestrator penalty (#3154), and record the penalty and its audit together (#3156)
- Rerun the orchestrator when the normal queue is full and the priority queue has open slots (#3124)
- Check a workflow step before changing it, and change it atomically (#3159)
- Fix two partial writes when a device joins (#3155), and a deadlock when several devices join a deployment group at once (#3178)
- Keep firmware delta state consistent through builds, retries and timeouts (#3157), and don't queue file deletion for deltas that were never built (#3171)
- Fix the API device list's alarm filters (#3183)
- Return 422 when a changeset's only errors are nested (#3172)
- Return 404 for `/auth` paths that name no OAuth provider (#3170)
- Keep firmware metadata values that contain an equals sign (#3140)
- Show sizes over a TiB correctly, and keep JITP tags separate on the CA edit page (#3168)
- Fix a concurrency issue with the CLI session cache (#2779)
- Fix deployment group activity pagination (#2848)
- Fix the deployment group filter being reset (#2623, #2624)
- Fix network interface error handling (#2595, #2844)
- Fix the release creation function signature (#2538), the archive association on release creation (#2554), and the deployment group preload in the device API (#2553)
- Fix getting the user from the current scope (#2555)
- Fall back to the full firmware URL (#2572)
- Ignore extension events and messages when the extension isn't attached (#2583, #2661)
- Fix an error when a live socket reconnects (#2582)
- Don't crash telemetry on timeouts (#2563)
- Fix the device heartbeats function signature (#2652)
- Add missing foreign key indexes, and a test to catch new ones (#2559, #2560, #2562, #2565, #2567)
- `Mix` isn't available when running a release (#2737)
- Let the Option key compose characters in the device console (#3028)
- Make support script output panels unique per script (#2691)
- Fix duplicate HTML IDs (#2663)
- Fix device list overflow (#2773), and vertical overflow on the CA pages (#3116)
- Stop a removed list column from breaking user loading (#3073)
- Fix how the location setting menu button is hidden (#2986)
- Show the trash icon on the Remove metric button, and test for missing icons (#3118)
- Fix the Sentry source code path config (#2922, #2937)
- Docker build fixes (#2758)

### Dependencies

- **bandit**: 1.10.3 -> 1.14.0
- **canonical_tailwind**: 0.3.5 (new)
- **castore**: 1.0.17 -> 1.0.22
- **ch**: 0.7.1 -> 0.9.2
- **circular_buffer**: 1.0.0 -> 1.1.0
- **confuse**: 0.3.1 -> 0.4.0
- **contex**: 0.5.0 (removed)
- **credo**: 1.7.16 -> 1.7.19
- **crontab**: 1.2.0 (removed)
- **decimal**: 2.3.0 -> 3.2.0
- **dialyxir**: 1.4.7 -> 1.4.8
- **ecto**: 3.13.5 -> 3.14.2
- **ecto_ch**: 0.8.6 -> 0.11.1
- **ecto_sql**: 3.13.4 -> 3.14.0
- **esbuild**: 0.10.0 -> 0.10.1
- **ex_aws**: 2.6.1 -> 2.7.0
- **ex_json_schema**: 0.11.5 (new)
- **excoveralls**: 0.18.5 (removed)
- **finch**: 0.21.0 -> 0.24.0
- **floki**: 0.38.0 (removed)
- **flop**: 0.26.3 -> 0.29.1
- **gettext**: 0.26.2 -> 1.0.2
- **group**: 0.3.1 (new)
- **hackney**: 1.25.0 -> 4.8.5
- **hammer**: 7.1.0 -> 7.5.0
- **hlclock**: 1.0.0 (removed)
- **igniter**: 0.8.5 (new)
- **jason**: 1.4.4 -> 1.4.5
- **lazy_html**: 0.1.10 -> 0.1.13
- **live_flow**: 0.2.3 (new)
- **lucide**: 0.577.0 -> 1.61.0
- **mimic**: 2.3.0 -> 2.4.2
- **mint_web_socket**: 1.0.5 -> 1.0.6
- **mjml_eex**: 0.12.0 -> 0.13.0
- **msgpax**: 2.4.0 (new)
- **oban**: 2.20.3 -> 2.24.2
- **oban_met**: 1.0.6 -> 1.3.2
- **oban_web**: 2.11.8 -> 2.13.1
- **open_api_spex**: 3.22.2 -> 3.22.4
- **opentelemetry_exporter**: 1.10.0 -> 1.11.0
- **ordered_collections**: 0.3.3 (new)
- **phoenix**: 1.8.5 -> 1.8.16
- **phoenix_html_helpers**: 1.0.1 (removed)
- **phoenix_live_dashboard**: 0.8.7 -> 0.9.1
- **phoenix_live_reload**: 1.6.2 -> 1.7.0
- **phoenix_live_view**: 1.1.26 -> 1.2.13
- **phoenix_pubsub**: 2.2.0 -> 2.4.1
- **phoenix_test**: 0.9.1 -> 0.13.1
- **phoenix_view**: 2.0.4 (removed)
- **plug**: 1.19.1 -> 1.20.3
- **plug_attack**: 0.4.3 (new)
- **postgrex**: 0.22.0 -> 0.22.4
- **process_hub**: 0.5.0-beta -> 0.7.0
- **quokka**: 2.11.2 -> 2.13.1
- **req**: 0.5.17 -> 0.7.5
- **sentry**: 12.0.2 -> 14.0.0
- **spellweaver**: 0.1.5 -> 0.1.8
- **swoosh**: 1.22.1 -> 1.29.0
- **tailwind**: 0.4.1 -> 0.5.1
- **telemetry_metrics**: 1.1.0 -> 1.2.0
- **tidewave**: 0.9.1 (new)
- **timex**: 3.7.13 (removed)
- **tzdata**: 1.1.3 -> 1.2.2
- **uuidv7**: 1.0.0 (removed)

## v2.4.0

This release comes with the discovery of CVE-2026-28806. During routine development we noticed lacking authorization checks for device bulk actions. Investigating it we found that it did allow a user to take actions on devices outside of their organization by manipulating the client-side of the application. As part of this we also discovered an API endpoint that exposed an equivalent privilege escalation and ability to escape the scope.

If you run NervesHub for only your organization this issue may not affect you at all or would likely have low impact. It is privilege escalation and a tenancy violation. This is significantly more important to a multi-organization system such as NervesCloud. You should still update immediately since this may give unintended access to people in your organization.

The bulk action issue goes back to 2021 and is present in NervesHub 1.x as far back as bulk actions have existed. The API issue is more recent during a rework of the API endpoints. Details are in the CVE references.

Of course this has made us look very carefully at the structure of authorization and access in NervesHub. What we found was a lack of structure which increases the risk of introducing issues like this. In preparation for the CVE fixes we introduced a scoping mechanism to have a consistent way of passing around authorization scopes. This makes it more obvious when authorization is being checked and reduces the risk of introducing new issues. We have branches and PRs in the wings for enforcing authorization checks in LiveViews and API endpoints. Those should land shortly as well.

We take security very seriously. Finding a serious problem is never fun. Not finding it is significantly worse. This was discovered by us, fixed by us and released by us. We are thankful to the Erlang Ecosystem Foundation's CNA for their great help in the CVE process. If you discover flaws in your Elixir project we highly encourage you to learn the correct process and the EEF CNA will help you through it.

### Themes

- **New UI Completion**: Removed old UI entirely, implemented remaining pages in the new design
- **Deployment Releases**: Improved release management significantly with new releases concept
- **Sentry Improvements**: Upgraded to Sentry 12, added opt-in logging and tracing support
- **Lucide Icons**: Added support for Lucide icon set
- **Device Network Info**: Store and display device network interface data, still needs work in `nerves_hub_link`
- **Code Quality**: Enforced Credo in CI, consolidated tests, removed dead code

### Added

- Add support for Lucide icons (#2524)
- Allow for Sentry tracing to be enabled, disabled by default (#2525)
- Support Sentry Logging as opt-in (#2522)
- Rollout options for deployments (#2441)
- Store device network interface data (#2437)
- Add default org and product when user registers (#2475)
- Add support for a 400 HTTP error page (#2471)
- Add a Signing Key format validation (#2511)
- Basic responsive web UI (#2517)

### Changed

- Move to using a `current_release` association on `DeploymentGroup` (#2490)
- Implement the rest of the new UI, basic edition (#2439)
- Move Account Tokens to `/account` and to the new UI (#2493)
- Remove new_ui config and ui switcher (#2488)
- Remove JS and CSS used by the old UI (#2494)
- Remove UI switch from the bad old days (#2456)
- Consolidate and remove duplicated UI tests (#2497)
- Firmware connected to Releases can't be deleted (#2462)
- Deployment Release improvements (#2453)
- Speed up Deployment Group queries which include device and release counts (#2485)
- When matching deployment groups with a device, prioritize matching tags (#2435)
- Filter out already running Orchestrators (#2470)
- Address an issue where all Orchestrators might be already running (#2474)
- Don't report Orchestrator `:already_started` errors (#2520)
- After updating a Deployment Group, preload the Firmware for later use (#2472)
- Update the various Firmware lists and drop downs when new Firmware is available (#2463)
- Stream firmware to file when updating (#2450)
- Reuse the tmp firmware file created by LiveView.Upload (#2500)
- Clean up after creating firmware deltas (#2442)
- Remove unused files in delta generation (#2446)
- Return `{:ok, delta}` if a delta already exists (#2481)
- Change orgs view to make it more obvious that products are shown (#2455)
- Only show Firmware flashes when viewing the Firmware list page (#2519)
- Move to using Phoenix Scopes for better auth organization (#2515)
- Fully embrace Phoenix layouts (#2521)
- Move the sidebar/no-sidebar layouts to their own heex files (#2526)
- Support alternative 'alive' http paths (#2527)
- Removed some unused code (thanks new Elixir compiler!) (#2530)
- Only fetch Org and Product if the user is logged in (#2531)
- Remove `handle_events` we don't use in the UI
- Disable the bulk action checkboxes if not authorized for `device:update`
- Use a decorator to reuse authorization logic
- Use the `current_scope` in all bulk action context calls
- Its better to unregister completed uploads vs cancelling (#2508)
- Switch to `Repo.transact` (#2467)
- Oban doesn't need its own Repo (#2464)
- Remove one last `ObanRepo` reference (#2503)
- Use more tmp dirs in tests, and use Briefly for delta generation (#2502)
- Use `:monotonic` with the unique integers we generate in our fixtures (#2504)
- Enforce Credo code quality (#2443)
- Make user auth play nice with Credo update (#2448)
- Use `get_field` when updating a deployment's status (#2452)
- Use updated Phoenix error page configs (#2478)
- Relax the regex for FWUP metadata parsing (#2459)
- Make sure the Orchestrator is notified when devices are added to it (#2461)
- Handle `UserSocket` auth token missing user cases (#2465)
- Show an error message if the location data sent by a device is invalid (#2473)
- Log when an empty message is received by `Extensions.LocalShell` (#2518)
- Log an error if `Connections.device_disconnected` returns an error (#2484)
- Add `join_ref`s to Channel messages missing a `join_ref` (#2506)
- Pin Phoenix to 1.8.2 to allow console channel to work (#2505)
- Update all Node deps, resolves a security warning with semver (#2510)
- Add `deployment_group_id` index to `deployment_releases` (#2483)
- Add some extra tests for Orchestrator Registration (#2479)
- Bump Elixir to 1.19.5 and OTP 28 (#2469)

### Fixed

- Fix CVE-2026-28806 by introducing scoped authorization for device bulk actions and API endpoints.
- Add access and permission checks to Device list bulk actions
- Address an issue with the Device API plug not scoping to the user
- Empty form recovery shouldn't show an error message
- Fix issue where device API listing failed due to missing preload (#2514)
- The Devices endpoint doesn't have access to verified routes (#2523)
- Fix 400 API errors, and improve the Device code API action (#2529)
- Use the correct error HTML view for the Devices endpoint (#2516)
- Fix a very hidden race condition related to finding devices to be updated (#2468)
- Fix matching device to deployment groups under specific conditions (#2436)
- Fix a pill overflow in deployment group firmware version (#2507)
- Fix clickable area of product in orgs list (#2454)
- Fix edit user button and a couple inefficient page-refresh nav links (#2451)
- Fix an error related to a password being nil (#2489)
- Fix a little Elixir warning with an old migration (#2492)
- Fixed the naming of the signing key tests file (#2477)
- Ignore `handle_async` result calls that bubble up to the live view (#2512)
- Update FWUP due to a broken zlib download (#2460)
- Update package.lock from recent asset changes (#2501)

### Dependencies

- **bandit**: 1.8.0 -> 1.10.3
- **briefly**: 0.5.1 (new)
- **castore**: 1.0.15 -> 1.0.17
- **ch**: 0.5.6 -> 0.7.1
- **confuse**: 0.2.1 -> 0.3.1
- **credo**: 1.7.13 -> 1.7.16
- **ecto**: 3.13.3 -> 3.13.5
- **ecto_ch**: 0.8.2 -> 0.8.6
- **ecto_sql**: 3.13.2 -> 3.13.4
- **ex_aws**: 2.5.11 -> 2.6.1
- **ex_aws_s3**: 2.5.8 -> 2.5.9
- **expo**: 1.1.0 -> 1.1.1
- **finch**: 0.20.0 -> 0.21.0
- **lucide**: 0.577.0 (new)
- **oban**: 2.20.1 -> 2.20.3
- **oban_met**: 1.0.3 -> 1.0.6
- **oban_web**: 2.11.4 -> 2.11.8
- **open_api_spex**: 3.22.0 -> 3.22.2
- **opentelemetry**: 1.6.0 -> 1.7.0
- **opentelemetry_api**: 1.4.1 -> 1.5.0
- **opentelemetry_exporter**: 1.9.0 -> 1.10.0
- **phoenix**: 1.8.1 -> 1.8.5
- **phoenix_ecto**: 4.6.5 -> 4.7.0
- **phoenix_live_view**: 1.1.13 -> 1.1.26
- **phoenix_test**: 0.8.1 -> 0.9.1
- **postgrex**: 0.21.1 -> 0.22.0
- **process_hub**: 0.3.3-alpha -> 0.5.0-beta
- **req**: 0.5.17 (new)
- **sentry**: 11.0.4 -> 12.0.2
- **slipstream**: 1.2.0 -> 1.2.2
- **slugify**: 1.3.1 (new)
- **swoosh**: 1.19.8 -> 1.22.1
- **tesla**: 1.14.1 -> 1.16.0
- **unzip**: 0.12.0 -> 0.13.0

## v2.3.0

### Themes

- **Extensions System**: Device channel extensions for health monitoring, logging, and local shell
- **Firmware Delta Updates**: Delta generation, delivery, tracking, and bandwidth savings
- **New UI**: Complete UI overhaul for devices, deployments, firmware and more
- **Deployment Orchestrator**: New orchestrator with better and more consistent behavior
- **Device Filtering**: Enhanced filtering by health metrics, deployment, tags, and update status
- **Device Connections & Performance**: Connection management, PubSub fastlaning, and query optimization
- **Support Scripts**: Script execution, tagging, tracking, and management
- **Device Priority & Pinning**: Device organization and prioritization
- **Health & Metrics**: Device health reporting, custom metrics, and chart improvements
- **Firmware Validation**: Tracking validation status and auto-revert detection
- **Authentication & Security**: Google login, token management revamp, and role-based permissions
- **Audit Logging**: Improved audit trail logging
- **Console Improvements**: Theater mode, upload notifications, and LiveView hooks
- **Deployment Groups**: Bulk operations, validation improvements, and form recovery
- **Performance & Scalability**: jemalloc, async loading, streaming queries, and batch operations
- **Telemetry & Monitoring**: Health checks, LiveDashboard metrics, Oban web, and OpenTelemetry
- **Device Location**: Custom location support and tracking
- **LiveView & Form Recovery**: Recoverable forms during connection issues
- **Code Quality & Tooling**: Quokka linting, Credo, spell checking, and Dialyzer in CI
- **Release History**: Track and display release history

### Added

- New UI for large parts of NervesHub
- Add a way to extend DeviceChannel functionality via Extensions (#1479)
- Hide disabled extensions in the UI (#1654)
- Check device api version before requesting extensions (#1668)
- Add filtering devices based on Health extension metrics
- Track release history (#2404)
- Add devices online/offline to org and product views (#2402)
- Add a new interactive Local Shell extension (#2378)
- Add preparation step for orchestrator doing firmware deltas (#2262)
- Add a firmware validation filter when checking which devices are available for updating (#2369)
- Support log event exclusions (#2361)
- Org settings: Firmware proxy URL (#2354)
- Add `Connected` and `Last Seen` to the Devices General Info box (#2347)
- Enable delta updates for new deployments (#2345)
- Track a device's firmware validation status, and if an auto-revert was detected (#2314)
- Implement logging of transfer savings from deltas with Postgres (#2295)
- Enable metrics in Phoenix LiveDashboard (#2385)
- Add Healthcheck Endpoint for Service Monitoring (#2248)
- Add information about available deltas to deployment summary (#2139)
- Enable firmware delta delivery (#2090)
- Device priority updates (#2103)
- Add tags to scripts (#2117)
- Support Devices sending log messages via a new Logging extension (#2080)
- Add support for Google login (#2061)
- Show users currently watching device page (#1947)
- Add a theater mode, pseudo-fullscreen to console (#1977)
- Filter devices without deployment (#1951)
- Pinned devices (#1897)
- Add device metric filtering support to the new UI (#1924)
- Add deployment filter for devices (#1914)
- Very basic health status report for device (#1805)
- Create audit log when archive is sent to device (#1847)
- Add support for clear and update deployment broadcasts (#1864)
- Add support for a custom defined device location (#1848)
- Save the device location to `DeviceConnection.metadata` (#1850)
- Track who created or edited script (#1838)
- Custom metrics when viewing device (#1804)
- Add fancy progress bar for devices list (#1791)
- Add Oban web for server introspection (#1774)
- Allow for custom `Archive` file size upload limits (#1754)
- Allow for the firmware file size limit to be configurable (#1746)
- Add a type to the `AuditLog` schema (#1730)
- Bulk move devices to deployment (#1718)
- Set deployment when viewing device (#1726)
- Add Priority Queue for deployment groups, allowing devices in a version range earlier updates (#2413)
- Add Releases tab to group release logic (#2424)

### Changed

- Change device field Uptime to Connected For (#2415)
- Don't retry delta generation that will always fail (#2414)
- Replace Scrivener with Flop for pagination (#1656)
- Improve pagers (#1664)
- Make device list refresh in a live but safe way (#2260)
- Use scripts plumbing for connecting code (#2399)
- A bundle of health chart improvements (#2389)
- Make devices index view much faster by deferring filter loading (#2390)
- Make scripts endpoint consistent with api by taking name instead of id (#2398)
- Guard against the 'connection issue' flash not closing upon reconnection (#2383)
- A better Device tab UI experience when there is latency (#2382)
- Remove controller and live view param whitelisting (#2381)
- Deployment Group validations improvements + live socket form recovery (#2380)
- Recoverable forms for Support Scripts and Device settings (#2379)
- Switch all Product nested UIs to the updated design (#2374)
- Improve how device metadata is displayed (#2371)
- Encapsulate logic related to resetting update attempts into a changeset function (#2368)
- Scope by product when getting update stats for deployment (#2366)
- Scope Firmware queries by `product_id` (#2365)
- Make sure calls to fetch Firmware are scoped by Product ID (#2364)
- Use `System.monotonic_time/1` for quick interval calculations (#2363)
- Quokka autosort defstruct and schema (#2324)
- Switch from `phx-change` to `phx-click` (#2349)
- Use "true"/"false" instead of "on"/"off" (Phoenix convention) (#2348)
- Remove the default form "manual update" submit button (#2344)
- Remove unused functions related to checking if a device is online (#2338)
- Encapsulate device communications into a new module, `DeviceLink` (#2331)
- Move device connection pubsub updates to the `Connections` context (#2336)
- Reflect changes from how Link communicates firmware validation (#2335)
- Make sure env is empty when using `System.cmd` (#2333)
- Remove the need to `decode!` all payloads for device heartbeats (#2329)
- A small optimization to `Devices.update_attempted/2` (#2326)
- Update the Phoenix Socket topic mappings (fixes a fastlaning issue) (#2325)
- Smart Device PubSub fastlaning (#2297)
- Quokka single node fixups (#2321)
- Quokka pipe fixups (#2320)
- Quokka config and deprecation fixups (#2319)
- Don't run Oban jobs on device nodes (#2312)
- Quokka block fixups (#2318)
- Run Oban migrations (bump to v13) (#2294)
- Only update the target firmware file with deltas that are smaller (#2308)
- Adding `apt-get upgrade` eliminates hundreds of CVE warnings (#2311)
- Introduce Quokka for automatic lint fixes (defs and line lengths only) (#2293)
- Update the delta file name on upload (#2305)
- Refactor complex macros in NervesHubWeb module (#2298)
- Changes the alarms to list vertically (#2300)
- Remove default subscriptions setup when a device connects (#2296)
- Use jemalloc for our memory allocation (#2265)
- Rework health-check endpoint, spec, and tests (#2292)
- Use `:zip` and `Plug.Upload.random_file/1` where appropriate (#2291)
- Match deployments to devices with nil tags (#2244)
- Improve the logging for duplicate device identifier connection errors (#2285)
- Device filter inflight (#2261)
- Support TLS Version as an Option within SMTP (#2268)
- Improve SSL certificate logging (#2284)
- Relax user role for device event channel (#2279)
- Track firmware delta generation in more detail (#2235)
- Add missing Actor index to Audit Logs table (#2256)
- Add an external device channel for device/firmware updates (#2217)
- Reinstate setting deployment groups on device connect, tests (#2220)
- Remove sentry report on harmless missing source firmware (#2218)
- Increase test coverage for ManagedDeployments, add excoveralls (#2216)
- Reduce the Ecto config we pass to Libcluster (#2215)
- Safer delta updates (#2179)
- Cleanup NervesHub.ManagedDeployments (#2211)
- `spellweaver` wants to know what `bun` to use (#2204)
- Update `libcluster_postgres` and its new simplified config (#2205)
- Stream devices query when creating CSV (#2187)
- Catch invalid version condition errors (#2200)
- Don't send `Unhandled handle_in message` to Sentry (#2201)
- Set a default table engine suited for hosted Clickhouse installs (#2199)
- Add a logout button and some docs (#2197)
- Send 503 status when running script and device is unreachable (#2188)
- Don't close batch-update selects when LiveView updates (#2185)
- Device penalty box revisions (#2158)
- Ensure device priority update tooltip doesn't overlap location map (#2172)
- Reload device after updating extensions (#2173)
- Allow `ScriptController.send/2` to accept a string or integer `timeout` param (#2171)
- Check for delta updates based on deployment group, not product (#2163)
- Allow firmware uploads from products named with spaces (#2157)
- Revise device index pagination (#2148)
- Improve responsiveness for top bar (#2147)
- Remove the progress bar effect when a deployment is paused (#2142)
- Add alias mix check to run various CI checks (#2135)
- Remove need for node and NPM using spellweaver (#2137)
- Set consistent order for products on landing page (#2138)
- Increase DB timeout when mass moving devices in and out of deployment groups (#2130)
- Don't require tags when updating deployment group, changeset refactor (#2107)
- Increase script runner timeout to 30s (#2133)
- Derive certificate URL param from schema (#2115)
- Ignore update on dropdowns in device detail view (#2111)
- Update pre-generated account (#2105)
- Fixes to device logging processing (#2100)
- Use the `OrchestratorRegistration` GenServer for monitoring (#2099)
- Add the `DeviceHealthTruncation` cron back (#2098)
- Handle user presence tracking failing (#2070)
- Monitor deployment processes in worker and report to Sentry (#2085)
- Reinstate script controller API endpoint (#2096)
- Correct our use of  `fill="currentColor"` (#2094)
- Ignore test dir when spell-checking (#2087)
- Add confirming online status with the tracker on device join (#2089)
- Change dev config to match peer verification for prod (#2091)
- Scroll pinned-device tags when there are too many (#2071)
- Use the `citext` column type for a users email (#2077)
- Show a spinner when a Support Script is running (#2079)
- Remove the old OpenAPI spec (#2074)
- Add new templates and LiveViews to build out the product and org UI (#2066)
- Add filtering sidebar component (#2062)
- OrgUser API improvements (#2063)
- A refreshed login experience, with improvements (#2048)
- Don't clean up the async assign on the console tab (#2056)
- OpenAPI spec improvements (#2057)
- Ignore the Dialyzer dir (#2060)
- Show name of user when hovering over initials while viewing device (#2055)
- Add spell check (#2059)
- Use `Phoenix.Param` for cleaner URL generation (#2050)
- Load the device list async, for a better and faster UX (#2038)
- Remove `phoenix_view` elements from the API (#2030)
- Run dialyzer in GH actions, fix dialyzer warnings (#2042)
- Relax null constraint on user_tokens.old_token (#2041)
- Ensure User Token V1 continues to work for now (#2040)
- Remove unneeded :base62 lib  (#2039)
- A revamp of our user token storage and management (#2024)
- UI fixups (#2037)
- Update `esbuild` and the js target it compiles to (#2034)
- Empty state UI tweaks (plus a button fix) (#2033)
- Remove `live_toast` and just use standard flashes (#2029)
- Increase timeouts for device connection updates and deletes (#2032)
- Remove toast cruft (#2031)
- Manual Deployment Recollect (#1970)
- Use hooks instead of LiveComponents (#2026)
- Support device index table row links in webkit (#2025)
- Expand new UI device tests (#2018)
- Default to sorting deployment groups by name while viewing DeploymentGroups.Index (#2022)
- Remove old orchestrator supervisor from application tree (#2020)
- Remove the old orchestrator (#2013)
- Update Phoenix JS dependencies (#2019)
- Improved function naming for toggling automatic updates (#2014)
- Only include specified device in presence stream (#2015)
- Allow the old UI to continue to enable and disable firmware updates when viewing a device (#2010)
- Add proper assigns to DeviceDetailsPage, ensure firmware is loaded on deployment group (#2009)
- Use the max possible jitter when cleaning stale connections (#2003)
- Improve the support script output (#1996)
- Use seconds for the heartbeat interval jitter (#1993)
- Incorporate a random jitter into the device heartbeat (#1992)
- Telemetry for stale connection clean up count (#1991)
- Reduce some of the work the heartbeat needs to do (#1990)
- Filter deployment groups by name (#1978)
- Make sure 'skip queue' firmware update message are sent to devices (#1985)
- Remove padding and box around the console (#1976)
- Cache the `product_id` in the `DeviceConnection` (#1973)
- Reduce font size in console to prevent wrap (#1975)
- Migrate old Deployment audit logs to reference DeploymentGroup (#1969)
- Order Deployments in the various dropdowns (#1966)
- Improve firmware update button on the Device show page (#1965)
- Managed Deployments: Groups and Releases (#1653)
- Backport device_connection indexes, sort when deleting them so index is used (#1964)
- Redirect to newly created deployment (#1963)
- Add the deployment version constraint to the deployments list (#1962)
- Show a toast notification when a console upload starts and finishes (#1950)
- Update Elixir, OTP, Ubuntu, and other CI bits (#1953)
- Address some Dialyzer and Credo warnings (#1941)
- Also check if the product has the health extension enabled (#1940)
- Use the new deployments orchestrator by default (#1922)
- Ensure available deployments match selected devices architecture and platform when batch-updating (#1912)
- Capture support script timeouts (#1923)
- Ignore logging for web requests from the Sentry uptime bot (#1919)
- Run one deployment orchestrator per deployment per cluster (#1865)
- Reinstate deployment version check when device connects (#1918)
- Switch to showing (and sorting) on a devices last connection `established_at` datetime (#1898)
- New UI: Remove the chat from the console (#1900)
- Comment out `recalculation_type` (#1901)
- Cleanly close the device connection during channel tests (#1902)
- Add some missing logic for the "No archive configured" label (#1899)
- Cleanly close sockets in tests (#1895)
- Return a device when calling `Deployments.verify_deployment_membership/1` (#1894)
- `DeviceChannel` should ignore messages but not create Sentry errors (#1892)
- Remove unused heartbeat `handle_info` (#1891)
- Allow for the main DB pool to have a customized pool count (#1888)
- Be intentional with the messages we send to devices (#1880)
- Make sure all health reports are deleted when a device is destroyed (#1878)
- Address a few small credo and dialyzer warnings (#1879)
- Tooltip improvements (#1874)
- Track the link api version in the connection metadata (#1875)
- Remove a remnant of the old `DeviceLink` (#1870)
- Improvements to the 'updating' header on the deployments summary tab (#1868)
- Handle cases where, upon connection, we know the device is already updating (#1869)
- Remove the need to store the devices deployment in the `DeviceChannel` (#1860)
- Enrich the Sentry context with basic user info (#1858)
- Standardize loading a device for the device show page (#1861)
- Add some of the firmware UUID to the select box (#1859)
- Device Cert Auth: Don't fetch data if we don't need it (#1849)
- Dialyzer and credo fixes (#1831)
- Health Report: Only store metadata directly from the device (#1844)
- Broadcast that a device has been updated when setting and clearing deployment (#1846)
- New UI: Allow deletion of scripts (#1845)
- Adjust device_connections worker frequency, increase timeout when deleting in batches (#1839)
- Prefer UNION instead of OR when querying audit_logs when viewing device (#1842)
- Reduce queries made during device socket connection (#1837)
- New UI: Speed up the loading of the device and deployment page tabs (#1833)
- New UI: Enabled and fixed all device bulk actions (#1832)
- Fixes for the New UI org/product list page (#1830)
- New UI: Add support for creating deployments (#1829)
- Remove the need to get a connection before updating it (#1835)
- Remove audit and logger statement from extensions request check (#1828)
- Pass date column to to_string instead of schema (#1827)
- Various fixes found by Dialyzer (#1825)
- Ensure deployments devices are nilified on deletion (#1761)
- Remove old `device_connections` in worker, remove connection state stored on `device` (#1807)
- New UI: Use the consistent buttons on the device show page (#1823)
- Remove a noisy log line (#1822)
- New UI: Consistently style buttons and button links (#1818)
- New UI: Improve the readability of the device list progress bar (#1814)
- Add audit logs when creating or updating script (#1815)
- Add sidebar link for org in org/product menu (#1817)
- New UI: Alignment improvements, and allow entire table cells to be clickable (#1813)
- Handle different metrics cases (cpu temp and usage) (#1810)
- Don't show a link to the archive if there is no archive (#1811)
- New UI: Deployments Time! (#1806)
- Allow unprovisioned devices to set deployments (#1767)
- Move all audit logging to templates (#1709)
- New UI: Product settings (#1802)
- New UI: Support Scripts (#1801)
- New UI some tweaks along the way (#1798)
- New UI: Support Archives (#1797)
- Change use of CPU metrics in health indicator (#1803)
- New UI: Add support for "Add Device" (#1792)
- Correct the file size plug regex (#1790)
- New UI: Firmwares - Part 1 (#1785)
- New UI: Device page - Part 5 - Getting close (#1780)
- New UI: Device page - Part 4 (#1777)
- Rework console.js into LiveView Hook for UI 2.0, organize app.js and existing hooks (#1776)
- New UI : Device page improvements - part 3 (#1772)
- New UI : Device details metrics (#1771)
- New UI working device location (#1770)
- Tiny new UI fixes (#1769)
- Some fully working device pages (#1766)
- New UI Device page - part 1 (#1762)
- Make it clear device has no active alarms (#1765)
- New UI tweaks (#1759)
- Refresh device-related assigns when receiving connection online message, replace `mox` with `mimic` (#1738)
- Allow devices to have empty firmware when checking for deployments (#1749)
- A small device header simplification (#1755)
- Mix task best practises (#1756)
- The `Credo` experiment (#1740)
- Clean stale `DeviceConnection`s (#1747)
- Make orchestrator and resolve_update respect deployment.is_active (#1743)
- Exclude deleted devices from Deployment device counts (#1735)
- `Deployments` context specs (and some improvements) (#1733)
- Relax restrictions when querying for eligible deployments (#1736)
- Create audit logs when setting deployment (#1737)
- Move some Deployment info around (#1732)
- A small `Remove from Deployment` UI tweak (#1729)
- Improve device buttons (#1731)
- Bring back deployment device matching when a device connects (#1720)
- Fetch the signing salt for the web socket connections from the config (#1721)
- Make sure the latest connection is loaded (#1719)
- Rename function for broadcasting extension events (#1717)

### Fixed

- Fix device pager not paging back to page 1 (#1663)
- Only take into account a device's latest connection when processing online and offline counts for products and orgs (#2412)
- Fix device index refresh list callback (#2411)
- Fix expiring inflight updates on device connect (#2410)
- Fix script and device pagination (#2400)
- Fix deployment group tags being merged when editing settings (#2397)
- Fix registration problems where people's names are called invalid (#2377)
- Fix `push-available-update`, and add some tests for the future (#2370)
- Fix a Postgres error when Google profile pic URLs are super long (#2367)
- Fix a SMTP TLS setting that broke the ability to send emails when no TLS version is specified (#2362)
- Correct a function pattern match (#2355)
- Fix the ability to send manual delta updates, and add a test (#2343)
- Fix a bug with product ordering changing when loading `/orgs` (#2339)
- Fix local firmware upload path metadata (#2334)
- Fix the deployment progress progress bar html/css (#2332)
- Fix how manual device location is updated (#2328)
- Fix visual issue with rounded corners on pinned devices table (#2177)
- Fix rendering tags with invalid deployment group params so errors display properly (#2203)
- Fix firmware uploads from API (#2198)
- Fix LiveView warning when uploading device certificates, rehydrate state properly (#2280)
- Fix device status updates while viewing device index (#2178)
- Fix Audit Logs pagination on Device pages (#2257)
- Handle error when creating deltas (#2243)
- Fix deleting and destroying devices in new UI (#2150)
- Fix device certificate management in new UI (#2238)
- Firmware UUIDs are unique to products (#2233)
- Default deployment_group.delta_updates_enabled to false in tests to reflect the default changeset value (#2164)
- Fix filtering devices by tags (#2149)
- Fix metrics time frame not updating when clicking buttons (#2146)
- Fix device details deployment groups layout (#2144)
- Handle improperly formatted API tokens (#2132)
- Fix broken certificate download in new UI (#2109)
- Fix scripts index API endpoint (#2097)
- Fix regression in CLI by reverting API paths for deployments (#2067)
- Fix event name for delete deployment button (#2084)
- Fix firmware install count column when viewing firmwares (#2086)
- Fix flaky managed deployment test (#2088)
- Fix pure text emails (#2073)
- Fix a visual bug where the progress bar was slightly padded (#2065)
- Fix filtering by platform in new UI (#2044)
- Fix incorrect Dialyzer caching (#2049)
- Fixes found after a deploy (#2035)
- Fix moving devices to deployment group while viewing devices index (#2027)
- Fix how device health is updated in the UI (#2000)
- Fix an assigns check in the console component (#2002)
- Fix date comparison when checking certificate status (#2001)
- Fix bug from rebase that was sending extension requests when it shouldn't be (#1967)
- Fix incorrect Firmware UUID shown in firmwares list (#1949)
- Fix console drag-and-drop uploads (#1946)
- Fix a bug with how we were filtering on connection type (#1932)
- Fix starting scripts from API endpoint (#1937)
- Bug fixes from recent PRs (#1928)
- Don't let users with view role update settings or delete devices (#1889)
- Fix an extensions bug related to channels not sharing assigns (#1843)
- Fix: New devices connecting shouldn't cause extension errors (#1834)
- Don't show the metrics last updated time if it is nil (#1826)
- Fix the Dashboard map query and filtering (#1824)
- Stop the `updating` label from messing with the table column (#1821)
- New UI: Fix device counts for deployments (#1812)
- Fix refresh of dynamic templates (#1786)
- New UI: Fix the console resizing logic (#1779)
- New UI: JS hook fixes (#1778)
- Fix a function signature call which recently changed (#1745)
- Fix: Duplicate html tag ids on the Devices list page (#1757)
- Fix a case statement in `NewUI.DeviceLocation` (#1857)
- Make sure firmware is selected when processing `push-update` (#1863)
- Correctly show device updates status (#1952)
- Fix some test imports (#1974)
- Fix issues found by Elixir 1.20 RC (#2428)

### Dependencies

- **bandit**: 1.6.0 -> 1.8.0
- **bcrypt_elixir**: 3.2.0 -> 3.3.2
- **bun**: 1.5.1
- **bunt**: 1.0.0
- **castore**: 1.0.8 -> 1.0.15
- **cc_precompiler**: 0.1.11
- **certifi**: 2.12.0 -> 2.15.0
- **ch**: 0.5.6
- **circular_buffer**: 0.4.1 -> 1.0.0
- **comeonin**: 5.5.0 -> 5.5.1
- **confuse**: 0.2.1
- **crontab**: 1.1.14 -> 1.2.0
- **credo**: 1.7.13
- **dialyxir**: 1.4.3 -> 1.4.7
- **ecto**: 3.12.3 -> 3.13.3
- **ecto_ch**: 0.8.2
- **ecto_psql_extras**: 0.8.1 -> 0.8.8
- **ecto_sql**: 3.12.0 -> 3.13.2
- **elixir_make**: 0.9.0
- **esbuild**: 0.10.0
- **ex_aws**: 2.5.5 -> 2.5.11
- **ex_aws_s3**: 2.5.3 -> 2.5.8
- **excoveralls**: 0.18.5
- **expo**: 0.5.2 -> 1.1.0
- **file_system**: 1.1.1
- **fine**: 0.1.4
- **finch**: 0.20.0
- **floki**: 0.36.2 -> 0.38.0
- **flop**: 0.26.3
- **gettext**: 0.24.0 -> 0.26.2
- **ham**: 0.3.2
- **hammer**: 7.1.0
- **hash_ring**: 0.4.2
- **lazy_html**: 0.1.8
- **libcluster**: 3.5.0
- **libcluster_postgres**: 0.2.0
- **libgraph**: 0.16.0
- **mix_unused**: 0.4.1
- **mjml**: 4.0.0
- **mjml_eex**: 0.12.0
- **nimble_parsec**: 1.4.2
- **nstandard**: 0.1.1
- **number**: 1.0.5
- **oauth2**: 2.1.0
- **oban**: 2.20.1
- **oban_met**: 1.0.3
- **oban_web**: 2.11.4
- **open_api_spex**: 3.22.0
- **open_telemetry_decorator**: 1.5.10
- **opentelemetry**: 1.6.0
- **opentelemetry_api**: 1.4.1
- **opentelemetry_bandit**: 0.3.0
- **opentelemetry_exporter**: 1.9.0
- **opentelemetry_phoenix**: 2.0.1
- **phoenix**: 1.7.14 -> 1.8.1
- **phoenix_ecto**: 4.6.2 -> 4.6.5
- **phoenix_html**: 3.3.4 -> 4.3.0
- **phoenix_live_dashboard**: 0.8.5 -> 0.8.7
- **phoenix_live_reload**: 1.6.1
- **phoenix_live_view**: 0.20.17 -> 1.1.13
- **phoenix_test**: 0.8.1
- **plug**: 1.16.1 -> 1.18.1
- **postgrex**: 0.19.2 -> 0.21.1
- **process_hub**: 0.3.3-alpha
- **quokka**: 2.11.2
- **rustler_precompiled**: 0.7.3
- **sentry**: 10.7.1 -> 11.0.4
- **sizeable**: 1.0.2
- **slipstream**: 1.1.2 -> 1.2.0
- **spellweaver**: 0.1.5
- **swoosh**: 1.17.1 -> 1.19.8
- **tailwind**: 0.4.0
- **telemetry_metrics**: 0.6.2 -> 1.1.0
- **telemetry_metrics_statsd**: 0.7.0 -> 0.7.2
- **tesla**: 1.14.1
- **ueberauth**: 0.10.8
- **ueberauth_google**: 0.12.1
- **unzip**: 0.12.0
- **tzdata**: 1.0.0 -> 1.1.3
- **x509**: 0.8.9 -> 0.9.2

## v2.2.0

Version was used in a tag but not released. Skipped.

## v2.1.0

### Added

- Add the oban integration to Sentry (#1543)
- Add container version tagging (#1549)
- Add device count and estimated device count for Deployment views (#1517)
- Use Chart.js for metrics (#1523)
- Add task for generating randomized device metrics (#1564)
- Add support for a release id for Sentry (#1568)
- Add option for showing updated devices on the map (#1592)
- Clear inflight updates for unhealthy devices (#1620)
- Show helpful message when uploading duplicate firmware (#1627)
- Add support for filtering devices on alarms (#1628)
- Have the calculator use Oban (#1639)
- Save device connection data over time (#1572)
- Add support for OpenTelemetry tracing (#1612)
- Show current alarms on device page (#1648)
- World Map clustering (#1619)

## Changed

- Device channel cleanups (#1546)
- Increase the Repo queue_target (#1545)
- Fix dialyzer warning about use of map where each would do (#1550)
- Use the Endpoint from the socket (#1558)
- Sentry integration tweaks (#1560)
- Remove the NodeReporter metrics logger (#1563)
- Only render connection tooltip when timestamp is present (#1565)
- Logger improvements (foundations) (#1556)
- Allow errors and warnings in test env (#1561)
- Separate logging from metrics (#1571)
- Allow the socket drainer to be configured at runtime (#1577)
- Use the endpoint from the socket (#1579)
- Reintroduce missing custom metrics and metadata to device page (#1578)
- Add y-scale start number as chart parameter (#1580)
- Metrics charts improvements (#1581)
- Only broadcast on terminate/2 if the channel is joined (#1586)
- Display selected option when moving device(s) to other product (#1591)
- Add firmware delta generation back in (#1582)
- Order platform dropdown + add unknown platform as selection (#1599)
- Group by deployment id when counting devices for deployments (#1600)
- Disable console button when device console is not available (#1605)
- Batch insert device metrics (#1613)
- Optimize the queries needed for Accounts.list_org_keys (#1614)
- Increase the Orchestrator timer, and add a jitter (#1615)
- Remove an extra Deployment preload during after_join (#1618)
- Allow publishing docker images from PR (#1626)
- Use PRs HEAD sha for tagging images (#1637)
- Use PR number when looking for publish commit message (#1638)

### Fixed

- Some minor dialyzer fixes (#1553)
- Update mix.exs Elixir version to match .tool-versions (#1621)
- Use the correct endpoint for pubsub broadcasts (#1634)
- Fix an unreachable with/else code path (#1642)
- Use the full module reference for some @specs (#1645)
- Change health section to not show boxes for non-reported default values (#1651)

### Dependencies
- **castore**: 1.0.8 -> 1.0.10
- **ex_aws_s3**: 2.5.3 -> 2.5.5
- **dialyxir**: 1.4.3 -> 1.4.5
- **bcrypt_elixir**: 3.1.0 -> 3.2.0
- **comeonin**: 5.4.0 -> 5.5.0
- **swoosh**: 1.17.1 -> 1.17.3
- **slipstream**: 1.1.1 -> 1.1.2
- **telemetry_metrics_statsd**: 0.7.0 -> 0.7.1
- **ecto**: 3.12.3 -> 3.12.4
- **ecto_sql**: 3.12.0 -> 3.12.1
- **telemetry_metrics**: 0.6.2 -> 1.0.0
- **ecto_psql_extras**: 0.8.1 -> 0.8.2
- **ex_aws**: 2.5.5 -> 2.5.7
- **x509**: 0.8.9 -> 0.8.10
- **postgrex**: 0.19.1 -> 0.19.3
- **floki**: 0.36.2 -> 0.36.3
- **crontab**: 1.1.13 -> 1.1.14
- **sentry**: 10.7.1 -> 10.8.0
- **phoenix_ecto**: 4.6.2 -> 4.6.3
- **gettext**: 0.24.0 -> 0.26.2
- **phoenix_live_dashboard**: 0.8.4 -> 0.8.5
- **bandit**: 1.5.7 -> 1.6.0
- **opentelemetry_bandit**: 0.2.0-rc.1 -> 0.2.0
- **opentelemetry_phoenix**: 2.0.0-rc.1 -> 2.0.0
- **open_telemetry_decorator**: 1.5.7 -> 1.5.8

From `assets/`:
- **webpack**: 5.45.1 -> 5.95.0
- **braces**: 3.0.2 -> 3.0.3

## v2.0.0

Trying to create a Changelog from the previous tagged version `v1.3.0` from
January 2023 is frankly a bit much.

The fundamentals:

- Performant at scale: It is used in production with hundreds of thousands of connected devices. It works well.
- Remove AWS: It is now easy to run and set up on any hosting platform

There is also a lot more. The [initial announcement of 2.0](https://elixirforum.com/t/introducing-nerveshub-2-0/55531/5)
has the basic idea. The only idea that isn't currently actively pursued or
already delivered is MQTT and that is bound to pop up again in the future.

A lot of this work should be credited to Eric Oestrich and he gave an update
on it at [the Nerves Meetup](https://www.youtube.com/watch?v=vSYbSTXL26I).

Jon Carstens covered some of the work during
[his NervesConf talk](https://www.youtube.com/watch?v=lHcC9gwk_rg) as a well.

After the 2.x changes were available Josh Kalderimis joined in and started
looking at ease of use which led to a lot of various improvements but the
biggest one is the alternative device authentication method: Shared Secret

Since then we have contributions from 19 people where Eric Oestrich dominates
the stats. Followed by Josh Kalderimis. Then Jon Carstens.

There are a lot of things planned. SmartRent, NervesCloud and other users of
the project are in active collaboration on improving the feature set, the
performance and the user experience. We want this to be not just a great tool
for developers that choose Nerves but a surprising delight and joy to use.

### Migration

You should be able to migrate using the Ecto migrations. Nothing should be
break if you migrate a 1.x install to the 2.x releases. We still recommend
that you set aside time for dealing with anything unusual that might come up.

You may also need some time to deprovision the AWS resources you no longer
need.
