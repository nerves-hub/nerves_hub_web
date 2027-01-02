# AGENTS.md

Orientation for AI agents (and new engineers) working in `nerves_hub_web`.
It describes the codebase as it exists on `main`.

Keep this file current: when a change alters the layout, tooling, conventions,
or a gotcha below, update the relevant section in the same PR.

## What NervesHub is

NervesHub is the server for managing and deploying firmware to fleets of
[Nerves](https://nerves-project.org/) (embedded Elixir) devices. A device holds
a persistent socket connection to the server; through it the server ships
firmware updates and archives, drives remote console / local-shell sessions,
receives health/geo/log telemetry, and coordinates deployments. The web side is
a Phoenix LiveView dashboard plus a JSON API and a device-facing CLI.

## Runtime shape

A production cluster is **asymmetric**, and this shapes a lot of the code:

- **Device nodes** (many) terminate device socket connections. A given device's
  channels live on whichever device node it connected to.
- **Web nodes** (few) serve the dashboard, API, CLI, and run the deployment
  orchestrators.

Key runtime pieces:

- **Phoenix endpoints** — `NervesHubWeb.Endpoint` (dashboard/API), plus a
  device socket endpoint and a health-check endpoint. With `MAINTENANCE_MODE` set,
  a node starts `NervesHubWeb.MaintenanceEndpoint` and nothing else: no database,
  no cluster, no other endpoints (see
  [docs/runtime_configuration.md](docs/runtime_configuration.md)).
- **Two data stores:**
  - **PostgreSQL** via `NervesHub.Repo` — core domain data (accounts, devices,
    firmware, deployments, …). Migrations in `priv/repo/`.
  - **ClickHouse** via `NervesHub.AnalyticsRepo` — high-volume analytics:
    device connection history, metrics, and the Insights pages. Migrations in
    `priv/analytics_repo/`. Reads/writes are **eventually consistent** (see
    [Testing](#testing)).
- **Background jobs** — Oban (`lib/nerves_hub/workers/`).
- **Deployment orchestration** — one singleton `Orchestrator` process per
  deployment group, owned by ProcessHub (`NervesHub.ManagedDeployments.Distributed`).
- **Node discovery** — libcluster topologies from `NervesHub.Clustering`:
  Postgres `LISTEN/NOTIFY` by default, or DNS (`CLUSTER_STRATEGY`). See
  [Clustering](docs/runtime_configuration.md#clustering).
- **Presence/liveness** — `NervesHub.Tracker` + Phoenix Presence.
- **Cross-node messaging** — two transports. `Phoenix.PubSub` for dense
  fan-out, and the `group` library for per-entity topics whose consumers are
  sparse (per device, per console session, per product, per firmware). See
  [docs/cross_node_messaging.md](docs/cross_node_messaging.md) for which is
  which and how to choose for something new.

## Repository layout

```
lib/nerves_hub/       Contexts — business logic, no web concerns
lib/nerves_hub_web/   Web layer — endpoints, router, LiveViews, channels, API
test/                 Mirrors lib/; test/support/ has case templates + fixtures
config/               config.exs, runtime.exs, dev.exs, test.exs
priv/repo/            Postgres migrations
priv/analytics_repo/  ClickHouse migrations
assets/               JS/CSS (esbuild + tailwind)
rel/                  Release config
docs/                 Design docs
```

Every environment variable `config/runtime.exs` reads is documented in
[docs/runtime_configuration.md](docs/runtime_configuration.md); keep it in step
when adding or removing one.

### `lib/nerves_hub/` (contexts)

- `accounts.ex` / `accounts/` — users, orgs, org-users, tokens, scopes, and
  roles, and the orgs each user stars on the home page (`Accounts.Starring`).
  `accounts/permissions.ex` is the catalog of every permission a member
  can hold and which built-in role (`admin`, `manage`, `view`) first gets it.
  An org can also define its own roles (`OrgRole`, managed through
  `accounts/org_roles.ex`), each a set of permissions from that catalog; a
  member holds a built-in role or a custom one, never both. A new
  `authorized?/2` check needs its permission added to the catalog first — an
  unknown permission raises rather than quietly denying. Controllers check the
  same permissions with `plug(:require_permission, :"firmware:upload" when
  action in [:create])`, and read-only actions with `plug(:require_membership)`
  (`helpers/permission_plugs.ex`). Every action and LiveView callback has to
  declare its check or it won't compile; see **Authorization** under
  [Conventions](#conventions).
- Two-factor authentication (`accounts/two_factor.ex`) is optional per user:
  an authenticator app (TOTP, through NimbleTOTP) plus ten single-use
  recovery codes. Its secret is encrypted with `Types.Encrypted`, so it is
  only offered when `SECRETS_ENCRYPTION_KEY` is set. Signing in goes through
  `NervesHubWeb.Auth.sign_in/4`, which stops at `/login/two-factor` for a
  user who has it on; a new way to sign in must use it too, or it skips the
  second step. An organization can require it of every member
  (`orgs.require_two_factor`): the browser and API pipelines, LiveView
  mounts, console, shell and device event stream channels, and Slack actions
  all turn away a member without it. A route that finds its org some other
  way than an `:org_name` in the path has to check for itself, as
  `API.Plugs.Device` does for `/api/devices/:identifier`. Turning the
  requirement on, or a member turning two-factor off, is announced on
  `Accounts.PubSub`, so what that member has open closes. Anything that
  checks a code limits the tries first (`Plugs.Attack`).
- An account signs in with a password, Google, or both
  (`Accounts.sign_in_methods/1`), and must keep one. Changing how it signs
  in (adding or removing a way, turning on two-factor) needs a **recent
  sign-in**, not a password: `NervesHubWeb.Auth.recently_authenticated?/1`
  reads `:authenticated_at` from the session (10 minutes). `/account/confirm`
  renews it with whichever way the account has, plus a two-factor code when
  two-factor is on, so an account without a password is never asked for one.
  A signed in user only reaches `/auth/google` with a `:google_intent` the
  account page set.
- A custom role can be limited to devices with certain tags. Its members see
  only those devices, so **every device query a user can reach must go through
  `NervesHub.Devices.Visibility.where_visible/2`**, which checks the member's
  role in SQL. Pages and endpoints built from all of a product's devices
  (Insights, deployment groups, firmware, ...) are closed to them instead:
  `on_mount(NervesHubWeb.Mounts.RequireEveryDevice)` for LiveViews,
  `plug(:require_every_device)` for controllers.
- `devices.ex` / `devices/` — device lifecycle, connections, health status
  (judged off the report path: reports queue an evaluation per device on a
  per-node `HealthEvaluation.Queue` with a fixed number of workers, so a slow
  ClickHouse never holds up a device's message), metrics (stored through
  `Metrics.record/3`, which trims each report to 20 names; `MetricKeys` also
  holds each product's devices to 50 names between them besides the default
  set over 30 days, keeping the names it holds in Postgres behind a per-node
  cache, so the report path never asks ClickHouse which names a product has,
  and a name a node's cache lacks is settled under a lock on the product's
  row), firmware update
  attempts (`device_update_attempt.ex`, one row per attempt in
  `device_update_attempts`: a device has at most one in progress, which is its
  `:inflight_update` and the lock a partial unique index keeps, and an attempt
  that ends keeps its row with its outcome until
  `Workers.DeleteEndedUpdateAttempts` deletes it, so every query after the one
  in progress narrows with `DeviceUpdateAttempt.active/1`; the penalty box
  counts the ones that ended without succeeding, other than a reschedule,
  since the device's `update_attempts_reset_at`, with
  `Updates.failure_counts/3`, which the orchestrator runs once per batch; an
  attempt that expires, or that the device rejoins without, may still be
  running on the device, so a report that finds none in progress reopens the
  device's latest attempt if it ended that way (`FirmwareUpdates.fetch_device/3`)
  rather than making a new one, and its outcome is recorded only once the
  deployment group's `unanswered_update_pause_minutes` pass without one
  (`pause_ends_at`, `FirmwareUpdates.record_unanswered_outcomes/1`), during
  which the orchestrator sends the device nothing new; an update goes out with
  its attempt's `uuid` as `update_id`, which a client that knows it sends back
  with its reports and as `current_update_id` when it joins, and a report that
  names its attempt goes to that attempt or is ignored, never reopening
  another or adding one with no firmware; the install an attempt led to links
  back to it through `device_firmwares.update_id`),
  firmware update history (`update_history.ex` — how each update
  attempt ended, and for a success how long it took from being sent, read
  from the ended attempts in `device_update_attempts`, each of which keeps
  the product it was made in; `record/3` still writes each final outcome to
  ClickHouse's `device_update_history`, read only by the copy below, until the
  two have been compared on production; attempts that ended before the table
  kept them are copied in by the `CopyUpdateHistoryFromClickhouse` migration,
  so no migration may drop `device_update_history`; and a trigger gives an
  attempt inserted by a node on an earlier release its device's product), the
  device page's Firmware History timeline (`firmware_history.ex`:
  attempts and installs newest first, each install inside the attempt that
  sent it, by `update_id` or, for an older install, by coming next with the
  same firmware, and three or more unsuccessful attempts in a row at the same
  firmware rolled into one run, reschedules included; the whole timeline is
  grouped from two narrow queries, then only the page is read in full), and
  network identities
  (a device's identity on networks NervesHub doesn't run, such as iroh or
  NetBird). Each connection records the client library and version the device
  connected with (`lib` / `lib_version`), read from the `User-Agent` of its
  websocket upgrade by `client_library.ex`: listed clients under a fixed name,
  any other only if it opts in with a `custom#` prefix. Those rules are a wire
  contract with device clients; see
  [docs/device_client_identification.md](docs/device_client_identification.md).
  A device keeps one connection row (`latest_device_connections`), which
  started empty in April 2026, so a provisioned device with no row last
  connected before then (`Connections.last_seen_unrecorded?/2`). It is not
  "never connected" (that is a device still `registered`): `last_seen <`
  filters match it, Insights counts it as not seen in 14 days, and pages show
  its last seen as unknown.
  Each connection also records why it ended (`disconnect_reason.ex`, an enum
  stored as a string), and a device that says it is going to sleep is shown
  as asleep until it is due back rather than offline; see
  [docs/device_sleep.md](docs/device_sleep.md).
  The metadata a device reports about itself (where it was installed, its
  board revision) is merged into its connection's `metadata` column by
  `Devices.ReportedMetadata.merge/2`, so a reconnect resets it. It arrives
  as the device channel's `report_device_metadata` message, or in health
  reports from older firmware, and both must keep going through that one
  function, which drops keys the platform writes there itself and anything
  over its size limits; see [docs/device_metadata.md](docs/device_metadata.md).
  Where a device reports being, from the `geo` extension, is its row in
  `latest_device_locations` (`devices/locations.ex`), not connection
  metadata: kept across connections, with the connection it came in on, and
  an error keeps the location before it. Every report also goes to
  ClickHouse's `device_location_history` for 90 days. Nodes on an earlier
  release merge `location` into connection metadata instead, and a trigger on
  `latest_device_connections` moves it into the table as it's written, which
  is why `ReportedMetadata` still drops a `location` key a device sends.
  The Details tab's location card says under the map when the location was
  reported and on which connection, or, when the device's latest report was
  an error, that the location shown is older and why.
  The web UI's devices list (`Devices.filter/3`), the API's
  (`get_devices_by_org_id_and_product_id_with_pager/3`) and
  `Devices.list_summaries/3`, which other applications in the cluster call for
  plain maps and the tab counts, start from one query (`list_query/1`), so a
  filter or sort behaves the same in all three. Each pages a query that
  selects devices only and loads what it shows afterwards:
  Postgres builds every row before an OFFSET, so a selected join would cost a
  whole product's lookups on every page. Every sort but identifier's (unique
  in an org) ends on the device id, so devices that tie, such as every one
  that never connected, keep their place from one page to the next.
  The devices CSV (`devices/device_csv.ex`) is what the list's export
  downloads, from the web UI and `GET .../devices/export`, both starting from
  `Devices.export_query/3` and sent by `NervesHubWeb.Helpers.DeviceCSVDownload`.
  It is also what `POST .../devices/import` and the list's Import devices
  dialog (`components/import_devices.ex`, in the list's menu beside the
  export, and linked from a product's onboarding) read back as the `csv` format
  (`devices/bulk_import.ex`), so writing and reading it live in one module
  and an export always imports as it was: identifier, description, tags and,
  when asked for, certificates. Identifiers are unique across the instance,
  soft-deleted devices included (`devices_identifier_index`), so an import
  only creates devices the instance doesn't already have. Every entry is held
  in memory until its device is created, so a manifest has at most
  `BulkImport.max_entries/0`, and a CSV with more is refused before its rows
  are read into entries. A CSV row has at most 100 certificates, all saved
  in its device's transaction.
- `managed_deployments.ex` / `managed_deployments/` — deployment groups and the
  `Distributed.Orchestrator` (one per deployment). A release with a workflow
  is walked a step at a time (`Workflows`, `WorkflowCoordinator`), unless it
  keeps the current release's firmware: steps stage firmware, so it gets
  none. Each step transition is announced to webhooks and Slack
  (`WorkflowEvents`). An update step covers a number of the devices it
  matches (`match_limit`, null for every one, 10 when its conditions don't
  say) or a share of them (`match_percent`), which `Workflows.start_step/2`
  works out into a `match_limit` from what earlier steps left, as the step
  starts.
  A `monitor` step updates nothing: it watches the devices earlier update
  steps updated (or only the last one's, `watch: previous_step`) for
  `duration_minutes`, and stops the rollout once as many as its
  `failure_tolerance` get worse (`Monitor`). A device gets worse when its
  health status reaches the step's level (Unhealthy, or Warning too),
  reverts to other firmware, or hasn't connected for an hour since updating
  and isn't asleep. With `compare_to_before` (the default) a status counts
  only if it's worse than the one the device had before updating, which
  each attempt keeps (`device_update_attempts.health_status_before`, read
  as the update is scheduled). Watch again is `retry_step`, which starts a
  new watch of the same devices, judged on their status now, so it's refused
  while as many are still worse as stop the step (`Monitor.still_stopped/2`).
  Ending a watch early is `act_on_held_step(:end_watch, ...)`, which skips
  it. A monitor step with nothing to watch completes at once.
  `Rollout` is how far a release has got, for the web UI: each group's and
  step's device counts from Postgres alone, the group's status (paused,
  stopped, awaiting approval, ...), and the devices it won't reach without
  help (penalty box, failed, updates off).
  `ReleaseStats` is how each release went, for a group's Stats tab, counted
  over the release's window (from when it was made until the next one): what
  its updates downloaded from `update_stats`, and how attempts ended and how
  long they took from `device_update_attempts`, both in Postgres.
  The history began after some releases went out, so `kept?/2` says whether a
  release's numbers are whole, and the page shows a dash where they aren't.
- `firmwares.ex` / `firmwares/` and `archives.ex` / `archives/` — firmware and
  archive artifacts, uploads, and firmware **delta** building.
- `products.ex` / `products/` — products and product settings, including
  health profiles (the per-product thresholds each device's metrics are
  judged against in `devices/health_evaluation.ex`, which open its threshold
  detections) and the device-managed updates
  grant new devices start with (applied in `Device.create_changeset/2`). Changes
  to a setting on every device in a product, from product settings, live in
  `devices/bulk_actions.ex`.
- `extensions.ex` / `extensions/` — the device **extension framework**
  (`health`, `metrics`, `alarms`, `geo`, `local_shell`, `logging`,
  `network_identity`, `error_reports`, `components`, `file_uploads`); extensions
  attach per-device and exchange messages over the extensions channel.
  `Extensions.offered/0` is the ones this instance has: `file_uploads` is left
  out until `DEVICE_FILES_ENABLED` is set.
- `devices/components.ex` - what each device is connected to (a
  microcontroller, Zigbee and Z-Wave nodes, USB), from the `components`
  extension. A device sends its whole set as a snapshot, never a change, so
  the stored set can't drift; the snapshot is diffed against
  `device_components` in Postgres in one transaction, and what changed
  (appeared, missing, returned, a version changed, forgotten) goes to
  `device_component_history` in ClickHouse. A component the device stops
  listing or can't reach is kept as missing until it returns, someone
  forgets it, or the device passes 1,000 stored and it is among those missing
  longest. A snapshot that changes nothing still keeps when it came
  (`components_reported_at` on the device's connection row), which is part of
  the "Reported 2 minutes ago" the device page shows (`reported_at/3`). A
  component can also report readings (numbers, the latest
  merged into `readings` on its row at most every ten seconds, every one in
  `device_component_readings` in ClickHouse) and state (named values, the
  current set in `state` on its row, each change a `state_changed` row of
  its history). Neither changes whether it is working or missing. A reading
  or state change for a component no snapshot listed is dropped, and the
  extension asks the device for its set. A component reports the version of
  everything it holds as a `versions` map (`"firmware"` plus any
  configuration or model), not one firmware version. Pages show one of
  them as its version (`DeviceComponent.version/1`): a container's
  `image`, anything else's `firmware`. The wire contract is
  [docs/components.md](docs/components.md); how a Linux device reports its
  containers as components, and how updating them is meant to work, is
  [docs/containers.md](docs/containers.md).
- `component_artifacts.ex` / `component_artifacts/`: the files a product's
  components can be updated to: one version of one `versions` key of one
  model (`ComponentArtifact`), stored like archives. A file is read before
  it's stored (`inspect_file/2`): a Zigbee OTA file's header gives the
  manufacturer and version (`ZigbeeOTA`), a UF2 file's blocks give the chip
  family (`UF2`), a gzipped OCI image layout gives a container image's
  digests and platform (`DockerArchive`), and anything else is a `binary`.
  `check_model/2` keeps each to the models it can be for. A container model
  can also add an image from its registry (`image_reference`), which is a
  row with no file: `look_up_image/4` reads it from the registry once
  (`ImageRegistry`, each request checked as a webhook's is), or, for a
  private image, `image_from_index/4` reads it from its index as given,
  sending nothing (in the web UI or `POST .../component_artifacts/images`), and
  `add_image/5` pins its digest. An image goes by more than one digest, so
  a component reporting any of `ComponentArtifact.versions/1` (`version`
  plus `alternate_versions`) runs it, wherever done is counted. A deployment
  release carries artifacts
  (`ManagedDeployments.ReleaseComponentArtifact`), at most one for each key
  of each model and one image for each container, whichever key it fills,
  picked from `release_choices/2` in the New release dialog or by UUID in
  the releases API. An artifact a release carries can't be deleted.
- `component_updates.ex` / `component_updates/` - sending a release's
  component artifacts to a device and keeping how each update goes, over
  the `components` extension. A device is sent the whole list
  (`target_versions/2`) only while its group is active, its updates aren't
  Off and it runs the release's firmware: as the extension attaches (at most
  three times a minute, however often the device joins), when it asks, and
  when its group gets a release that keeps the firmware or is
  resumed (`components/updated` on the group's topic, which each device's
  channel hands to its extension). The orchestrator plays no part. Each
  artifact on each device has an `update_id` (`DeviceUpdate`), and each
  component the device reports on a `ComponentStatus`; an `installed` one is
  settled as done, failed or can't confirm by the next snapshot listing it
  (`settle/2`). The device picks the components, the order and the retries.
  A group's Overview counts how each artifact of its current release is
  going (`ComponentUpdates.Rollout`), over the components on the group's
  devices that run the release's firmware. Each component counts in one
  state only: done (it reports the version, sent or not), failed, can't
  confirm, waiting, updating or not yet. Only the newest `retry` of an update
  counts. A model's page lists the components whose update failed
  (`failures/3`) and sends them all again (`retry_failures/3`), each as the
  next `retry` with a new `update_id`. A device's page reads its components,
  the updates that still stand on each and when the device last said anything
  about them from `device_components/1`; an update that's done isn't among
  them, since the component reports its version. A status keeps when its
  download or install began (`started_at`) and when the component got to it
  (`status_since`), which the same status sent again doesn't move, and both
  are null on a row a node on an earlier release wrote (`ComponentStatus.since/1`).
  Whatever may change what that page shows sends `components:update_status`
  on the device's topic.
- `device_files.ex` / `device_files/` - files devices send, over the
  `file_uploads` extension (off unless `DEVICE_FILES_ENABLED`). The channel only
  negotiates: the device gets a signed URL (`Uploads.sign_put/2`) and sends the
  file straight to storage, which enforces its size, its checksum and that it's
  written once. One row per `ref` on a device (`DeviceFile`: uploading, stored,
  failed or refused). A device node never asks storage anything: where what's
  there has to be checked, `Workers.CheckDeviceFile` does it on a web node and
  sends the device its answer, and `Workers.CheckOverdueDeviceFiles` settles the
  uploads nobody reported. An organization's limits are columns on `orgs`, null
  for unlimited, read for every request and never cached, and set only with
  `Accounts.set_org_file_limits/2` in a remote console, so don't add them to a
  form or the API. Checking a limit and adding the record it allows happen in
  one transaction that locks the device's row. What an organization's files take
  up is a running total on its row (`orgs.file_storage_used`), so anything that
  makes a file start or stop counting (uploading and stored do) changes the total
  in the same transaction. Failed and refused records have no end date unless the
  organization has one, so a device adds at most 100 refused records in 24
  hours and the rest are counted together. **Everything that deletes a record
  goes through `DeviceFiles`**, which queues the job that deletes its file in
  the same transaction. Files move with their device. Downloads use the
  bucket's own host, never `S3_DOWNLOAD_HOST`, and always as attachments. The
  contract is [docs/device_files.md](docs/device_files.md), and what's planned
  next is [docs/device_file_browser.md](docs/device_file_browser.md).
- `error_reports.ex` / `error_reports/` — exceptions devices report, grouped
  into issues. Split across both stores: the group in Postgres, the
  occurrences in ClickHouse. See [docs/error_reports.md](docs/error_reports.md).
  A product's Errors list (`live/product/errors.ex`) is read from PostgreSQL
  and filters on the issue row (reason, top frame, last-seen firmware); its
  sparklines and device counts load afterwards from ClickHouse in one task, and
  show a dash if it doesn't answer. An issue's page (`live/product/error_group.ex`)
  draws its chart on the server. What both pages share (badges, firmware labels,
  the sparkline and chart) is in `NervesHubWeb.Components.ErrorReports`.
- `webhooks.ex` / `webhooks/` — webhooks: device events POSTed to endpoints
  an organization configures, for every product or a chosen few (org
  Integrations page, or `API.WebhookController`). Events arrive through
  `Integrations.dispatch/3`. Deliveries are Oban jobs
  (`Workers.DeliverWebhook`), signed per Standard Webhooks, and only reach
  public addresses unless the instance allows otherwise. Event types and
  payloads are a published contract; see [docs/webhooks.md](docs/webhooks.md).
- `integrations.ex` / `integrations/` — where device events leave NervesHub.
  Code where an event happens calls `Integrations.dispatch/3` with the
  product, which costs one ETS read (`Integrations.Cache`) for a product
  nothing hears, and otherwise hands the event to the webhooks, Slack
  channels, and Teams and Discord channels that want it. `ProductScope` is the "every
  product, or these products" they share, and `ChannelEvents` the events a
  chat channel can be sent.
- `integrations/slack.ex` / `integrations/slack/` — the Slack integration: workspaces an organization
  connects by installing the instance's Slack app (`NervesHubWeb.Integrations.Slack.OAuthController`
  runs the OAuth flow), and the events Slack sends to `/integrations/slack/`,
  which must be signed (`Integrations.Slack.VerifyRequest`). One bot token per
  workspace, encrypted at rest with `Types.Encrypted`. `Slack.Subscriptions`
  posts device events to channels, held 15 seconds and rolled up into one
  message per kind (`Workers.PostSlackEvents`, `Slack.Messages`). Buttons on
  those messages are carried out by `NervesHubWeb.Integrations.Slack.Actions` as the
  NervesHub user the Slack user linked (`Slack.Users`), with that user's
  permissions checked at click time; `NervesHubWeb.Integrations.Slack.Commands` answers
  `/nerveshub` with the same checks (`Integrations.Slack.Actions.authorize/5`), and
  `NervesHubWeb.Integrations.Slack.WorkflowSteps` approves, retries or skips a deployment
  workflow step (`Integrations.Slack.Actions.authorize_in/6`), and
  `Slack.WorkflowMessages` edits the messages with those buttons once the
  step is dealt with, by any route. An instance Slack cannot reach sets
  `SLACK_APP_TOKEN` and gets the same events, clicks and commands over
  Socket Mode (`NervesHubWeb.Integrations.Slack.Socket`, two connections
  per web node) instead of at `/integrations/slack/`. `NervesHubWeb.Integrations.Slack.Unfurls`
  previews device and deployment group links posted in Slack, checked
  against whoever posted them. Hidden unless the instance has a Slack app;
  see [docs/slack.md](docs/slack.md).
- `integrations/chat_webhooks.ex` / `integrations/chat_webhooks/` — chat
  channels posted to through the incoming webhook their service gave: a
  Microsoft Teams Workflows webhook or a Discord channel webhook
  (`ChatWebhook`, one table, `provider` saying which). The webhook URL is the
  only credential, so it is encrypted and never shown again. Events are held
  and rolled up as Slack's are (`Workers.PostChatWebhookEvents`). Each
  service is a `ChatWebhooks.Provider`: `integrations/teams.ex` (URL checks,
  Adaptive Cards in `Teams.Cards`) and `integrations/discord.ex` (URL checks,
  embeds in `Discord.Embeds`). See [docs/teams.md](docs/teams.md) and
  [docs/discord.md](docs/discord.md).
- `insights.ex` / `insights/` - what a product's fleet is made of, for its
  Insights page: devices counted by connection, health and firmware version
  from PostgreSQL alone, and the version whose devices stand out as less
  healthy than the fleet. Stands out counts only devices online or seen in
  the last 7 days (`Insights.active_query/0`): a device that's gone can't
  report its health and stays on the firmware it left with, so counting it
  flags old versions for their dead devices. Its groupings match the devices
  list's filters, so each count links to the devices it counts. `insights/trends.ex` is how the
  fleet moved over a period (adoption, update outcomes, online, healthy):
  online and healthy from ClickHouse, update outcomes from the update
  attempts and adoption from the firmware devices reported
  (`device_firmwares`), both in Postgres. History keeps only changes, so the shares are walked back
  from today's live counts and are shares of today's fleet. A version's
  release is the first deployment group given it, or its upload if none was.
  `insights/outliers.ex` finds the devices whose metrics stand out from the
  others on the same firmware and memory size (their group), from
  ClickHouse: each device's hourly median of each metric is scored against
  its group's median and spread that hour. An hour counts when it's far off
  the way the metric is flagged (higher, lower or either) and by at least
  its minimum difference, in its own unit, and a metric counts when at least
  half of the device's hours do. A group under 10 devices isn't
  compared (so `find/3` reads nothing for a product with fewer), and sizes
  (memory, disk) aren't judged. Only the metrics a product compares are read
  (`Outliers.settings/1`): CPU, memory used, 5-minute load and disk used
  until its members list their own, at most ten, each on its own. The names
  are `products.outlier_metrics` (empty meaning the defaults), which a node on
  an earlier release still writes, and how each is judged is
  `products.outlier_metric_settings`; a name with no settings goes by its
  metric's defaults (`Outliers.default_setting/1`), whose minimums are
  starting guesses. A product saved with more than ten, from when a family
  counted as one, compares them all but can't save until it's down to ten.
  A metric a device names itself is compared only once it's listed. The
  only thing stored is what the peers
  detector keeps (`anomalies/` below), which runs `find/3` once an hour;
  otherwise `find/3` runs when Insights opens (its Device health signals
  card) and when the Health signals page opens, `spread/5` (and `lines/5`,
  where outliers are listed as found) once the Detections tab has outliers
  picked and when its group changes, and `compare/3` when a device's Health
  tab or a peek in the devices list opens.
  All of it needs analytics on, and none of it is shown to a member who sees
  only some devices, since every group is drawn from all of them. The one
  exception is an outlier that counts toward a device's health status: its
  badge names it ("Unlike its peers") to anyone who sees the device. The
  platform (`OUTLIERS_ENABLED`) and each product (`products.outliers_enabled`)
  can turn all of it off, and both are
  on unless they do. `Outliers.enabled?/1` says whether a product has it,
  analytics included, so a new place that shows outliers or peers asks it
  before calling `find/3`, `spread/5`, `lines/5`, `compare/3` or `band/5`,
  and reads nothing from ClickHouse when it's off.
- `health_signals.ex` - a product's devices' anomalies and outliers put
  together (`leading/4`): those with both first, then the anomaly open
  longest, then the outliers. Anomalies come from Postgres through the
  scope, outliers from a `find/3` result the caller already has. It backs
  the Device health signals card on Insights.
- `anomalies.ex` / `anomalies/` - a device's metric leaving the range it
  usually reads, judged against its own history rather than its peers'. Each
  episode is a row of `device_health_detections` (suspected, confirmed, then
  ended as recovered, reset, offline, dismissed, switched off or moved), one
  open per device, metric and detector. The table is to keep other kinds of
  detection too, so every query here and in `DeviceFiltering` is limited to
  the rows whose `kind` is `anomaly` or, for the peers detector, `outlier`
  (`Anomaly.kinds/0`). A product's `anomalies` mode is `off`, `preview`
  or `on`: `visible?/2` shows preview only to server admins, and every read for
  a person takes their scope and goes through `where_visible/2`. Members with
  `product:update` switch it on and off at the top of the Health signals
  page's Anomalies settings section; the switch is saved with its metrics and
  asks first either way. Server admins put a product in
  preview at `/status/anomalies` (`live/status/anomalies.ex`, its socket
  guarded by `Mounts.RequireServerRole`), and dismissing one needs
  `anomaly:dismiss`, checked in the scope's organization. The dialogs that
  dismiss one with a note share their two answers (`Components.AnomalyDismissal`),
  and every dismissal reads its answer with `parse_feedback/1`. Every kind
  of detection is dismissed through one dialog,
  `Components.DetectionDismissal`. Saying whether an anomaly
  that ended was useful (`rate/3`, its own `rating` columns, once, never for a
  dismissed one or the peers detector's) needs `anomaly:feedback`. Every
  product has a Health signals page (`live/product/health_signals.ex`, at
  `/health`; the old `/anomalies` address redirects to its Detections tab
  with Anomalies picked). It opens on an Overview tab, then a History tab, a
  Detections tab and a Settings tab. The Detections tab
  (`HealthDetections.DetectionList`, drawn by `Components.Detections`) lists
  every detection the member may see in one list, split by what each does to
  health or by device, or the ended ones by day, beside a rail of kinds
  that only has a kind where its signal is (anomalies visible, outliers on
  for a member who sees every device, analytics on for flapping
  connections, failing updates and flapping connections not switched off).
  A click picks or unpicks a kind (`kind=`, comma separated), and every
  kind is listed while none is picked. One kind picked alone brings its own
  tools: each open anomaly's last day read
  from ClickHouse in a task (`last_day/3`) that shows a dash if it doesn't
  answer, a group's outlier strips, failing updates by firmware and alarms
  by name. Each open row has an X that dismisses it
  (`Detections.dismiss_button/1`). Open and by detection, rows have
  checkboxes, and the selected
  ones are dismissed together, across kinds, through
  `HealthDetections.dismiss_all/4`, which writes each one's Activity entry
  and works each device's status out once; the alarm-name and firmware
  cards have Dismiss all. A link to a tab each kind had before (`tab=flapping` and the
  rest) opens it on that kind. Where the peers detector keeps no outliers
  (`judged?/1`: the product's anomalies are off), or keeps them in preview
  for a member who isn't a server admin, outliers list the ones
  `Insights.Outliers.find/3` finds instead. Those aren't detections, so
  they're picked alone: picking them unpicks the other kinds. The
  sidebar link carries the devices that aren't healthy, Unhealthy and
  Warning together (`HealthDetections.Overview.not_healthy/2`), the number
  the page's summary gives. Each product watches up to
  seven metrics, each for a rise or a fall with a minimum change
  (`Anomalies.metrics/1`, the defaults until it saves its own with
  `save_metrics/3`). A save moves `products.anomaly_metrics_version` on, ends
  the open anomalies of a metric no longer watched that way and queues the
  basic detector's new ranges, and every detector judges a product only
  against ranges worked out with its current version. `suspect/2` refuses a
  metric the product doesn't watch that way, from any detector but peers, so
  a check that began before a save can't open what the save ended. The page's
  Settings tab (`Components.AnomalySettings`) edits the list as a draft for a
  member with `anomaly:configure`, or a server admin while the product is in
  preview, and saves it with the version the draft began from, so a save made
  meanwhile is refused (`:stale`) rather than undone. Beside each metric is
  how wide its usual ranges were last week, and a metric is checked against
  last week's readings before it can be added (`Anomalies.MetricStats`, from
  ClickHouse in tasks, shown only to a member who sees every device). Beside
  the tabs is how far the ranges have got with the current version
  (`ranges_status/2`, from `anomaly_range_runs`). The basic detector
  (`BasicDetector`) works out each device's usual ranges into ClickHouse's
  `anomaly_bands` (stamped with that version, which is in the sort key) twice a
  day and checks 15-minute means against them every
  quarter (`Workers.ComputeAnomalyBands`, `Workers.CheckAnomalies`, on the
  `anomalies` queue), raising anomalies unless `ANOMALIES_BASIC_DETECTOR` is
  false (`BasicDetector.raises_in?/1`) but ending the ones it has open in
  every judged product. `ANOMALIES_ENABLED` turns anomalies off for the
  instance (`enabled?/0`): `visible?/2` is false, `judged_product_ids/0` is
  empty so nothing is checked, `suspect/2` is refused everywhere, and no
  product can be switched on or put in preview. The peers detector
  (`PeersDetector`) keeps a device that's unlike its peers
  (`Insights.Outliers`) as an episode with detector `peers`, checked every
  hour (`Workers.CheckPeers`) and confirmed once it has lasted a day. It
  follows the same mode, and also needs outliers on for
  the product and the platform (`Outliers.enabled?/1`), ending its open
  episodes as switched off when they're turned off. The Settings tab's
  Outliers section (`Components.OutlierSettings`, only for a member who sees
  every device) switches outliers and edits the metrics compared, each with
  which way it's flagged and its minimum difference, as a draft, saved whole
  by `save_outliers/3` (`product:update`) with the
  `products.outlier_metrics_version` the draft began from, so a save made
  meanwhile is refused (`:stale`). Saving ends at once the open episodes of a
  metric no longer compared, or no longer flagged that way, or every one
  when it turns outliers off (the hourly check ends any left on such a
  metric, also as switched off). A raised minimum is left to the hourly
  check, which ends an episode found by a lower one as switched off rather
  than recovered (each keeps the setting it was last found by in its metadata).
  Only turning them off asks first. A metric is checked against last week's
  readings (`Outliers.last_week/3`, once per metric, in a task) before it can
  be added, and a row whose settings change says what they'd have flagged
  (`Outliers.flagged_last_week/2`, counted from that one read). An outlier's
  row on the Detections tab and the Health tab's peers row name the setting
  it's flagged at, linked to its row in the section
  (`Detections.outlier_setting_path/2`). It announces nothing
  and writes no Activity entry, except when a person dismisses one
  (`anomaly:dismiss`, `outlier_dismissed`), which keeps that device and
  metric quiet until the device is back with its peers or on other
  firmware (`Anomalies.dismissed_outliers/1`). On the Health tab it's a row of the
  History card's detections, with no callout, chip or Usual line, since the
  tab compares the device with its peers itself. A detector writes through
  `suspect/2`, `record_check/2` (or `record_checks/1`, which both detectors
  use to record a run's checks in one read and one write per 1,000),
  `confirm/2`, `finish/3` and `record_ranges/3`, with `suspect_all/2`,
  `confirm_all/1` and `finish_all/1` doing what `suspect/2`, `confirm/2` and
  `finish/3` do for many in one transaction (both detectors write a run's
  changes through them, Activity entries in one insert), and reads through
  `judged_product_ids/0`, `judged_products/0`, `open_for_product/2` and
  `dismissed_since/2`, all of which take and return plain data, since a
  detector in another application
  in the cluster calls them over `:erpc` (`NervesHub.AnomaliesTest` pins the
  shapes). Each stage and dismissal of any other detector's announces
  `anomalies:updated` on the device's topic, and writes an
  Activity entry (`anomaly_suspected`, `anomaly_confirmed`, `anomaly_ended`,
  `anomaly_dismissed`) only while the product is on, as a rating does
  (`anomaly_useful`, `anomaly_not_useful`) without announcing it. Both detectors'
  episodes are reasons a device needs attention in the devices list (see
  `components/device_list.ex` below). See [docs/anomalies.md](docs/anomalies.md).
- `health_detections.ex` / `health_detections/` - detections the platform
  raises itself. Flapping connections: a device that keeps dropping its
  connection and coming back, kept as a
  `flapping` row of `device_health_detections` (`Detection`), which
  `NervesHub.Anomalies` never reads. Needs analytics alone
  (`available?/0`), not the anomalies mode, and is on for every product
  until its members turn it off. `FlappingDetector` checks each product
  every five minutes (`Workers.CheckFlapping`) with the product's numbers
  (`products.flapping`, `FlappingSettings`, saved only through
  `save_flapping/3`, which ends the open ones when it turns flapping off),
  reading unplanned drops from ClickHouse with
  `Connections.unplanned_drops/3`. A dismissed one (`health_detection:dismiss`)
  keeps its device quiet until it has held a connection for the hold
  (`cleared_at`). Every read for a person goes through `where_visible/2`.
  The Health signals page lists them on its Detections tab and edits the
  numbers in a section of its Settings tab (`Components.FlappingSettings`),
  beside the anomalies'.
  Failing updates: a device that keeps failing to take the firmware it's
  sent, kept as an `update_failure` row (`UpdateFailureDetector`), opened,
  confirmed and ended inside the transaction that records each update's
  outcome (`UpdateHistory.record/3`), which may be nested in its caller's,
  so its status change is announced by a job inserted there
  (`Status.announce_after_commit/1`). It reads Postgres alone and is on for
  every product until its members turn it off (`products.update_failures`,
  saved only through `save_update_failures/3`). It ends as reset when the
  device has nothing left to take (`Workers.CheckUpdateFailures`), and a
  confirmed one is the devices list's `failing` reason, not the penalty box.
  Reads for a person are in `HealthDetections.UpdateFailures`. The Health
  signals page's Detections tab lists them, or with Failing updates picked
  groups them by the firmware they can't take (`group=firmware`, drawn by
  `Components.FailingUpdates`),
  and a confirmed one shows on the device's Firmware History tab as a strip
  under the run of failures it's about (`UpdateFailures.for_runs/3`).
  Health evaluation also keeps a `threshold` detection for each metric over
  a threshold of its health profile (`ThresholdDetector`), opening, moving
  its `level` and ending it in the transaction that saves the verdict. A
  dismissed threshold keeps its metric quiet until the metric is back within
  its warning threshold. The Settings tab's Thresholds section lists the
  product's health profiles under it, for a member who sees every device,
  and edits the one picked in its URL (`profile`) as a draft
  (`Components.ThresholdSettings`), saved whole by
  `HealthProfiles.save_metrics/2`, with how many thresholds are open on each
  metric. The page adds a platform profile itself, and its links to other
  profiles ask first while there are unsaved changes. While there are some,
  it shows what saving would do to the profile's devices: today's
  `device_health` counts, moved by the difference between ClickHouse previews
  of the saved and edited metrics (`HealthProfiles.preview_counts/5`), which
  judge every device the way `HealthEvaluation` does but leave out readings
  still in the analytics buffer. The product settings' old Device health
  address (`/settings/health`) opens the Thresholds section.
  Every alarm a device raises is also kept as an `alarm` detection, one per
  name per device (`AlarmDetector`), written in the transaction that changes
  `device_alarms` (`Devices.Alarms`), which locks the device's health row
  before `device_alarms`: suspected when raised, confirmed once it has stayed
  raised a while or been raised three times, and ended once it has stayed
  clear a while, which `Workers.CheckAlarms` checks every minute, also
  clearing one whose alarm left `device_alarms` some other way. A device
  holds at most 10 names open or made in the last day, since each new name
  opens one (past that, its product gets an `alarm_names_limit`
  notification), and a name at most 48 episodes a day, after which it carries
  its latest on (`ALARM_DETECTIONS_MAX_NAMES_PER_DEVICE`,
  `ALARM_DETECTIONS_MAX_EPISODES_PER_DAY`). What a confirmed one counts as
  goes by its name: rules for a name or the start of names (`products.alarms`, `AlarmSettings`, saved only through
  `save_alarms/3`, in the Settings tab's Alarms section,
  `Components.AlarmSettings`, with how many devices each rule covers from
  `AlarmStats`), and none counts until the product's members add one.
  A rule can ignore its names instead (`ignore: true`, a flag so a node on
  an earlier release still loads it), and every product has built-in rules
  in code (`AlarmSettings.built_in_rules/0`) that ignore
  `NervesHubLink.UpdateInProgress` until it has its own rule for it. An
  ignored name opens no detection and takes none of the device's names;
  saving rules that ignore one ends its open detections (`end_ignored/3`),
  the minute check ends any left, and saving rules that stop ignoring one
  queues `Workers.OpenAlarmDetections` to open one for each device with it
  raised. Dismissing one ends the detection, not the alarm. The Health signals
  page lists them on its Detections tab, narrowed by name in its `detail`
  param, and with Alarms picked groups them by name with `group=alarm`
  (`AlarmList`, drawn by `Components.AlarmDetections`).
  A device's health status is worked out from its detections
  (`HealthDetections.Status`): the worst level among those that count, by
  what each kind counts as in the product (`products.health_status`,
  `HealthStatusSettings`, saved only through `save_health_status/3`, on the
  Settings tab's Health status section, `Components.HealthStatusSection`),
  which the other sections' Counts toward health cards link to
  (`Components.CountsTowardHealth`).
  Whatever opens, confirms, moves or ends a detection works it out again in
  the same transaction, locking the device's `device_health` row before
  reading its detections (`Status.update/1`, which saves every device whose
  status changed in one INSERT, or `Status.save/4` from health
  evaluation), and announces it once committed (`Status.announce/1`); a
  change to a whole product queues `Workers.RefreshHealthStatus`. The row
  keeps the detections that count (`causes`) and when the status began
  (`status_since`). The Health signals page's Overview tab
  (`HealthDetections.Overview`, drawn by `Components.HealthOverview`) counts
  the devices at each status, then lists the five devices Unhealthy or
  Warning longest and what drives them (each kind and metric open, read from `causes`, with
  alarms by name and the names that don't count rolled into one row), all
  from Postgres through the member's scope; the change since yesterday
  under each count is read from ClickHouse in a task, for a member who sees
  every device. Each driver row opens the Detections tab on its kind and,
  for a metric or an alarm, on it (`detail=`), only where that tab lists
  those detections for the member.
  Its History tab (`HealthDetections.History`, 7, 30 or 90 days in its
  `days` param) is only for a member who sees every device, with analytics
  on: each day's worst statuses and the median time back to healthy from
  ClickHouse's `device_health_history`, and what each detector opened,
  ended and made worse from Postgres, read together in one task. Both read
  anomalies and outliers only where the Detections tab lists them for the
  member, so not the ones kept in preview for a member who isn't a server
  admin. See [docs/health_detections.md](docs/health_detections.md).
- `scripts.ex` / `scripts/` — support scripts run against a device console.
- `workers/` — Oban workers (e.g. firmware delta building, firmware deletion).
- `audit_logs.ex` / `audit_logs/` - the audit log, written from the templates
  in `audit_logs/templates/`. An entry a device's Activity tab shows passes a
  `kind:` (`AuditLog.kinds/0`), and the tab draws its icon from that, never
  from the description. A new kind of entry needs a kind and an icon in
  `NervesHubWeb.Components.DevicePage.ActivityTab`.
- `product_notifications.ex` / `product_notifications/` - what a product's
  Notifications page lists: things that need a person, raised by a
  `create_*_notification!` function and coalesced by `event_key`, so one
  that happens again counts up instead of adding a row. Each has a `kind`
  (`Notification.kinds/0`, which its `event_key` starts with). The text
  shown is written from the kind and metadata by `ProductNotifications.Copy`
  when it's shown, so changing the copy there changes it for old
  notifications too: a short version for the page, which shows what it's
  about beside it, and a full one naming it, stored as `title` and `message`
  for Slack, Teams and Discord. A kind raised per device
  (`Notification.device_kinds/0`) is rolled up into one card per product
  that opens to its devices, and the page, its counts and Insights all count
  cards. The page groups cards by day, filters by level, and dismisses one,
  a card or all. `ProductNotifications.Subjects` links each to what it's
  about, from its kind and the metadata key that kind names, and says when
  that has gone. A new kind needs `title`, `message` and `@needs` entries in
  `Copy` (and `rolled_up` if it's raised per device), an entry in `Subjects`
  if it's about something, and the add-then-write rollout `Notification`
  describes. Seed test or dev notifications through the
  `create_*` functions, not by hand, so they read as the real ones do.
- CLI logins (`Accounts.generate_cli_session_token/2` and the functions after
  it) live in `cli_session_cache.ex`, copied to every web node. Every change
  to one runs on a single owner node, picked from the login's token, so a
  change made there has to go through `CLISessionCache.get_and_update/2` with
  a named `{module, function, args}`, never a function, which a node on
  another build can't run. See
  [docs/cross_node_messaging.md](docs/cross_node_messaging.md#one-owner-per-cli-login).
- Cross-cutting: `clustering.ex`, `tracker.ex`,
  `rate_limit.ex`, `cli_session_cache.ex`, `device_link.ex`, `repo.ex`,
  `analytics_repo.ex`, `application.ex`. `list_query.ex` holds what the
  contexts' list functions share: escaping a search for `ilike` and reading a
  page number or size from params.
- Anything a device sends that is written to a `jsonb` column is checked
  with `Helpers.JSONB` first (`storable?/1`, `fits?/2`) and dropped if it
  fails. PostgreSQL refuses a NUL character or invalid UTF-8 by failing the
  whole write, MsgPack can decode a non-string key or a struct, and a raise
  in a device's channel takes the channel down, so a device that sends it
  on every join loops through crash and reconnect. A connection's `metadata`
  is checked again where it's written: `Connections.merge_update_metadata/2`
  refuses it and caps the row at 16 KiB. Metadata the device reports about
  itself is trimmed by `Devices.ReportedMetadata`, which drops the keys other
  messages write there (`location`, `connection_types`,
  `device_api_version`), and written by `Connections.merge_reported_metadata/4`,
  which caps the row at 32 of the device's keys as well as at 16 KiB.

### `lib/nerves_hub_web/` (web)

- `channels/` — the device socket and its channels:
  - `DeviceSocket` (device-side socket; `id/1` is `device_socket:<id>`),
    `DeviceChannel`, `ConsoleChannel`, `ExtensionsChannel`.
  - User-facing counterparts: `UserConsoleChannel`, `UserLocalShellChannel`.
- `live/` — LiveViews (the dashboard). `live/devices/show.ex` is the device
  page; its tabs live in `components/device_page/*` as tab components that hook
  into the LiveView. The Health tab's History card opens with a timeline over
  the span its charts show (`components/device_page/health_timeline.ex`),
  read in one task as the tab opens, when the span changes, every minute and
  on `anomalies:updated`. Every row of it shares one time axis
  (`ConnectionLane.columns/0`) from `@4xl` up. Its Health row is the device's
  status from ClickHouse's `device_health_history`
  (`HealthDetections.Timeline.statuses/4`), each stretch naming the
  detections behind it, with time asleep drawn as a pale tint of the status
  it kept and other time offline hatched; hovering or tapping a stretch
  lights those detections' rows (the `HealthTimeline` hook). Its Connection
  row (`components/device_page/connection_lane.ex`) is drawn from
  `Devices.ConnectionTimeline`: time asleep, time offline with why it began
  and where the device came back, and reconnects too quick to count as
  offline. Hovering or tapping an offline span darkens the charts' matching
  Offline bands (the `ConnectionLane` hook). Under them is a table of the
  device's detections over the span (`HealthDetections.Timeline.detections/4`):
  thresholds, flapping connections and alarms, anomalies where they're
  visible, and outliers where they're on too, for a member who sees every
  device. Alarms are listed there and in the Now card like any detection;
  only the Details tab lists the alarms raised now on their own
  (`components/device_health/alarms_row.ex`). Each
  row says what it did toward the status and where it is, with a bar for
  when it was open (a threshold's, when it counted at each level). Its Now
  card lists why the device is Warning or
  Unhealthy, then what's open that doesn't count. Dismissing any kind, from
  a row of the table, the Now card or an anomaly's callout, opens one dialog
  (`Components.DetectionDismissal`), which says what the status becomes; the
  permission it needs depends on the kind
  (`HealthDetections.dismiss_permission/1`). The Health tab also sets the device
  beside its peers (`Outliers.compare/3`, once as the tab opens): a peers
  line under each reading, a row naming what it's unlike them on, and the
  peers' band behind each chart (the `healthPeers` plugin in the `Chart`
  hook). The 3 hour and 1 day charts take their band from the comparison;
  only 7 days reads it again (`Outliers.band/5`). Where anomalies are visible
  (`Anomalies.visible?/2`), the tab reads the device's over the span the charts
  show, as it opens, when the span changes and on `anomalies:updated`: each
  open one gets a callout above Now (with Expected change and Not a problem
  for a member with `anomaly:dismiss`), a chip beside the health badge and a
  Usual line on its reading, every one in the span gets a row in the
  detections table, and its chart draws the usual range and where the metric left it (the
  `healthAnomalies` plugin in the `Chart` hook). The Firmware History tab draws
  `Devices.FirmwareHistory` down a rail; a run's attempts open under it 25 at
  a time and filter by the reason clicked, held per run in the tab's
  `history_runs` assign, and the timeline is read again a second after an
  update changes stage or the device comes back online, which is when a
  success or an abandoned update ends (`:refresh_firmware_history`), while download and
  install progress only moves the newest entry's bar from the page's own
  progress assigns. Below `sm` the device page scrolls as one, under tabs
  that stick to the top, and each tab has its own `max-sm:` layout (a table
  becomes a card per row by restyling its rows, not by rendering them twice).
  Two states on a phone are marked on `<html>`, which a patch never touches,
  and read by the `header-scrolled:` and `terminal-typing:` variants in
  `app.css`. A file sent to a device on the Console tab shows how it's going
  in a dialog over the terminal and a strip under it, rendered by the tab and
  driven by `assets/js/helpers/consoleUploadView.js`. The device's console reads
  nothing else while it saves a file, so the page has to learn when it's done:
  a console from 2.1.0 on is asked by `ConsoleChannel` to report each chunk it
  saves (`file-data/ack`, then `file-data/saved` or `file-data/error`), and an
  older one is typed a character and Delete, the file being saved once that
  echoes. Only `ConsoleChannel` asks, never the page, since a channel that
  doesn't know the answers would crash on them. An organization's pages (`live/org/`, plus
  `live/products/new.ex`) have no sidebar: they render inside `Layouts.org/1`,
  a centered column under the organization's name, counts and tabs, and mount
  `NervesHubWeb.Mounts.OrgCounts` for the counts. Product pages keep the
  sidebar layout. The sidebar can be collapsed at any width, so the firmware
  list sizes its columns and cards by the room it gets (an `@container` and
  `@max-3xl:`-style variants), not by the viewport, and never scrolls sideways:
  a sideways scroller would clip each row's menu.
- `components/` - shared function/live components. `components/fleet_composition.ex`
  draws `NervesHub.Insights` on a product's Insights page, and
  `components/fleet_trends.ex` its trends row as SVG drawn on the server.
  `components/health_signals.ex` draws the banner of a group's strips over
  the Health signals page's Detections tab with outliers picked, and, where
  outliers are listed as found, each one with a line of its furthest metric
  over the group's band, and the Insights page's Device health signals card.
  Whether the strips are open is the user's `peer_strips` preference.
  `components/outliers.ex` draws a device that's unlike its peers wherever
  it shows (the devices list's chip and peek, the Health signals page's
  strips per group, the Health tab's chip), and writes the copy, all in
  fuchsia (`outlier` in `app.css`): an outlier isn't unhealthy, so it keeps
  out of the status colours.
  `components/fleet.ex`
  sums up how a set of products is doing (Needs attention, online meters,
  health chips), for the organizations home page and an organization's
  Products tab. `components/device_list.ex` holds a product's devices list's
  state tabs (All, Online, Needs attention, Updating, Offline) and row cells;
  each tab is a `state` filter in `DeviceFiltering`, counted together by
  `Devices.state_counts/3` in one query. That query reads each device's open
  anomaly episodes and confirmed failing updates once
  (`DeviceFiltering.join_open_episodes/3`), and asks
  once whether the viewer sees every device (`Visibility.sees_every_device/2`):
  done per count and per device, either costs enough that PostgreSQL
  JIT-compiles the query, adding a second to each list load.
  Needs attention is a list rather than the table,
  split by why (`reason`): the problems (unhealthy, failing updates), then, where
  the product's anomalies are visible, an anomaly of the device's own and
  unlike its peers (the peers detector's episodes, which a
  member who sees only some devices never gets, and which `family=` narrows
  to `Outliers.families/0`). Its definitions live in
  `DeviceFiltering.reason_dynamic/2`, and the row text in
  `DeviceList.attention_why/4` must agree with them. Its reasons are one
  segmented control, the problems then Anomaly and Outliers. The tab, its All
  reason and the sidebar's Devices line ("N need attention",
  `Devices.attention_count/2`) all count every device it lists, problems and
  unusual alike. With no reason picked it opens on two sections, Problems
  then Unusual (`DeviceFiltering.lists/0`, the `section` param once one is
  opened whole), each showing its first five, and Unusual lists the ones not
  confirmed yet last. An old `state=outliers` link opens the peers reason. Clicking a row (anywhere but its checkbox or
  identifier, which links to the device) opens `components/device_peek.ex`,
  a side panel for that device that only opens on a device the page lists;
  the `DevicePeek` hook gives it ↑ ↓ ↵ esc. The Filters button opens
  `components/device_filters.ex`, a panel that applies as it changes and shows
  what's applied as removable tokens under the query field. A filter in
  `DeviceFiltering.multi_filters/0` takes several comma-separated choices,
  any of which a device can match; each choice is a
  `DeviceFiltering.value_dynamic/2`, and the panel counts them with
  `Devices.facet_counts/4` only while it is open. The Columns button opens
  `components/device_columns.ex`, built the same way, which saves the
  columns shown to the user's display preferences as it changes. Selecting
  devices brings up `components/bulk_bar.ex`, a bar floating over the list whose buttons each
  open one popover (`bulk_menu` in the LiveView) for an action on all of
  them; every bulk action handler closes it, since a `phx-submit` command
  only sends its first push. Add device opens `components/add_device.ex`, a
  dialog over the list at `/devices/new` (the list's own `:new` action, so
  its query stays put). It adds a device matched by identifier through the
  product's shared secret, one with a secret of its own (shown once, then
  it waits for the device to connect), or one with its certificate. The
  tags line names the deployment groups they match
  (`ManagedDeployments.deployment_groups_matching_tags/2`). A product with no devices shows
  `components/device_onboarding.ex` and looks for its first one every few
  seconds; filters that match nothing show `DeviceList.no_matches/1`, which
  counts what removing each would bring back. A different list (filters, tab,
  page or sort) on its way dims the old one (`list_loading?`); a refresh of
  the same list doesn't. Its pager sits under the list (`DeviceList.pager/1`),
  not in the layout's footer. Below `sm` the same table rows are restyled into
  cards, so a column switched off still renders its cell, hidden from `sm`
  up. A phone has no headers to sort by or checkboxes to aim at: a line
  above the cards has a sort menu (`sort-by`) and a Select button, after
  which tapping a card selects it (`selecting?`) until Done. The peek, the
  Filters panel and the bulk bar's popovers become sheets from the bottom.
  `components/product_sidebar.ex` is the sidebar's product
  half on a product's pages (`Layouts.sidebar/1`): the product switcher and
  the page links, each carrying what needs looking at on its page (devices
  that need attention, a release awaiting approval, open errors, devices that aren't healthy), counted as the page
  mounts. On a phone the sidebar is a drawer, and the top bar reads menu
  button, then the page's breadcrumb (or the product and page names when it
  has none), then the avatar, which holds the user menu the drawer leaves out.
  The user menu's contents are one component, `Layouts.user_menu_items/1`,
  shared by the sidebar's footer, that avatar and the header of pages without
  a sidebar, so a new link goes there once. While invitations to join an
  organization wait on the user (`Accounts.list_pending_invites_for_user/1`:
  pending, to their address, from an org they aren't in), every
  avatar that opens the menu carries a dot and the menu leads with an
  Invitations row. Both read the scope's `pending_invites`, which
  `NervesHubWeb.Mounts.PendingInvites` counts as each page mounts, and lead
  to the Account page's Invitations tab, where the user joins or declines
  without the emailed link. Joining without the link trusts the account's
  address, so only an account that has proved it reads that address's mail
  (`users.email_verified_at`, set by `User.prove_email/1`) has any. Every
  older account has a `confirmed_at` without that proof, so until the account
  is proven, its invitations arrive by email only, and the Profile tab offers
  a link that proves it (`Accounts.deliver_email_verification/2`, followed
  signed in at `/account/verify-email/:token`). Anyone can sign up with someone
  else's address, so a confirmation link proves it only in a browser that is
  signed in to the account, or signs in to it within ten minutes
  (`Accounts.prove_pending_email/2`). A button that opens a menu points
  its chevron the way the menu opens (up in the footer, down for the product
  switcher) and flips it while open, read from its `aria-expanded`.
  A device's health status is drawn by `components/device_health/status_badge.ex`
  wherever it shows (the devices list, the peek, the Details and Health
  tabs), naming the detection that drives it, with every one listed in a
  tooltip. An alarm is named by the last dotted part of its name there and
  in the Health signals Overview's detection chips, and whole everywhere
  else, in mono. Alarms are blue (`alarm` in `app.css`). A tooltip inside
  something that clips, such as the devices table, sets `strategy="fixed"`.
  Every detail, new and edit page draws its breadcrumb with
  `components/breadcrumb.ex` (the list's name, a chevron, then the item), so
  a new page uses it rather than writing its own. Asking before an action
  (deleting firmware, turning an extension off for every device, approving a
  step) goes through `Dialog.confirm/1` in `components/dialog.ex`, the design
  system's dialog: 440px, or 480px when it holds a list, with Cancel and the
  action under a divider, and a sheet from the bottom on a phone. A form that
  adds or edits something opens in `Dialog.form_dialog/1` from the same file
  (560px, or 600px when `wide`, with an optional icon tile and subtitle), its
  fields in `Dialog.form_body/1` and its buttons in `Dialog.form_footer/1`, as
  the release and integration dialogs do, so a new one uses it rather than
  writing its own. A short form, such as creating an API key, can use
  `Dialog.confirm/1`.
  The device page's Files tab (`components/device_page/files_tab.ex`) lists the
  device's files with a filter per state (`?status=`) and opens one in a side
  panel at `?file=`. It's shown while the product has the `file_uploads`
  extension on, and after that while the device still has files. The page takes
  `files:updated` itself and has the open tab re-read at once, then at most
  once a second. A preview is drawn for the image types a browser can't run
  code from (`DeviceFiles.image?/1` in `components/device_files.ex`), so not
  SVG, and every download goes through
  `DeviceController.download_file/2`, which checks `device:files:download` and
  redirects to a URL that lasts five minutes.
  The device page's Components tab (`components/device_page/components_tab.ex`,
  shown only for a product with components on) lists them by namespace as
  rows or cards (the user's `component_view` preference) and opens one in a
  side panel at `?component=`, where a member with `device:update` can ask
  the device to look again or forget it. A component has one status there and
  on the Details tab's Components card (`components/device_page/components_card.ex`),
  worked out and drawn by `components/device_page/component_statuses.ex`:
  Missing, else how the update its group's current release sent it is going,
  else Working. Missing and Update failed need attention, and an update that
  hasn't ended is updating: those are the tab's filters, the card's counts and
  the tab's dot (red, or violet while one is updating). An update to a
  `versions` key other than the one shown as the component's version is named
  in its note ("keypad_config 7 → 8"). While the device is offline or asleep,
  all but what failed is grey, under a line saying it's what the device last
  reported. The card lists every component up to eight, and past that gives
  the rows to those that need attention, then those updating. There's no card
  for a device that has reported none. The card sits under Firmware updates
  until the user drags it somewhere (`DisplayPreferences.device_details_layout/1`).
  The page takes every component event itself (`live/devices/show.ex`) and has
  the open tab re-read at once, then at most once a second, since a device can
  send several a second; a new event about components joins that clause.
  Readings and state are drawn by
  `components/device_page/component_readings.ex`: a Reading column and card
  value from Postgres, and in the panel a sparkline per reading and a 24-hour
  timeline per state, loaded from ClickHouse in one task with the Recent
  list. Reading names and units are a convention (`temperature` is °C), so a
  name it doesn't know is shown as sent. A product's Components page
  (`live/product/components.ex`) counts them by model, and its sidebar link
  carries the number missing. Each model opens its own page
  (`live/product/component_model.ex`, at
  `components/:namespace/:vendor/:model`), which lists its versions by
  `versions` key: the files uploaded for each, with how many components run
  them and which groups' current releases send them
  (`ComponentArtifacts.sent_by/1`), then the versions reported that nobody
  uploaded, then a Didn't update card of the components whose update failed,
  with Retry all for a member with `deployment_group:release:manage`. A
  container model's page lists its images in one list instead, newest
  first, then the images running that nobody added. Its columns narrow
  when the page is under 72rem wide, and under 62.5rem each row stacks
  onto three lines, by restyling the same cells; the Didn't update card's
  rows follow it on both kinds of model page. Both pages upload
  a version through `components/component_artifact_upload.ex`, which reads
  the file as soon as it's picked; from the Components page it keeps the
  models the file can be for and asks which when more than one is left. On
  a container model's page it adds an image from its registry, looked up in
  a task as the reference is typed, from its index file (a private image),
  or from an uploaded archive.
  `components/product_list.ex` holds what the firmware and archive lists
  share: the footer pager, the sort arrow, and how a UUID, a size and an
  upload time are written.
  A product's deployment groups (`live/deployment_groups/index.ex`) are split
  into Needs you (a step waiting for approval or stopped on failures, or a
  monitor step stopped, with the button that moves it on) and Running on
  their own (a group whose monitor step is watching is Monitoring there), shown as rows or cards
  by the user's `deployment_group_view` preference. A group's page
  (`live/deployment_groups/show.ex`) opens on its Overview
  (`components/deployment_group_page/overview.ex`): a callout for a held
  step, the rollout and its steps, how each component artifact the release
  carries is going (`components/deployment_group_page/component_rollout.ex`,
  only for a release that carries some), the devices the release didn't
  reach, and the release and matching rules. The steps
  (`components/deployment_group_page/step_flow.ex`) are titled pills while
  they all fit on one line, icons once they don't (the step under way a card
  among them), and a column when even the icons don't, which the `StepFlow`
  hook measures and settles as the page changes width (the `flow-icons:` and
  `flow-stack:` variants in `app.css`). Each step opens a popover with what
  it's done or will do, which the hook shows one at a time; its buttons stay
  in the callout. While a monitor step watches,
  or once it stops, the watch card
  (`components/deployment_group_page/watch_card.ex`) takes the place of the
  devices the release didn't reach: how long is left, a square per device
  that changed (every device with Show all, the user's choice for the
  visit), and a table of those that got worse, each with an X that
  dismisses the detection behind its status, through the same dialog as the
  Health tab (`Components.DetectionDismissal`), checked against the kind's
  permission. Its rows are read with `Monitor.devices/4` on each refresh. What both share (status badges, step bars,
  the approve and skip dialogs, and `DeploymentGroups.act/3`, which acts
  through `Workflows.act_on_held_step/3` so a step somebody already dealt with
  is refused) is in `components/deployment_groups.ex`, along
  with the form fields the Releases and Settings tabs draw (`field_class/2`,
  `textarea_class/2`, `select_control/1`). Past six steps, the list's step
  bars and trail name only the step the release is on, since ten names don't
  fit across a card or a row.
  The group page asks before pausing or resuming the group and before moving
  devices into or out of it (`components/deployment_group_page/dialogs.ex`).
  One `@confirm` assign drives every dialog on the page, approve and skip
  included, and each refresh keeps it only while it would still change
  something; pausing and resuming set the group's state rather than flip it.
  Both pages reload their counts every few seconds while open. The group
  page's other tabs are LiveComponents in `components/deployment_group_page/`:
  Releases (the release history, and the New and Edit release dialogs, opened
  from `?new=release`; with components on, New release has a select for
  each key of each model on the group's devices that has a version uploaded,
  starting at what the current release carries, keeps what it carries for a
  key with no select, and warns when a release that keeps the firmware skips
  the workflow; deleting a delta asks first, since every group sending
  the release shares it, and Remove connecting code only empties the field
  until the dialog is saved), Stats (`?release=` picks a release or `all`; its
  update history numbers load in a task and only when the choice changes), Activity
  (the group's audit log by day, paged in the URL, drawn as the device page's
  Activity tab is, so a change to one belongs in both) and Settings (cards that
  each save only their own fields, the workflow upload, and deleting the
  group; turning delta updates on or off needs
  `deployment_group:toggle_delta_updates`, as it does in the API, and saving
  drops the field for a member without it). There's no Devices tab: the header's device count links to the
  devices list, filtered to the group.
  A workflow has at most ten steps (`WorkflowDraft.max_steps/0`, and
  `maxItems` in `workflow-definition.schema.json`).
  A group's workflow is built on its own page
  (`live/deployment_groups/workflow.ex`, at `.../deployment_groups/:name/workflow`,
  drawn by `components/workflow_builder.ex`), which the Settings tab's Workflow
  card links to, with a link per template. It edits a draft
  (`ManagedDeployments.WorkflowDraft`, the definition's own step maps, so a
  saved draft is what an upload would be) as a pipeline of steps, dragged into
  place by the `WorkflowPipeline` hook or moved with buttons, with a panel for
  the step picked and a JSON view of the same draft. Each step shows how many
  of the group's devices it would cover and the release how long it would take
  (`WorkflowPreview`, which reads the devices once, rolled up by tags and
  interface, in a task as the page opens, and the typical update time from
  `device_update_attempts`). Templates (`WorkflowTemplates`) are whole
  workflows with fixed values. Only saving needs `deployment_group:update`.
  The new-group form (`live/deployment_groups/new.ex`) offers the templates
  too, beside All at once, sized for the devices in no group that would match
  it (`WorkflowPreview.unassigned_fleet/3`, counted in a task as its
  conditions change). The one picked is saved as the group's workflow and
  applies from its second release: a new group is empty until devices join,
  so its first release has no steps to share them out with.
  Anything done to a release (creating or editing one, approving, skipping or
  retrying its workflow step, retrying or deleting its deltas), on these pages,
  the firmware and archive pages, Slack or the API, needs
  `deployment_group:release:manage`, and so does creating a group, which starts
  with a release. `deployment_group:update` is the group's own settings.
|   Queueing a release's deltas runs a transaction of its own, so it happens after
|   the release commits: a failed nested `Repo.transact` rolls back the outer
  one too, even when its result is ignored. So a release that will queue deltas
  starts `:preparing` (`DeploymentRelease.hold_for_deltas/2`) until the
  recalculation after the queueing settles it, and the group's orchestrator
  settles any left behind on its two-minute tick
  (`ManagedDeployments.settle_delta_statuses/1`).
  A product's settings are two LiveViews, General (`live/product/settings.ex`)
  and API keys (`live/product/api_keys.ex`), sharing their title and tabs from
  `components/product_settings.ex`. General is titled cards in two columns,
  like the device page's Settings tab, and draws its toggles with
  `components/switch.ex`. Anything there that changes every device, or can't
  be undone, asks first in a `Dialog.confirm/1` that one assign drives
  (`@confirm` on General, `@dialog` on API keys); each event that opens one
  checks the same permission as the event that acts. API keys uses it for its
  create form and deactivating a key too, and for the one-time key, which sets
  `dismissible` to false: no Cancel, and Escape and a click outside do
  nothing, so a stray click can't throw the key away. The dialog must not
  clip, because the API keys role picker is a popover that hangs past the
  footer. Health profiles, anomalies and outliers are switched and edited on
  the Health signals page's Settings tab (see `anomalies.ex` and
  `health_detections.ex` above), not here. The Device files card, only where
  the instance takes device files, sets how long stored files are kept
  (`products.device_file_days_to_keep`) and asks first when a shorter time
  would delete some.
- `controllers/` — JSON API (`controllers/api/`) and others. The API's
  devices list casts its filters with `DeviceFiltering.cast_filters/1`, as
  the web UI casts them with `parse_filters/1`, but answers a key that isn't
  a filter, or a value its filter can't take, with a 422 rather than dropping
  it; the scripts list does the same with `ScriptFiltering.filters/0`. So a
  new filter is taken by the API at once, and `api_spec_test.exs` fails until
  the spec documents it.
- `plugs/`, `router.ex`, `endpoint.ex`, `device_endpoint.ex`,
  `health_check_endpoint.ex`, `auth*.ex`.

## Tooling & running locally

- **Toolchain via [mise](https://mise.jdx.dev/)** (`.tool-versions`): Elixir
  1.20 / OTP 29, Erlang 29, Node 24. If mise isn't shell-activated, run mix
  through it: `mise x -- mix <task>`.
- **Services:** `docker compose up -d` starts PostgreSQL and ClickHouse.
- **First-time setup:** `mix setup` (fetches deps, runs `ecto.setup`, builds
  assets).
- **Run:** `mix phx.server` (or `iex -S mix phx.server`); dashboard at
  http://localhost:4000.
- **Env:** `DATABASE_URL` (Postgres), `CLICKHOUSE_URL` (ClickHouse) — defaults
  point at the docker-compose services.

## Conventions

- **Formatting:** `mix format`. The formatter runs the **Quokka** plugin
  (a Styler-style rewriter — it reorders aliases, rewrites pipes, normalizes
  module structure) plus the LiveView HTML formatter. Let it reshape your code;
  don't fight its output.
- **Static checks — run `mix check` locally before every PR; CI runs the
  equivalent steps individually:**
  - `mix compile --warnings-as-errors`
  - `mix format --check-formatted`
  - `mix deps.unlock --check-unused`
  - `mix dialyzer`
  - `mix credo --min-priority low`
  - `mix spellweaver.check` — spell check (cspell). New proper nouns / technical
    terms go in `.cspell.json`.
- **Icons:** `lucide-<icon>[--<weight>]` classes come from
  `assets/vendor/lucideicons.js`, which only generates a class for each SVG in
  `deps/lucide/icons`. Lucide renames icons between releases, and a class whose
  icon is gone renders as nothing, so `NervesHubWeb.LucideIconsTest` fails on
  any class with no SVG behind it. A line icon draws its stroke at 1/16 of its
  size and never under 1px: plain `lucide-<icon>` is that weight, `--bold` is
  for a selected nav item or an icon under 16px, and `--thin` for 32px and up.
  `--fill` fills the glyph in, for a closed shape that shows something is on
  (a starred organization's star); an open glyph like a chevron fills oddly.
  Every icon is a Lucide glyph, either a `lucide-*` span or `<.icon name="…">`
  (`NervesHubWeb.Components.Icons`, which names the ones used across pages).
  The glyph is a mask filled with `currentColor`, so a `text-*` class colours
  it, never `stroke-*` or `fill-*`. Inline SVG is for logos and illustrations.
  A `<.button>` holding only an icon sets `square`, or it comes out shorter
  than the text buttons beside it. A file picker is `<.button type="label">`
  with `for` set to the upload's ref.
- **Fonts:** Inter (the sans) and JetBrains Mono (`--font-mono`) are vendored
  in `priv/static/fonts/`, each straight from its upstream release with its OFL
  license, and declared with `@font-face` in `assets/css/app.css`. `@theme`
  sets `--font-sans` to Inter, so `font-sans` (stepping back out of mono) is
  Inter rather than Tailwind's system-ui stack. The maintenance page declares
  Inter in its own inline CSS (`MaintenanceEndpoint` serves `fonts` for it).
  JetBrains Mono has no variable woff2, so only the weights mono text uses are
  there (400, 500, 600); a heavier or italic mono style needs its file added.
  xterm and chart.js draw on a canvas, so they name the font themselves in
  `assets/js` and wait for it with `whenFontsLoaded`.
  Self-hosted instances may have no internet access, so don't load fonts or
  other assets from a third-party CDN.
- **Type sizes and card corners:** sizes off Tailwind's scale are named in the
  `@theme` block of `assets/css/app.css`, so use the name, not a bracketed
  size: `text-ui` (13px interface text, with `/4` or `/4.5` for its line
  height), `text-label` (the 11px uppercase label over a column or a figure),
  `text-2xs` (11px that isn't a label: a keyboard key, a count badge, a
  chart's legend; nothing smaller outside a chart), five headings
  (`text-home-title`, `text-page-title`, `text-section-title`,
  `text-card-title` for a card, list, panel or top bar title, and
  `text-group-title`), and three figures (`text-figure-xl`, `text-figure`,
  `text-figure-sm`). A count on a card is the sans at the token's weight; a
  value read as a reading is `font-mono text-figure font-normal`. Every card,
  panel and dashed placeholder is `rounded-card` (4px), along with its
  `rounded-t-card` header and `rounded-b-card` footer. Controls keep
  `rounded`, menus `rounded-md`, meters `rounded-full`, and checkboxes and
  legend swatches `rounded-xs`.
- **The instance's name:** NervesHub also runs under other names
  (NervesCloud), so text a person reads, on a page, in a flash or an error, or
  in a message sent to Slack, Teams or Discord, names the instance with
  `NervesHub.Branding.friendly_platform_name()` (`FRIENDLY_PLATFORM_NAME`), not
  "NervesHub". Call it as the text is built, never in a module attribute, which
  would fix the name at compile time. Docs, API spec descriptions, user agents
  and links to the NervesHub documentation keep the name.
- **Boundaries:** contexts (`lib/nerves_hub/`) hold business logic; web modules
  stay thin and call into them. Match the surrounding module's conventions,
  error handling, and naming rather than importing your own.
- **Authorization** is declared, so forgetting it fails the build. A browser
  can send a LiveView any event, shown on the page or not, so every clause of
  a LiveView's `mount/3`, `handle_params/3`, `handle_event/3` and
  `handle_progress/3`, a LiveComponent's `handle_event/3` and
  `handle_progress/3`, and a device tab's `hooked_event/3` and
  `handle_progress/3` carries a decorator (`NervesHubWeb.AuthorizationDeclared`):
  - `@decorate requires_permission(:"device:update")` for anything that needs
    a permission. It checks before the body runs, so don't also call
    `authorized!/2` at the top of the body.
  - `@decorate requires_membership()` for what any member may do on an
    organization's pages: reading, paging, filtering, opening a form.
  - `@decorate requires_no_permission()` outside any organization, or for a
    clause that only passes the event on.
  - `@decorate authorizes_in_body(:reason)` when the permission depends on
    what the body loads or on the params. The body must then call
    `authorized!/2` itself.

  Every controller action is covered the same way by a plug
  (`NervesHubWeb.ControllerAuthorizationDeclared`): `require_permission`,
  `require_membership`, or `plug(:require_no_permission, :reason)` for
  sign-in pages and requests that prove themselves (a Slack signature). A
  refusal raises `NervesHubWeb.UnauthorizedError` everywhere.
- **Async work in LiveViews is traced.** `use NervesHubWeb, :live_view`,
  `:live_component` and `tab_component:` import `start_async` and
  `assign_async` from `NervesHub.Telemetry.AsyncTrace` in place of
  `Phoenix.LiveView`'s, so a task's queries join the trace of the callback
  that started it. Call them bare: `Phoenix.LiveView.start_async` written
  out, or a module that imports `Phoenix.LiveView` itself, runs untraced.
  The span is named for what the async is, so put which one after a `:` in
  a string name (`"load_chart:#{key}"`) or after the first element of a
  tuple (`{:send_test, id}`). There's no traced `stream_async`, since
  nothing uses one. A LiveComponent's `update` runs during the render, after
  the callback's span has ended, so `NervesHub.Telemetry.ComponentTrace`
  opens a span for it under the callback that rendered it. Its handlers have
  to be attached before `OpentelemetryPhoenix`'s.
- Never weaken a test, disable a lint, or add a suppression to get green — if
  you're blocked, say so.

### Cross-application contracts

A NervesHub cluster can be joined by other applications, which call context
functions over `:erpc` rather than reimplementing them. Distributed Erlang gives
no compile-time link, so **a context function can have no caller in this
repository and still be in use.** Renaming or removing one does not fail here;
it fails at runtime, in a deployment this repository cannot see.

Such a function says so in its `@doc`, in these words:

> Called over `:erpc` by other applications in the cluster

**Do not remove a function carrying that line because a search finds no local
caller.** That is what it is telling you. `grep -rn "Called over \`:erpc\`" lib/`
lists them.

When writing one:

- **Say it in the `@doc`**, using the line above so it can be found, along with
  what the caller uses it for and that having no local caller is expected.
- **Return plain maps, not schema structs.** A struct on a node that does not
  define its module is a map with a `__struct__` key pointing at nothing, which
  callers then work around.
- **Treat the return shape as published.** Adding a key is safe. Renaming or
  removing one breaks a caller you cannot see, so it needs a coordinated
  release.
- **Pin the shape in a test**, so a change that would break a remote caller
  fails here instead.

Keeping the marker in the `@doc` rather than in a list here is deliberate: the
fact belongs next to the code it constrains, and a list would go stale the
moment a consumer changed.

## Testing

- **Setup once:** `MIX_ENV=test mix test.setup`. **Run:** `mix test`.
- Postgres tests use the Ecto SQL **Sandbox**. Prefer running the full suite for
  a package you touch over a scoped module run — scoped passes hide breakage
  outside their scope.
- **Case templates** (`test/support/`):
  - `NervesHub.DataCase` — context / DB tests.
  - `NervesHubWeb.ConnCase` — controller tests. `NervesHubWeb.ConnCase.Browser` —
    UI / LiveView tests with PhoenixTest (see below).
  - `NervesHubWeb.ChannelCase` — channel tests.
  - `NervesHub.Fixtures` for fixtures; `SocketClient` simulates a real device
    connection.
- **The OpenAPI spec is checked against real responses.**
  `test/nerves_hub_web/api_spec_test.exs` checks that every documented path is
  routed, every schema example fits its schema, and no two schemas share a
  title (the spec keys them by title, so one would replace the other). It also
  sends real requests through
  `NervesHubWeb.APISpecAssertions.assert_documented_response/2`, which fails
  on an undocumented status code, a field sent but not documented, or one
  documented but never sent. A change to an API response or status code
  updates the spec in the same PR, and a new endpoint adds a case there.
  Record timestamps (`inserted_at`, `updated_at`) are naive and go out with
  no offset, so their schemas use `SchemaHelpers.naive_timestamp/1`, not
  `format: :"date-time"`.
- **UI / LiveView tests use [`PhoenixTest`](https://hexdocs.pm/phoenix_test).**
  Browser-style tests (`use NervesHubWeb.ConnCase.Browser`) drive the app through
  one high-level, page-oriented API that behaves the same on dead and live views,
  so you rarely touch `Phoenix.LiveViewTest` element/render plumbing directly.
  Start with `visit("/path")`, then:
  - **Assert:** `assert_has("selector", text: "…")`, `refute_has/…`,
    `assert_path("/…")`.
  - **Interact:** `click_button` / `click_link`, `fill_in` / `select` / `check` /
    `uncheck`, `submit`, and `within("selector", fn -> … end)` to scope actions.

  Each call returns the session, so tests read as a `|>` pipeline. For the rare
  thing PhoenixTest doesn't cover, `unwrap(fn view -> … end)` drops down to
  `Phoenix.LiveViewTest` (both are imported by `ConnCase.Browser`) — reach for it
  only for the gaps.
- **Tests don't depend on the date they run.** ClickHouse can drop a row older
  than its table keeps (the `ttl:` in its migration) as it's written, so date a
  row a test writes there back from now, never on a fixed date. A test of
  something that counts days back from today gives it the time zone
  `NervesHub.Support.Utils.midday_time_zone/0`, so midnight can't pass in the
  middle. Where the code reads the UTC date itself, the test calls
  `NervesHub.DataCase.wait_out_midnight/0` first.
- **Tracing tests** capture spans by pointing the SDK's own batch processor at
  the test process (`:otel_batch_processor.set_exporter(:otel_exporter_pid,
  self())`), then in `on_exit` at an exporter that declines to start. Every
  test shares that processor, so these modules can't be async. `config/test.exs`
  lifts its queue limit: with the limit, the spans the rest of the suite makes
  fill the buffer, and the processor drops the tracing test's own.
- **Known-flaky / environment-dependent (not code smells):**
  - **ClickHouse is eventually consistent.** Connection-history and Insights
    tests assert with `assert_eventually`; under a loaded runner they can fail
    and pass on re-run / in isolation. Verify with a re-run before assuming a
    regression.
  - **Firmware delta tests need `fwup` + `mtools` + `xdelta3` + `detools` installed.** (`detools` is pinned in `mise.toml`, so `mise install` fetches it; otherwise `pip install detools`. ESP-IDF deltas use it rather than xdelta3, because that is the format `esp_delta_ota` reads on the device.)
    Without them, a couple of `NervesHub.Firmwares.UpdateToolTest` cases fail
    locally — an environment failure, not a code one.

## CI

`.github/workflows/ci.yml`, by job:

- **Compile & Test** — the static gate (compile `--warnings-as-errors`, format,
  `deps.unlock --check-unused`, spellweaver, `credo --min-priority low`,
  dialyzer) plus the full suite, with Postgres + ClickHouse service containers.
- **Build & Publish Docker image** — builds and pushes the container image
  (on push, not PRs).
- **Submit Mix Dependencies** — submits the dependency graph; non-PR events only,
  because submission needs `contents: write`, which pull requests from forks
  don't get.
- **Dependency Review** — read-only review of a PR's dependency changes;
  `pull_request` only, so it works for outside contributors.

`.github/workflows/image-scan.yml` runs Trivy over the published image every day
and fails on a fixable critical or high finding. It doesn't block pull requests.

## Container image

The runtime image runs as uid 65532, not root. The app can only write to
`/app/tmp` and the system temp directory, so anything new that writes to disk has
to use one of those. It can't bind a port below 1024 unless the container runtime
allows it (see `DEVICE_PORT` in
[docs/runtime_configuration.md](docs/runtime_configuration.md)).

## Working here as an agent

- Read the actual code and trace call paths before changing anything; confirm
  helpers/types exist rather than assuming.
- One concern per change; leave unrelated problems as noted follow-ups.
- Document as you go — doc comments on anything public, and update touched docs
  (including this file).
- Flag security-relevant surface area (new inputs/endpoints/authz checks,
  anything touching secrets or crypto) when handing off.
