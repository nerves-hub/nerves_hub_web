# Cross-node Messaging

NervesHub moves messages between nodes two ways: `Phoenix.PubSub` and the
[`group`](https://hex.pm/packages/group) library. This document covers which
one carries what, how to choose for something new, and what to know when a
message does not arrive.

## Why there are two

A NervesHub cluster is asymmetric. A large fleet runs **many device nodes**,
each terminating a slice of the device socket connections, and **few web
nodes** serving the dashboard, API and CLI. Most internal messaging is between
a single device and whatever UI happens to be watching it — a device sends a
heartbeat, a health report or a stream of console bytes, and zero or one web
node has a LiveView or user channel open for it.

`Phoenix.PubSub` (the `pg` adapter) broadcasts every message to the pub/sub
server on **every** node, which then filters by local subscription. Subscribing
is free and node-local; publishing costs one message per node. For a per-device
topic with no watcher — the common case — every device event is shipped to all
N device nodes and discarded.

`Group.dispatch/3` inverts that. It delivers only to nodes holding a process
**joined** for a key, so a quiet device generates no cross-node traffic at all.
The cost moves to membership: a join or leave replicates to every node in the
cluster, and every node holds a row for every member.

## Choosing between them

> A topic earns `:group` when its **membership** is sparse and its **traffic**
> is not. Membership that tracks device connections never qualifies.

Sparse membership means the consumers exist only while somebody is looking —
an open LiveView, a live console session, an open shell. Membership that
follows device connections is the opposite: it churns with the fleet, on every
connect and disconnect, whether or not anyone is watching.

Both halves of the rule matter. A rarely-published topic gains nothing from
targeted dispatch, so it is not worth paying membership replication for.

### Reaching one device's connection

The consumer that lives as long as the connection is the device's own channel,
and messages for it are the case the rule turns away. Each `:group` member costs
about 450 bytes of ETS on every node that does not own it, so a key joined for
every connected device puts the whole fleet on every node.

When those messages are rare, a node-local `Phoenix.PubSub` subscription and a
broadcast is enough (the extensions `attach`/`detach` row below). When a user
action opens a stream of them, as a console session does, find the channel
first and then talk to its pid:

1. The channel subscribes to a per-device `Phoenix.PubSub` topic, which costs
   nothing off its own node.
2. The user side broadcasts a request carrying its own pid. Only the node
   holding the device has a subscriber, and it costs one message per node per
   user action.
3. The channel replies directly with its pid. Everything after goes straight to
   that pid, and a monitor on it is the liveness signal, which also reports a
   disconnect or a lost node without waiting on replication.

`NervesHub.Consoles.PubSub` is the worked example.

An extension cannot hand out the connection's pid, because its handlers run
wherever `NervesHub.DeviceLink` does, which need not be the node holding the
connection. The local shell broadcasts its input on the extensions topic
instead, and tells the device page when it attaches or detaches.

### What lives where

| Topic | Transport | Why |
| --- | --- | --- |
| `internal:device:<id>` — heartbeat, connection change, firmware validated, update progress, geo, logs | `:group` | Consumers are LiveViews and the events stream channel; usually none. Publishing is constant. |
| `device:console:<id>` — finding the device's console, and input from writers without a session | `Phoenix.PubSub`, then the channel's pid | The consumer is the device's own `ConsoleChannel`, alive for the whole connection. A session finds it with one broadcast and then sends to its pid; see [Reaching one device's connection](#reaching-one-devices-connection). |
| Console and local shell output, the device page's terminal events | `:group` | Members exist only during a live session or while a page is open; the output streams are chatty. |
| `device:<id>:extensions`, **device → web** (`health_check_report`) | `:group` | Members are LiveViews watching the device page. |
| `device:<id>:extensions`, **web → device** (`health:check`, per-device `attach`/`detach`, a page's `:watching` announcement to the paced extensions, local shell connect, locate and input) | `Phoenix.PubSub` | The consumer is the device's own `ExtensionsChannel`, alive for the whole connection. `:group` would replicate a join per connect and a leave per disconnect across the fleet, to target a handful of operator-triggered messages. |
| `product:<id>`, `firmware:<id>`, `product_notifications:<id>` | `:group` | Consumers are open LiveViews. |
| `access:device/<id>` — "check your access again" | `:group` | Members are open consoles, shells, device event streams and device pages. Published when the device's tags change, which decides which custom roles see it. |
| `script_runner:<id>` — bulk script run progress | `:group` | The only consumer is the run's own LiveView, usually none; a run publishes once per device and can be tens of thousands wide. |
| `orchestrator:deployment:<id>` | `:group` | A single consumer — the one orchestrator for that deployment group — fed by every device node. |
| CLI-session cache | `:group`, `"web"` cluster | Web-only state that should not exist on device nodes at all. |
| `product:<id>:extensions` | `Phoenix.PubSub` | One operator toggle must reach *every* online device in the product. Genuine dense fan-out. |
| `deployment:<id>` | `Phoenix.PubSub` | Multi-subscriber, not a sparse per-entity topic. |
| `org_membership:<org_id>:<user_id>` — role changed or member removed | `Phoenix.PubSub` | Members are that user's open pages in the org and their consoles, shells and event streams, so sparse, but it is published only when an admin changes a membership. `:group` would replicate a join and a leave on every org page load to target a handful of messages a day. |

## Clusters

`:group` scopes replication with named clusters.

| State | Cluster | Participating nodes |
| --- | --- | --- |
| Device ↔ UI topics (device, console, extension reports, product/firmware UI, orchestrator) | default (`nil`) | All |
| CLI-session cache | `"web"` | Web/all nodes only |

The **default** cluster needs no explicit `connect` — nodes join through
automatic peer discovery on `:net_kernel` nodeup — so device-side senders and
web-side consumers find each other with no wiring.

The **`"web"`** cluster is opt-in. `NervesHub.GroupClusterConnection` calls
`Group.connect(NervesHub.Group, "web")` on startup for non-device nodes, and
`NervesHub.CLISessionCache` is gated off device nodes. All three sit under `NervesHub.GroupSupervisor` with a
`:rest_for_one` strategy: `Group` owns their cluster and group membership in
ETS, so if it restarts they have to re-run `init/1` against the fresh tree.

Note that `Group.join/4` and `Group.leave/3` raise if the node is not connected
to the named cluster, while `Group.dispatch/4` does not — it simply finds no
members. A missing `"web"` connection therefore fails loudly on join and
silently on dispatch.

## The wrapper modules

Group keys never appear at call sites. Each domain owns its keys behind a small
API:

| Module | Covers |
| --- | --- |
| `NervesHub.Devices.PubSub` | `internal:device:<id>` |
| `NervesHub.Consoles.PubSub` | Console and local-shell streams, and finding a device's console or attached shell |
| `NervesHub.Extensions.PubSub` | Per-device extension traffic, both directions, and the product-wide topic |
| `NervesHub.Products.PubSub` | `product:<id>` |
| `NervesHub.Accounts.PubSub` | `org_membership:<org_id>:<user_id>`, `access:device/<id>` |
| `NervesHub.Firmwares.PubSub` | Firmware delta build status |
| `NervesHub.DeploymentOrchestratorEvents` | Orchestrator events |
| `NervesHub.ProductNotifications` | Product notifications (in-module) |

Each module's `@moduledoc` carries the reasoning for its own keys — read those
before changing one.

Two conventions run through all of them:

- **Keys use `/` as the separator** (`internal:device/<id>`, `user:console/<id>`),
  because `/` is Group's hierarchy separator and keeps prefix queries
  available.
- **The `%Phoenix.Socket.Broadcast{}` `topic` string is preserved** as the
  original `Phoenix.PubSub` topic (`internal:device:<id>`, with a colon), so
  receivers that pattern-match on it keep working. Key and topic are different
  strings on purpose.

## Self-exclusion

`Phoenix.PubSub`'s `broadcast_from(self(), ...)` excludes the publishing
process. `Group.dispatch/4` has no equivalent, so flows that relied on it use
one of three approaches:

- **Pid exclusion** — `Products.PubSub.broadcast_from/3` iterates
  `Group.members/3` and sends to every pid except `self()`. The publisher is
  genuinely also a subscriber here: firmware create and delete run inside the
  Firmware LiveView, which is subscribed to the product and already refreshes
  from the mutation's own result.
- **Origin-node stamping** — `CLISessionCache` puts `node()` in the message and
  drops it on receipt when it came from itself, because the local write
  already happened inline.
- **Direction split** — `Extensions.PubSub` splits the per-device extensions
  topic by direction, so the device-side channel is never a member of the group
  it publishes reports to.

## One owner per CLI login

`CLISessionCache` keeps a copy of every CLI login on every web node, so any
node can look one up by its confirmation code. Copies alone can't keep a
change to a login atomic, though: two nodes confirming the same login at once
would each read `:waiting` and mint an API token, and a poll reaching a node
the `:collected` write hadn't reached yet would hand the token out again.

So every change to a login runs on one node, its owner, through
`CLISessionCache.get_and_update/2`. The owner is the cache in the
`"cli_session_cache/owners"` group (`"web"` cluster) that wins a highest random
weight hash of the login's token and its node's name. Every node computes the
same order from the same membership, and when a node joins or leaves, only the
logins it wins or held move. The call names the operation as
`{module, function, args}` rather than passing a function, because a function
fails with `:badfun` on a node running another build.

A cache joins the owners group only after its warm-up, so it never owns a
login before holding a copy of it. Nodes on a release from before owners
existed never join, so they're never asked; they make their own changes
locally, as before, and race with everyone else until the rollout completes.

If the owner's cache has gone or its node can't be reached, the caller asks
the next cache in the order, which is what every other node does too. An owner
that took the call and is slow to answer isn't replaced, since it may already
have acted: the call exits after five seconds. Two nodes can still pick
different owners for a login while a membership change is on its way to them,
and while the cluster is split.

## When a message does not arrive

`:group` membership replicates asynchronously over Erlang distribution. Most
surprises trace back to that.

**Console liveness is a probe.** The console tab locates the device's console
channel and monitors the pid that answers. A console that does not answer
within a second reads as unavailable, and a disconnect arrives as the
monitor's DOWN rather than through replication. When the monitored channel
goes away the tab locates again before giving up, because a device that
reconnected may already have a new one.

**Shell liveness is a probe and two events.** The shell tab broadcasts a locate
that only an attached `LocalShell` extension answers, and a shell that does not
answer within a second reads as unavailable. After that the extension tells the
page when it attaches or detaches, and a `connection:change` to offline covers a
device that drops without detaching. Nothing monitors the connection, so if a
node dies before its devices are marked offline, the tab shows the shell until
they are.

Nothing uses `Group.monitor/2` at the moment. Since 0.3 a repeat call from the
same process for the same pattern is a no-op, so a new caller does not need to
unregister first.

**Busy distribution links.** `Group.dispatch/4` never blocks the sender. When
the distribution buffer to a node is full, the message is dropped and Group
disconnects from that node, then retries the connection. The disconnect takes
everything else on that link with it, `Phoenix.PubSub` and ProcessHub included.
Group logs a warning naming the node (`busy dist link to …; disconnecting`).

**Cold start.** A freshly started web node does not exchange CLI-session
writes with peers until `"web"` membership propagates. `CLISessionCache`
retries its warm-up for about 1.25 s to cover this, and doesn't own logins
until it is done.

**Rolling deploys.** The two transports do not talk to each other. While a
rollout has nodes on both sides of a change to which transport carries a topic,
mixed-version pairs will not exchange that topic's messages: console and shell
I/O, live device updates in the UI, health reports and CLI-session
writes all degrade for the duration and recover once the rollout
completes. Worth knowing before changing a topic's transport, and worth
mentioning in release notes when you do.

**Upgrading `:group`.** A release that changes Group's replication protocol
cannot talk to the one before it; 0.2 to 0.3 did. Nodes on different versions
never discover each other, so every `:group` topic behaves like a transport
change for the length of the rollout. Any other release in the cluster that
runs Group as `NervesHub.Group` has to move to the same version in the same
deploy, or its traffic stays cut off until it does.

**Orchestrator failover.** Device nodes dispatch orchestrator events to the
node holding that deployment group's orchestrator. When ProcessHub moves or
restarts it, there is a window where events land nowhere. The orchestrator's
two-minute backup timer bounds this to a delayed update rather than a lost one.

## The dependency

`:group` is pre-1.0 and now carries console I/O, health reporting, the
CLI-session auth cache. It is pure Elixir with no
transitive dependencies and the `~> 0.3.1` requirement is tight, but its
releases should be tracked and upgrades reviewed rather than taken
automatically. The test suite runs on a single node and cannot catch a
replication protocol change, so check the changelog for one before upgrading.

`NervesHub.GroupSupervisor` caps Group's replica oplog. The library prunes it by
count only, and at the default cap it holds about 300 MiB of ETS per node once
churn fills it, whether or not anything is still joined.

It also slows Group's heartbeats. Each shard heartbeats every peer node once per
anti-entropy interval, so idle traffic grows with the number of nodes: about
1.4 KiB/s of payload per peer at the 1 s default, more on the wire once headers
and ACKs are counted. `GroupSupervisor` sets 5 s, inside a 30 s peer lease, at
the cost of a dropped replica message waiting up to 5 s for repair. A connected
node that does not run Group is probed on the same interval.
