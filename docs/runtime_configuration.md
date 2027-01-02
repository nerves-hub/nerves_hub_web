# Runtime configuration

Everything in [`config/runtime.exs`](../config/runtime.exs) is read when the
release boots, so it can be changed by restarting a node rather than rebuilding
an image. This document lists the environment variables it reads, their
defaults, and what they do.

A few conventions used below:

- **Prod only** marks a variable that is only read when `MIX_ENV=prod`. In
  `dev` and `test` the equivalent setting comes from `config/dev.exs` or
  `config/test.exs` and the variable is ignored.
- **Required** marks a variable read with `System.fetch_env!/1` — the node
  refuses to boot without it (in the cases where it applies at all).
- Boolean variables are compared against the exact string `"true"`. Anything
  else, including `"1"` and `"TRUE"`, counts as false.
- Integer variables are parsed strictly. A non-numeric value crashes the boot.

## Minimum production configuration

A single-node deployment serving both the dashboard and devices needs:

```
SECRET_KEY_BASE=...
LIVE_VIEW_SIGNING_SALT=...
HOST=mynerveshub.com
DATABASE_URL=postgres://...
```

plus a TLS key and certificate for the device endpoint (see
[Device endpoint](#device-endpoint)) and, if you are not storing firmware on
local disk, the [S3 settings](#firmware-and-archive-uploads).

## Application role

A production cluster is asymmetric: device nodes terminate device socket
connections, web nodes serve the dashboard, API and CLI and run the deployment
orchestrators. `NERVES_HUB_APP` picks which supervision tree a node starts.

| Variable | Default | Description |
| --- | --- | --- |
| `NERVES_HUB_APP` | `all` | One of `all`, `web`, `device`. Any other value raises at boot. `all` runs both roles in one node, which is the usual choice for a self-hosted instance. |
| `DEPLOY_ENV` | the Mix env | Free-form name for the deployment. Used as the Sentry environment name. |

## Maintenance mode

For taking the whole platform offline on purpose. Set `MAINTENANCE_MODE=true` on
every node and restart them. Leave the rest of the environment as it is: it is
still read at boot, it just isn't connected to anything. Unset the variable and
restart to come back.

A node in this mode starts only `NervesHubWeb.MaintenanceEndpoint`. It doesn't
connect to PostgreSQL or ClickHouse, run migrations or background jobs, join the
cluster, or start the deployment orchestrators.

| Variable | Default | Description |
| --- | --- | --- |
| `MAINTENANCE_MODE` | `false` | Serve only the maintenance page. |
| `STATUS_PAGE_URL` | — | Where the page and the API's error send people for progress. Without it, the link is left out. Anything not starting `https://` or `http://` raises at boot. |

What each role listens on:

| `NERVES_HUB_APP` | Port | Serves |
| --- | --- | --- |
| `all`, `web` | `HTTP_PORT`, then `PORT`, then `4000` | The maintenance page. |
| `device` | `DEVICE_HOST_STATUS_PORT`, default `4040` | The same responses, on the port its health checks already use. |

The device endpoint doesn't listen in any role, since its TLS handshake needs
the database. Devices find it closed and keep retrying, and those connecting to
the web host get a 503.

What comes back, on every path and method:

- `/status/alive` and the other health check paths return 200, without checking
  the database. A load balancer would otherwise stop sending traffic to the node,
  and nobody would see the page. Any alert or readiness check that relies on these
  paths to detect a lost database can't while this is set.
- `/api/*`, and any request whose `Accept` header mentions JSON, gets a 503 with
  the API's error shape.
- Everything else gets a 503 with the maintenance page, which needs nothing but
  the node itself. It uses `FRIENDLY_PLATFORM_NAME` and `WEB_TITLE_SUFFIX`.

Every 503 carries `Retry-After: 300`.

## Web endpoint

Prod only. Configures `NervesHubWeb.Endpoint`, and is only read when
`NERVES_HUB_APP` is `all` or `web`.

| Variable | Default | Description |
| --- | --- | --- |
| `WEB_HOST` / `HOST` | — (**required**) | Hostname the dashboard is served on, e.g. `mynerveshub.com`. `WEB_HOST` wins; boot raises if neither is set. |
| `HTTP_PORT` / `PORT` | `4000` | Port the HTTP listener binds to. |
| `WEB_PORT` | `443` | Port used when generating URLs. Set this when a proxy terminates TLS on a different port than the one the app binds. |
| `WEB_SCHEME` | `https` | Scheme used when generating URLs. |
| `SECRET_KEY_BASE` | — (**required**) | Phoenix secret key base. Generate with `mix phx.gen.secret`. |
| `LIVE_VIEW_SIGNING_SALT` | — (**required**) | LiveView signing salt. |
| `WEB_FORWARDED_IP_HEADER` | `x-forwarded-for` | Header carrying the address a device connected from, for devices that reach the web endpoint rather than the device endpoint. TLS is terminated ahead of this endpoint, so the socket's peer is whatever terminated it. Must start with `x-`, because Phoenix passes a socket only those headers — Fly's `fly-client-ip` never arrives and raises at boot if named. Set to `none` when the endpoint is exposed directly, since nothing is overwriting the header there and it holds whatever the device chose to send. |
| `WEB_FORWARDED_IP_TRAILING_HOPS` | `0` | How many entries at the end of that header were added by infrastructure rather than by the device. The address is counted from the right, so this decides which entry is read. Fly.io appends two, the address it observed and then the app's own anycast address, so it needs `1`; a proxy that appends only its own observation needs `0`. Confirm it against a real request, because the wrong count records a plausible looking address belonging to the wrong machine. |
| `WEB_RATE_LIMIT_BY_FORWARDED_IP` | `false` | Whether the API rate limiter buckets by `WEB_FORWARDED_IP_HEADER` rather than by the socket's peer. Separate from naming the header because the two carry different risk: an address that is only recorded can be wrong without consequence, while one the limiter believes lets a caller forge a header and pick its own bucket. Until this is on, `NervesHubWeb.Plugs.Attack` throttles by the peer, which behind a load balancer is one shared bucket for every caller. Set it once something in front is known to overwrite the header. Raises at boot if set while the header is `none`. |

Devices that reach this endpoint rather than the device endpoint upgrade to a
websocket here, so [Websocket compression](#websocket-compression) is applied to
this listener as well.

## Device endpoint

Prod only. Configures `NervesHubWeb.DeviceEndpoint`, and is only read when
`NERVES_HUB_APP` is `all` or `device`. This endpoint always serves HTTPS
directly — it terminates mutual TLS itself and cannot sit behind a proxy that
terminates TLS for it, because device certificates are the authentication
mechanism (see [Device authentication](device_authentication.md)). It can sit
behind one that passes the connection through, in which case `DEVICE_PROXY_PROTOCOL`
is how a device's own address survives the hop.

| Variable | Default | Description |
| --- | --- | --- |
| `DEVICE_HOST` | `WEB_HOST`, then `HOST` | Hostname devices connect to, e.g. `device.mynerveshub.com`. Boot raises if none of the three is set. |
| `DEVICE_PORT` | `443` | Port the device HTTPS listener binds to. The Docker image runs as a non-root user, so the default only works where the container runtime sets `net.ipv4.ip_unprivileged_port_start` to allow it, as Docker does. Elsewhere the node fails to boot, so set a port of 1024 or above and map 443 to it. |
| `DEVICE_SSL_KEY` | — | Base64-encoded private key. Written to `/app/tmp/ssl_key.crt` at boot. |
| `DEVICE_SSL_KEYFILE` | `/etc/ssl/$DEVICE_HOST-key.pem` | Path to the private key, used when `DEVICE_SSL_KEY` is unset. Boot raises if the file does not exist, unless `DEVICE_TLS_FROM_CLUSTER` is true. |
| `DEVICE_SSL_CERT` | — | Base64-encoded certificate. Written to `/app/tmp/ssl_cert.crt` at boot. |
| `DEVICE_SSL_CERTFILE` | `/etc/ssl/$DEVICE_HOST.pem` | Path to the certificate, used when `DEVICE_SSL_CERT` is unset. Boot raises if the file does not exist, unless `DEVICE_TLS_FROM_CLUSTER` is true. |
| `DEVICE_SSL_CACERTFILE` | the `castore` CA bundle | Path to a CA bundle. Boot raises if the file does not exist. |
| `DEVICE_TLS_FROM_CLUSTER` | `false` | Take the endpoint's key and certificate from a TLS provider in the cluster, and install each renewal without a restart. See [Renewing the certificate without a restart](#renewing-the-certificate-without-a-restart). |
| `DEVICE_TLS_PEMFILE` | `/app/tmp/device_tls.pem` | The one file the listener reads its key and chain from when `DEVICE_TLS_FROM_CLUSTER` is true. Seeded from the `DEVICE_SSL_*` keypair at boot when it does not exist yet. |
| `DEVICE_TLS_POLL_INTERVAL` | `300` | Seconds between asking the provider for the keypair. A provider can also announce a new one, which is fetched straight away. |
| `DEVICE_TLS_BOOT_TIMEOUT` | `120` | Seconds to wait at boot for a provider's first keypair when there is none to start with. Boot fails once it passes. |
| `DEVICE_ENABLE_TLS_13` | `false` | When false, the endpoint enforces TLS 1.2. Turn it on only if every device runs OTP >= 25.1 — older OTP 25 releases can break negotiating 1.3 or 1.2. See [erlang/otp#6492](https://github.com/erlang/otp/issues/6492#issuecomment-1323874205). When true, the endpoint also issues TLS 1.3 session tickets that carry the device's certificate, so a reconnecting device can resume instead of repeating the full handshake. A resumed handshake skips `verify_fun`; the certificate is still checked against the database when the socket connects. |
| `DEVICE_TLS_SESSION_TICKET_SEED` | — | Session ticket key shared by every device endpoint node, so any node can resume a ticket another issued, including across deploys. At least 64 bytes; generate one with `mix phx.gen.secret`. Unset, each node makes its own and a device only resumes on the node that issued its ticket. **Whoever holds it can mint a ticket for any device's certificate and connect as that device without its key**, so keep it with the most sensitive secrets. Changing it voids every ticket, and devices fall back to a full handshake. Only read when `DEVICE_ENABLE_TLS_13` is true. |
| `DEVICE_SHARED_SECRETS_ENABLED` | `false` | Allow devices to authenticate with a shared secret instead of a certificate. Easier onboarding, weaker authentication. A device may ask for at most 10,000 PBKDF2 iterations and a 64 byte key in `x-nh-alg`; NervesHubLink sends 1,000 and 32 unless its app sets otherwise. A device asking for more is refused and logged as `:key_derivation_out_of_range`. |
| `DEVICE_HOST_STATUS_PORT` | `4040` | Port for the plain-HTTP health check endpoint. Only started when `NERVES_HUB_APP=device`. |
| `DEVICES_WEBSOCKET_HOST` | `DEVICE_HOST`, then `WEB_HOST`, then `HOST` | Host shown in the UI's device connection instructions. Read in every environment. |
| `DEVICE_ENDPOINT_REDIRECT` | `https://docs.nerves-hub.org/` | Where a plain browser request to the device endpoint is redirected. |
| `DEVICE_CONNECT_RATE_LIMIT` | `100` | Maximum device connections accepted per second. Read in every environment. |
| `DEVICE_PROXY_PROTOCOL` | — | Set to `v2` when a load balancer passes TLS through to this endpoint and announces the device with a PROXY protocol v2 header, which is read underneath `:ssl` before the TLS handshake, so session tickets work behind the balancer too. Only `v2` is supported; version 1 cannot be read without risking a read into the handshake that follows it, and any other value raises at boot. Turning it on is a flag day: a balancer sending the header to a listener that is not expecting it looks like a malformed ClientHello, and a listener expecting one that never arrives waits until it times out. On Fly.io keep it in `fly.toml` `[env]` beside the `proxy_proto` handler so each machine picks up the pair together — `fly secrets set` without `--stage` restarts the fleet before the handler exists. |

### Renewing the certificate without a restart

Restarting a device node to pick up a renewed certificate disconnects every
device on it. With `DEVICE_TLS_FROM_CLUSTER=true` it does not have to: the
listener reads its key and chain from `DEVICE_TLS_PEMFILE`, and
`NervesHub.DeviceTLS.Reloader` replaces that file and clears `:ssl`'s PEM cache
whenever there is a new keypair. New handshakes get the new certificate, and
connected devices keep the one they negotiated until they next reconnect.

The keypair comes from a TLS provider: a separate application that joins the
same cluster and knows where certificates come from, whether that is an ACME
client, a certificate manager's agent or a secrets store. Every keypair is
checked before it is installed -- that the key matches, the chain is in order,
the certificate is in date and covers `DEVICE_HOST` -- and one that fails is
logged and left out, keeping the one already installed.

Both sides join the `:pg` scope `:nerves_hub_device_tls`:

| Message | From | To | Reply |
| --- | --- | --- | --- |
| `{:nerves_hub_device_tls, 1, :fetch, installed_sha1}` | each device node, by `GenServer.call` | a member of `:providers` | `{:ok, %{key_pem: binary, chain_pem: binary}}`, `:unchanged`, or `{:error, reason}` |
| `{:nerves_hub_device_tls, 1, :changed, sha1}` | a provider | every member of `:consumers` | none; the node fetches |

`installed_sha1` is the lowercase hex SHA-1 of the DER of the leaf the node
serves, or `nil`. A provider that does not speak version `1` replies
`{:error, {:unsupported_version, versions}}`. See `NervesHub.DeviceTLS.Cluster`
for the details.

The keypair crosses Erlang distribution, which is no wider than the cluster's
trust already is: anything holding the cookie can run code on a device node.

### Websocket compression

Prod only. Devices reach either endpoint, so these are read once and applied to
both listeners.

Per-message deflate is negotiated when the socket asks for it and the listener
allows it. The device sockets always ask, so these variables decide what
happens. Devices need no change either way: a client that offers the extension
to a listener that does not answer with it sends uncompressed frames instead.

Compression is not free. Bandit holds a zlib deflate and inflate context per
connection for as long as the device stays connected, which measured end to end
is 271KB per device at zlib's `mem_level` of 8, or around 375MB of
`:erlang.memory(:system)` on a node holding 1400 devices.

| Variable | Default | Description |
| --- | --- | --- |
| `DEVICE_WEBSOCKET_COMPRESSION` | `true` | Whether the listener negotiates per-message deflate at all. Turning it off gives back the zlib contexts and spends more bandwidth instead. |
| `DEVICE_WEBSOCKET_DEFLATE_LEVEL` | `6` | zlib compression level, `0` to `9`. `6` is the level zlib's own default resolves to, so leaving it unset changes nothing. |
| `DEVICE_WEBSOCKET_DEFLATE_MEM_LEVEL` | `4` | zlib memory level, `1` to `9`, which sizes the deflate hash table. Lower than zlib's own default of 8 because device frames are small and repetitive: over a representative mix of heartbeats, progress and health reports, `4` emits byte-identical output and costs 121KB less per connection. |

Both levels are checked at boot. zlib does not reject an out of range value
until a device upgrades to a websocket, so an unchecked one would fail every
device connection instead of failing the boot.

### Socket drainer

Read in every environment. On shutdown a device node disconnects its sockets in
batches so that reconnecting devices spread across the remaining nodes instead
of arriving all at once.

| Variable | Default | Description |
| --- | --- | --- |
| `DEVICE_SOCKET_DRAINER_BATCH_SIZE` | `1000` | Sockets closed per batch. |
| `DEVICE_SOCKET_DRAINER_BATCH_INTERVAL` | `4000` | Milliseconds between batches. |
| `DEVICE_SOCKET_DRAINER_SHUTDOWN` | `30000` | Milliseconds to allow for draining before shutdown continues regardless. |

## Database

Prod only, apart from the TLS settings, which are computed in every
environment.

| Variable | Default | Description |
| --- | --- | --- |
| `DATABASE_URL` | — (**required**) | Postgres connection URL. |
| `DATABASE_SSL` | `true` | Connect over TLS. Set to anything but `"true"` to disable. |
| `DATABASE_PEM` | — | Base64-encoded PEM bundle of CA certificates to verify the server against. Without it the system CA store is used. |
| `DATABASE_CERT_SELF_SIGNED` | `false` | Verify a self-signed server certificate against the first certificate in `DATABASE_PEM` rather than doing normal peer verification. Only meaningful with `DATABASE_PEM`. |
| `DATABASE_POOL_SIZE` | `20` | Connections per pool. |
| `DATABASE_POOL_COUNT` | `1` | Number of pools. |
| `DATABASE_INET6` | `false` | Connect over IPv6. |
| `DATABASE_AUTO_MIGRATOR` | `true` | Run pending Postgres migrations on boot. |

## Clustering

Every node joins one Erlang cluster: web and device nodes, and any other
application that works alongside NervesHub. A single node needs none of this.
Each node needs a name, the cluster's shared cookie, and a way to find the other
nodes.

### Node names and the cookie

The release's start script ([`rel/env.sh.eex`](../rel/env.sh.eex)) reads these,
not `config/runtime.exs`. A node is named `$APP_NAME@<address>`. Without
`APP_NAME` and an address, it starts without distribution and joins no cluster.

| Variable | Default | Description |
| --- | --- | --- |
| `APP_NAME` | — | The node's basename, shared by the nodes of one deployment, such as `nerves-hub-web` for web nodes and `nerves-hub-device` for device nodes. |
| `PRIVATE_IP` | — | The address other nodes reach this one at. |
| `POD_IP` | — | Used when `PRIVATE_IP` is unset. On Kubernetes, set it from the downward API (`status.podIP`). |
| `RELEASE_COOKIE` | random, fixed when the release is built | The shared secret that lets nodes connect. Every node built from the same image shares the default. Set it when something built separately, such as another application, joins the cluster. |

Anything holding the cookie can run code on every node, and Erlang distribution
traffic isn't encrypted. Keep it on a private network, or one with an encrypted
overlay.

### Finding the other nodes

| Variable | Default | Description |
| --- | --- | --- |
| `CLUSTER_STRATEGY` | `postgres` | `postgres`, `dns`, or `postgres,dns` to run both. Any other value raises at boot. |
| `DNS_CLUSTER_QUERY` | — | Names to look up, comma separated, when `CLUSTER_STRATEGY` includes `dns`. An entry is a name, such as `nerves-hub.internal`, or `basename@name` for nodes whose basename differs from this node's. Boot raises if `dns` is chosen without it, if it is set without `dns`, or if an entry is malformed. |

Neither strategy disconnects a node because discovery stopped seeing it. A node
leaves the cluster when it stops or when Erlang distribution loses it. A node
that is shutting down still needs the cluster: it hands its deployment
orchestrators to another node, and keeps serving devices while it drains their
connections.

#### Postgres

The default, and the one to start with. Every 5 seconds, each node announces its
name with `NOTIFY` on the channel `nerves_hub_clustering`, using the
[database](#database) settings, and connects to every name it hears. Nodes with
different basenames find each other without being told about them, and another
application joins by listening on the same channel.

Each node holds two extra database connections for this. `LISTEN` doesn't work
through a connection pooler in transaction mode, such as PgBouncer, so
`DATABASE_URL` must reach Postgres directly. If it can't, use DNS.

#### DNS

Every 5 seconds, each node looks up the names in `DNS_CLUSTER_QUERY` and
connects to `basename@address` for each IPv4 and IPv6 address it gets back. The
basename comes from the entry, or is this node's own. This suits a platform that
keeps a name resolving to every node:

- **Kubernetes**: a headless Service for each deployment.
- **Fly.io**: `<app>.internal`, which resolves to every running Machine in the
  app.

Names are looked up exactly as written, without the search domains in
`/etc/resolv.conf`, so on Kubernetes use the Service's full name.

On Kubernetes, give each deployment a headless Service of its own. Keep it
separate from the Service that routes traffic, which shouldn't send requests to
pods that aren't ready:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: nerves-hub-web-cluster
  namespace: nerves-hub
spec:
  clusterIP: None
  # Starting and terminating pods stay in DNS, so a node is found before it is
  # ready and kept while it shuts down.
  publishNotReadyAddresses: true
  selector:
    app: nerves-hub-web
  ports:
    - name: epmd
      port: 4369
```

and set, on the pods:

```yaml
env:
  - name: APP_NAME
    value: nerves-hub-web
  - name: POD_IP
    valueFrom:
      fieldRef:
        fieldPath: status.podIP
  - name: CLUSTER_STRATEGY
    value: dns
  - name: DNS_CLUSTER_QUERY
    value: nerves-hub-web-cluster.nerves-hub.svc.cluster.local
```

When deployments have different basenames, list each one on every node, with
its basename:

```
DNS_CLUSTER_QUERY=nerves-hub-web@nerves-hub-web-cluster.nerves-hub.svc.cluster.local,nerves-hub-device@nerves-hub-device-cluster.nerves-hub.svc.cluster.local
```

A hidden node (one started with `-hidden`) is only connected to the nodes it
finds itself, not to the nodes they're connected to. So list every deployment it
needs to reach.

#### Moving from Postgres to DNS

Run both while the cluster moves over, so that no node loses sight of the rest:

1. Create the DNS names, then deploy every node with `CLUSTER_STRATEGY=postgres,dns`
   and `DNS_CLUSTER_QUERY`. Nodes still on Postgres alone find the new ones over
   Postgres.
2. Check that every node lists the others: `Node.list()` (and
   `Node.list(:hidden)` for hidden nodes) from a remote console.
3. Deploy with `CLUSTER_STRATEGY=dns`. Nodes from step 1 and step 3 find each
   other over DNS.

Every application in the cluster has to finish step 1 before any of them takes
step 3. A node that only uses Postgres can't find one that only uses DNS.

## Analytics (ClickHouse)

Prod only. Analytics — device connection history, metric history, error
reports, the Insights pages and the device message log — are enabled by setting
`CLICKHOUSE_URL`. With it unset the feature is off and none of the other
variables here are read.

Leaving it unset costs metric *history*: the device health tab's charts, and
nothing else. Current metric values, the devices-list metrics filter and
`metric:` advanced queries all read PostgreSQL and keep working. The `metrics`
extension is not offered to devices at all without it, so they report metrics
through `health` instead.

| Variable | Default | Description |
| --- | --- | --- |
| `CLICKHOUSE_URL` | — | ClickHouse connection URL. Setting it enables analytics. |
| `CLICKHOUSE_CA_PEM` | — | Base64-encoded PEM bundle of CA certificates to verify ClickHouse against. Replaces the system CA store for those connections rather than adding to it, so set it only for a ClickHouse behind a private CA, such as Scaleway Data Warehouse. |
| `ANALYTICS_POOL_SIZE` | `10` | Connections per pool. |
| `ANALYTICS_POOL_COUNT` | `1` | Number of pools. |
| `ANALYTICS_AUTO_MIGRATOR` | `true` | Run pending ClickHouse migrations on boot. |
| `ANALYTICS_BUFFER_MAX_BATCH_SIZE` | `1000` | Rows buffered before a write is flushed. |
| `ANALYTICS_BUFFER_MAX_DELAY_MS` | `500` | Milliseconds before a partial batch is flushed anyway. |
| `ANALYTICS_BUFFER_MAX_SIZE` | `50000` | Buffer ceiling, for when ClickHouse is unreachable. The oldest rows are dropped once the buffer passes it. |
| `DEVICE_MESSAGES_MAX_PAYLOAD_BYTES` | `8192` | How much of a single device message body is stored. Longer bodies are truncated. |

## Firmware and archive uploads

`FIRMWARE_UPLOAD_BACKEND` is prod only; the size limits apply in every
environment.

| Variable | Default | Description |
| --- | --- | --- |
| `FIRMWARE_UPLOAD_BACKEND` | `local` | `local` or `S3`. Any other value raises at boot. |
| `FIRMWARE_UPLOAD_MAX_SIZE` | `200000000` | Maximum firmware upload size in bytes (200MB). |
| `ARCHIVE_UPLOAD_MAX_SIZE` | `200000000` | Maximum archive upload size in bytes (200MB). |

### Local backend

| Variable | Default | Description |
| --- | --- | --- |
| `FIRMWARE_UPLOAD_PATH` | — | Directory firmware and archives are written to. Must be on storage that persists across restarts, and shared between nodes if you run more than one. The Docker image runs as uid 65532, which has to be able to write here, so a volume written by an older image needs `chown -R 65532:65532`. |

### S3 backend

| Variable | Default | Description |
| --- | --- | --- |
| `S3_BUCKET_NAME` | — (**required** for S3) | Bucket firmware and archives are stored in. |
| `S3_ACCESS_KEY_ID` | — | Access key. Leave both key variables unset to use the instance's ambient credentials (IAM role, environment, etc.). |
| `S3_SECRET_ACCESS_KEY` | — (**required** if `S3_ACCESS_KEY_ID` is set) | Secret key. |
| `S3_REGION` | ex_aws default | Bucket region. |
| `S3_HOST` | ex_aws default | Endpoint host, for S3-compatible services. |
| `S3_HTTP2_ENABLED` | `false` | Let uploads and deletes use HTTP/2 with endpoints that offer it (Scaleway Object Storage and Tigris do, AWS S3 does not). Off by default, so they use HTTP/1.1. Devices downloading firmware through presigned URLs are unaffected. |
| `S3_BUCKET_AS_HOST` | `false` | Generate presigned URLs with the bucket as the host, for providers that address buckets that way. |
| `S3_DOWNLOAD_HOST` | — | Hostname to hand out in presigned download URLs, for a CDN or proxy in front of the bucket. The URL is signed for the bucket's virtual-hosted endpoint and only then rewritten to this host, because such a proxy forwards the query string but addresses the bucket itself. Refuses to boot alongside `S3_BUCKET_AS_HOST`. |

## Email

Prod only. Without `SMTP_SERVER` the mailer is left unconfigured and no mail is
sent. The addresses and names below are read in every environment.

| Variable | Default | Description |
| --- | --- | --- |
| `SMTP_SERVER` | — | SMTP relay host. Setting it enables the SMTP adapter and makes the other `SMTP_*` variables required. |
| `SMTP_PORT` | — (**required** with `SMTP_SERVER`) | Relay port. |
| `SMTP_USERNAME` | — (**required** with `SMTP_SERVER`) | Relay username. |
| `SMTP_PASSWORD` | — (**required** with `SMTP_SERVER`) | Relay password. |
| `SMTP_SSL` | `false` | Use implicit TLS. STARTTLS is always attempted regardless, with peer verification against the system CA store. |
| `SMTP_TLS_VERSIONS` | — | Comma-separated TLS versions, e.g. `tlsv1.2,tlsv1.3`. Unset lets the TLS stack choose. |
| `FROM_EMAIL` | `no-reply@nerves-hub.org` | From address on outgoing mail. |
| `EMAIL_SENDER` | `NervesHub` | Display name on outgoing mail. |
| `SUPPORT_EMAIL_PLATFORM_NAME` | `NervesHub` | Product name used in email bodies. |
| `SUPPORT_EMAIL_ADDRESS` | — | Support address offered to recipients. |
| `SUPPORT_EMAIL_SIGNOFF` | — | Sign-off line at the end of email bodies. |

## Accounts and sessions

| Variable | Default | Description |
| --- | --- | --- |
| `SIGN_UP_METHODS` | — | Comma-separated ways anyone can create an account: `password` (the sign up form) and `google` (Google sign-in, which needs `GOOGLE_CLIENT_ID`). `none`, or leaving it unset, keeps sign up to people with a pending invite, who can always create an account either way. An unknown value stops the node from starting. Prod only. |
| `OPEN_FOR_REGISTRATIONS` | `false` | The older way of opening sign up. When `SIGN_UP_METHODS` isn't set, `true` means `password`, plus `google` if `GOOGLE_CLIENT_ID` is set. Prod only. |
| `GOOGLE_CLIENT_ID` | — | Setting it enables "Sign in with Google". It only accepts an address Google has verified, and only signs in to an existing account once that account is linked to the Google account, which its owner does by signing in with the account's password, or resetting it, after the Google attempt. It creates accounts only when `SIGN_UP_METHODS` includes `google` or the address has a pending invite; while neither `SIGN_UP_METHODS` nor `OPEN_FOR_REGISTRATIONS` is set, the node warns about this when it starts. |
| `GOOGLE_CLIENT_SECRET` | — | OAuth client secret. |
| `SESSION_COOKIE_DOMAIN` | — | Scopes the session cookie to a parent domain, e.g. `.example.com`, so a sibling subdomain can read it. Used for shared-session SSO between apps. |
| `SESSION_COOKIE_KEY` | `_nerves_hub_key` | Name of the session cookie. Set it when another NervesHub on a sibling host scopes its cookie to a shared parent domain: the browser sends both, the server reads the first, and forms fail CSRF with a 403 whenever it picks the other instance's. |
| `LOGIN_RETURN_URLS_ALLOWED_LIST` | — | Comma-separated URLs that login is allowed to return to. Anything not listed is refused. |

## Device data retention and housekeeping

Read in every environment. Several of these bound the work done by an Oban cron
job in a single run — raise the limits if a table is growing faster than the
job can trim it.

| Variable | Default | Description |
| --- | --- | --- |
| `HEALTH_CHECK_DAYS_TO_RETAIN` | `7` | Days of device health records kept. Does not cover metrics: those are in ClickHouse and expire on that table's own TTL, fixed at 30 days when the table is created. |
| `DEVICE_HEALTH_DELETE_LIMIT` | `100000` | Rows deleted per truncation run. |
| `DEVICE_CONNECTION_UPDATE_LIMIT` | `100000` | Stale connection rows updated per run. |
| `UPDATE_ATTEMPTS_DAYS_TO_KEEP` | `365` | Days a firmware update attempt is kept after it ends. An update still in progress is never deleted. |
| `DEVICE_LAST_SEEN_UPDATE_INTERVAL_MINUTES` | `15` | How often a connected device's `last_seen_at` is written. Lower values mean fresher data and more writes. |
| `DEVICE_LAST_SEEN_UPDATE_INTERVAL_JITTER_SECONDS` | `300` | Random spread added to that interval so a fleet does not write in lockstep. |
| `TRUNCATE_AUDIT_LOGS_ENABLED` | `false` | Delete old audit log entries. Off means audit logs are kept forever. |
| `TRUNCATE_AUDIT_LOGS_DEFAULT_DAYS_KEPT` | `30` | Days of audit log kept, for organizations that have not set their own retention. |
| `CLEAN_UP_SOFT_DELETED_DEVICES` | `false` | Let the cron job hard-delete devices that have been soft deleted. |

## Device extensions

Read in every environment. Extensions are negotiated per device; these are the
instance-wide intervals.

| Variable | Default | Description |
| --- | --- | --- |
| `FEATURES_GEO_INTERVAL_MINUTES` | `0` | How often a device reports its location. `0` means once, on connection. |
| `FEATURES_HEALTH_INTERVAL_MINUTES` | `60` | How often a device reports health metrics. |
| `FEATURES_HEALTH_UI_POLLING_SECONDS` | `60` | How often the health pages refresh. |
| `FEATURES_HEALTH_FIRST_CHECK_WINDOW_SECONDS` | `60` | After a device connects, it is asked for a health report at a random point in this window, so a fleet that reconnects together doesn't report together. A device whose page is open is asked straight away. `0` asks every device straight away. |
| `FEATURES_METRICS_INTERVAL_MINUTES` | `15` | How often a device on the `metrics` extension reports, while nobody has its page open. |
| `FEATURES_METRICS_UI_POLLING_SECONDS` | `60` | How often it reports while somebody does. |
| `FEATURES_METRICS_FIRST_CHECK_WINDOW_SECONDS` | `60` | The same window for the `metrics` extension's first report. |
| `EXTENSIONS_LOGGING_DAYS_TO_KEEP` | `3` | Days of device logs kept. |
| `DEVICE_FILES_ENABLED` | `false` | Let devices send files to this instance, for products that turn the `file_uploads` extension on. They're kept where firmware is (`FIRMWARE_UPLOAD_BACKEND`), which has to enforce what each upload is signed for, and not every S3-compatible service does. Run `NervesHub.Uploads.check_signed_uploads()` in a remote console before setting it; see [device_files.md](device_files.md#what-storage-has-to-do). Limits are set per organization, with `NervesHub.Accounts.set_org_file_limits/2`. |

## Device metrics

Read in every environment. Metric names come from the device, and they become a
`LowCardinality` ClickHouse column, JSONB keys in PostgreSQL, and entries in the
advanced-query autosuggest list, so one confused client can widen all three
permanently. A report carrying more names than this is trimmed to the first
`DEVICE_METRICS_MAX_KEYS_PER_REPORT` in sorted order, and the product's
operators get a notification saying what was dropped.

A device that stays under that limit on every report can still use new names
every time, by putting a counter or a timestamp in them, and ClickHouse keeps
30 days of each. So a product's devices may also hold at most
`DEVICE_METRICS_MAX_KEYS_PER_PRODUCT` names between them, besides the default
set that NervesHubLink sends. A name holds its place until no device in the
product has reported it for 30 days. New names past the limit are dropped, the
rest of the report is stored, and the product's operators get a notification.

Names longer than 64 bytes are dropped whatever these are set to. That limit is
not configurable: it exists to protect a column type, not to express a policy.

| Variable | Default | Description |
| --- | --- | --- |
| `DEVICE_METRICS_MAX_KEYS_PER_REPORT` | `20` | Most metric names stored from one report. Raise it for genuinely wide devices. |
| `DEVICE_METRICS_MAX_KEYS_PER_PRODUCT` | `50` | Most metric names, besides the default set, one product's devices may hold between them over 30 days. Keep it above the per-report limit, with room for a firmware release that renames its metrics. |

## Health evaluation

Read in every environment. A device's health and metrics reports don't judge its
health themselves. They queue an evaluation on the node they arrived at, and a
fixed number of workers run what is queued. See
`NervesHub.Devices.HealthEvaluation.Queue`.

Each running evaluation holds one analytics connection at a time, so keep the
concurrency below `ANALYTICS_POOL_SIZE` × `ANALYTICS_POOL_COUNT`. The node logs a
warning on boot if it isn't.

| Variable | Default | Description |
| --- | --- | --- |
| `HEALTH_EVALUATION_CONCURRENCY` | half the analytics pool, at most `10` | Evaluations run at once on each node. |
| `HEALTH_EVALUATION_MAX_AGE_SECONDS` | `60` | How long an evaluation may wait to start before it is dropped. The readings are stored either way, and the device's next report judges them. |

## Outliers

Read in every environment. Outliers are devices whose metrics are unlike the
others on the same firmware and memory size: devices unlike their peers under
the devices list's Needs attention tab, the Detections tab of a product's
Health signals page and the Device health signals card on its Insights page, and the
peers on a device's Health tab. Those pages and the devices list's peek work
them out from ClickHouse as they open, and the peers detector does once an
hour, keeping what it finds as anomalies for Needs attention
([anomalies.md](anomalies.md#the-peers-detector)), so they need analytics. With
this off, no product shows them and none of them is read, the peers detector
ends what it kept, and a product's General settings say they're off for the
platform. Each product can also turn them off for itself there.

| Variable | Default | Description |
| --- | --- | --- |
| `OUTLIERS_ENABLED` | `true` | Compare devices with their peers. Any value but `true` turns it off for every product. |

## Anomalies

Read in every environment. Anomalies are a device's metrics leaving the range
they usually read (see [anomalies.md](anomalies.md)). With them on, each product
sets whether its devices are judged. The basic detector, the one that ships with
NervesHub, is one of the detectors that can raise them. They need analytics, as
the readings and ranges are in ClickHouse.

| Variable | Default | Description |
| --- | --- | --- |
| `ANOMALIES_ENABLED` | `true` | Anomalies for the instance. Any value but `true` turns them off: no product is judged or shows any, whatever its own setting, and none can be switched on or put in preview. Each product keeps its setting and its anomalies for when they're turned on again. |
| `ANOMALIES_BASIC_DETECTOR` | `true` | Whether the basic detector raises anomalies, in every product that isn't off. `false` leaves them to another detector in the cluster. Either way, while anomalies are on, it still checks the anomalies it already has open until they end, and members of a product that's on see those until then. Any value but `true` or `false` stops the node from booting. |

## Alarm detections

Read in every environment. Every alarm a device raises opens a health detection,
one per name, and each time it comes back after staying clear it opens another
(see [health_detections.md](health_detections.md#alarms)). The alarm names come
from the device, so these limits keep a device that invents names, or an alarm
that keeps coming back, from adding rows without end.

| Variable | Default | Description |
| --- | --- | --- |
| `ALARM_DETECTIONS_MAX_NAMES_PER_DEVICE` | `10` | Most alarm names one device holds: open, dismissed and not cleared yet, or made in the last day. A new name past it opens no detection, so it doesn't count toward the device's health status. The device's product gets a notification, and the node logs a warning. The alarm itself is still kept. Raise it for devices that put an argument in their alarm names, such as one alarm per sensor. |
| `ALARM_DETECTIONS_MAX_EPISODES_PER_DAY` | `48` | Most episodes one alarm name opens on a device in a day, one every half hour. Past it, a raise carries the alarm's latest episode on, so the alarm still counts, as one longer episode. |

Each must be a whole number, 1 or more, or the node doesn't boot.

## Firmware formats

Read in every environment. Both formats are experimental, and each also has to
be enabled per product once the instance allows it.

| Variable | Default | Description |
| --- | --- | --- |
| `ESP_IDF_FIRMWARE_ENABLED` | `false` | Accept ESP-IDF application images (`.bin`). See [ESP-IDF support](esp_idf_support.md). |
| `ATOMVM_FIRMWARE_ENABLED` | `false` | Accept AtomVM images. See [AtomVM support](atomvm_support.md). |

## Deployments

| Variable | Default | Description |
| --- | --- | --- |
| `DEFAULT_LIFO_DEPLOYMENT_QUEUE` | `false` | New deployment groups default to a last-in-first-out update queue, so the most recently connected devices are updated first. |

## Webhooks

Read in every environment. See [Webhooks](webhooks.md).

| Variable | Default | Description |
| --- | --- | --- |
| `WEBHOOKS_ALLOW_PRIVATE_DESTINATIONS` | `false` (`true` in dev) | Whether webhooks may deliver to loopback, private, link-local and other non-public addresses. Off, a webhook can only reach public addresses: a URL with a literal private address is refused when saved, and a host name is resolved at delivery and refused if any address it resolves to is private. That is what stops a member of any organization pointing a webhook at the cloud metadata service or another internal service. Turn it on for a self-hosted instance whose receivers are on its own network, and only if every member of every organization on the instance is trusted to reach that network. |

## Slack

Read in every environment. See [Slack](slack.md) for creating the Slack app these come from. The integration is hidden unless `SLACK_CLIENT_ID` and `SLACK_CLIENT_SECRET` are set, along with `SLACK_SIGNING_SECRET`, `SLACK_APP_TOKEN`, or both.

| Variable | Default | Description |
| --- | --- | --- |
| `SLACK_CLIENT_ID` | — | The Slack app's client ID, from its **Basic Information** page. |
| `SLACK_CLIENT_SECRET` | — | The Slack app's client secret, used to exchange an install's code for its bot token. |
| `SLACK_SIGNING_SECRET` | — | The Slack app's signing secret. Requests to `/integrations/slack/` without a valid signature are refused, and without it those URLs answer 404. |
| `SLACK_APP_TOKEN` | — | An app-level token (`xapp-…`, with the `connections:write` scope), for an instance Slack cannot reach. When set, each web node opens two Socket Mode connections to Slack and gets Slack's events, button clicks and slash commands over them, instead of at `/integrations/slack/`. See [Slack](slack.md#an-instance-slack-cannot-reach-socket-mode). |
| `SECRETS_ENCRYPTION_KEY` | — (a fixed key in dev and test) | 32 random bytes, base64 encoded (`openssl rand -base64 32`). Encrypts secrets NervesHub holds for others, such as Slack bot tokens, before they are stored. Also encrypts each user's two-factor authentication secret, so two-factor authentication is only offered when it is set. Required in prod when `SLACK_CLIENT_ID` is set. Changing it makes the stored secrets unreadable, so connected workspaces would have to be connected again, and users with two-factor authentication on could only sign in with a recovery code, then set their authenticator app up again. |

## Branding and UI

Read in every environment.

| Variable | Default | Description |
| --- | --- | --- |
| `WEB_TITLE_SUFFIX` | `NervesHub` | Suffix on browser page titles. |
| `FRIENDLY_PLATFORM_NAME` | `NervesHub` | The name the instance uses for itself in what it tells people, such as Slack messages ("Open in NervesHub"), the Slack pages, and text in the web UI. |
| `LOGO_URL` | — | Logo used in the UI. |
| `LOGO_URL_LIGHT` | `LOGO_URL` | Logo for light mode. |
| `LOGO_URL_DARK` | `LOGO_URL` | Logo for dark mode. Set both light and dark to serve a different image per theme. |
| `MAPBOX_ACCESS_TOKEN` | — | Enables the map on the device page. Without it, location is shown as text. |
| `FEATUREBASE_APP_ID` | — | Enables the Featurebase feedback widget. |
| `FEATUREBASE_SIGNING_TOKEN` | — | Signing key used to identify the logged-in user to Featurebase. |

### Iroh endpoints

Read in every environment. The Iroh Endpoints page lets an organization manage
its own relays.

| Variable | Default | Description |
| --- | --- | --- |
| `ORG_IROH_ENDPOINTS_UI_ENABLED` | `false` | Show the Iroh Endpoints page. |
| `ORG_IROH_ENDPOINTS_INFO_URL` | — | Where this deployment sends people who want to know about its relays — a hosted offering's page, or an internal runbook. |
| `ORG_IROH_ENDPOINTS_INFO_LABEL` | host of the URL above | Link text for that URL. |

## Logging

`LOG_LEVEL` is read in every environment; the logfmt formatter is prod only.

| Variable | Default | Description |
| --- | --- | --- |
| `LOG_LEVEL` | Mix env default | Elixir logger level, e.g. `debug`, `info`, `warning`, `error`. |
| `LOG_INCLUDE_MFA` | `false` | Include the module, function and arity in log metadata. |
| `LOGGER_EXCLUSIONS` | — | Comma-separated telemetry events to stop logging, written dotted, e.g. `nerves_hub.devices.connect,nerves_hub.devices.disconnect`. Useful for quieting per-device connection churn on a large fleet. The full list of events is in [`NervesHub.Logger.attach/0`](../lib/nerves_hub/logger.ex). |

## Error reporting and tracing

Read in every environment.

| Variable | Default | Description |
| --- | --- | --- |
| `SENTRY_DSN_URL` | — | Sentry DSN. Without it, nothing is sent. |
| `SENTRY_ENABLE_LOGGING` | `false` | Forward logs at `info` and above to Sentry, not just exceptions. |
| `SENTRY_ENABLE_TRACING` | `false` | Send traces to Sentry via OpenTelemetry. |
| `SENTRY_TRACING_RATE` | `0.05` | Fraction of traces kept for device connections and messages, deployment orchestrators, and queries and LiveView async work outside any request. Health checks, static files, device heartbeats and Oban's own polling queries are never kept. Analytics buffer flushes to ClickHouse, the health and metrics reports, alarms, log lines and network identities devices send all day (with the health evaluation each health report queues), and the progress a device reports through an update (`fwup_progress`, `update_progress`), are kept at this rate or 1%, whichever is lower. See `NervesHub.Telemetry.TracesSampler`. |
| `SENTRY_REQUEST_TRACING_RATE` | `1.0` | Fraction of traces kept for web UI and API requests and LiveView events. |
| `SENTRY_JOB_TRACING_RATE` | `1.0` | Fraction of traces kept for Oban jobs. |
| `OTLP_ENDPOINT` | — | Send traces to an OTLP collector over HTTP instead. Only used when `SENTRY_ENABLE_TRACING` is off; with neither set, trace export is disabled entirely. |
| `OTLP_SAMPLER_RATIO` | — | Fraction of root traces sampled, as a float, e.g. `0.05`. Must contain a decimal point. |
| `OTLP_AUTH_HEADER` | — | Name of an auth header to send with exports, e.g. `authorization`. |
| `OTLP_AUTH_HEADER_VALUE` | — | Value for that header. |
| `STATSD_HOST` | — | Setting it enables StatsD metrics. |
| `STATSD_PORT` | `8125` | StatsD port. |
