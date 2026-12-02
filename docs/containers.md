# Containers as Components

A Linux device that runs its application as containers (Docker, Podman) can
report each one as a component, using nothing beyond what the
[`components` extension](components.md) already carries: a snapshot lists the
containers, `versions` says which image each one runs, `state` says whether it
is running and healthy, and readings carry what it uses.

This is a convention on top of [components.md](components.md), not a separate
protocol. Updating a container's image isn't in the protocol yet;
[Updating containers](#updating-containers) describes how it is meant to work,
since it decides what a device should report today.

## Which containers to list

List the **long-running services**: the containers a Compose file or a restart
policy keeps up. Leave out one-off containers (`docker run --rm`, a migration
job, a build), and containers that only exist while something else is
running.

A container a snapshot stops listing goes Missing until somebody forgets it,
so one-off containers would pile up as missing components. A service removed
on purpose goes Missing the same way; forget it once it's gone for good.

## Identity

| Field | Value |
| --- | --- |
| `namespace` | `container` |
| `vendor` | The registry's host, as the image reference names it: `ghcr.io`, `registry.example.com:5000`. Write Docker Hub's as `docker.io`, including official images, which have no host in a short reference. Send `local` for an image built on the device. |
| `model` | The repository, without the host, tag or digest: `nerves-hub/nerves-hub`, `library/postgres`. |
| `serial` | `<project>/<service>` for a Compose service, `shop/web`, or the container's name when Compose doesn't run it. A service scaled to more than one replica lists each one, with the number Compose gives it: `shop/web/2`. |
| `name` | Optional. What the application calls the service, if that reads better than the model. |
| `address` | Optional. The runtime: `docker` or `podman`. |

`serial` is a **name**, never the container ID. Every update recreates the
container with a new ID, so an ID would make each update a new component and
leave the old one Missing. The project goes in front because two Compose
projects on one device can both have a `web` service.

`vendor` and `model` follow the image, so a service moved to another registry
or repository keeps its history but shows under its new model on the
product's Components page.

## Versions

```json
"versions": {
  "image": "2.6.0",
  "image_digest": "sha256:9f2c6e1d4b...",
  "image_id": "sha256:4b1e07a3c2..."
}
```

| Key | Value |
| --- | --- |
| `image` | What a person reads: the image's `org.opencontainers.image.version` label when it has one, otherwise the tag it runs under (`beae951`). |
| `image_digest` | The digest of the manifest the image was pulled by, from `RepoDigests` in `docker image inspect`. Leave it out for an image loaded from a file or built on the device, which has none. |
| `image_id` | The image's ID, the digest of its config (`docker image inspect --format '{{.Id}}'`). Every image has one. |

Send all three. `image` alone can't tell two images apart: a tag can be moved
to another image, and `latest` usually is. A new image changes `image_id`,
and `image_digest` when it was pulled, even when its tag doesn't change, so
the component's history shows every image it ran.

## State

Send both states in every snapshot, so they can't drift, and a
[`components:state`](components.md#componentsstate) change as the runtime
reports it (`docker events`, `podman events`).

| State | Values | `detail` |
| --- | --- | --- |
| `status` | Docker's: `created`, `running`, `paused`, `restarting`, `exited`, `dead`. A Podman client maps its own to these (`stopped` is `exited`). | For `exited`, the exit code: `exit code 137`. |
| `health` | `starting`, `healthy`, `unhealthy`. Leave it out for a container with no health check. | For `unhealthy`, the first line of the failing check's output. |

## Readings

| Reading | Unit | Notes |
| --- | --- | --- |
| `cpu` | percent | A share of the whole device, 0 to 100. `docker stats` gives a share of one core, so divide it by the number of CPUs. |
| `memory_mb` | MB | The container's memory use. |
| `restart_count` | | How many times the runtime has restarted it. Starts again from 0 when the container is recreated. |

Once a minute is plenty, batched into one
[`components:readings`](components.md#componentsreadings) message for every
container.

## Reachable

`reachable: false` means the device can't ask the runtime about the container:
the daemon is down or its socket doesn't answer. Every container then shows
"can't reach it". A container that is stopped is still reachable: its
`status` says `exited`.

## Example

```json
{
  "namespace": "container",
  "vendor": "ghcr.io",
  "model": "nerves-hub/nerves-hub",
  "serial": "shop/web",
  "name": "Web",
  "address": "docker",
  "versions": {
    "image": "beae951",
    "image_digest": "sha256:9f2c6e1d4b...",
    "image_id": "sha256:4b1e07a3c2..."
  },
  "state": {"status": "running", "health": "healthy"}
}
```

## What NervesHub still needs

- **State that counts.** An `exited`, `dead` or `unhealthy` container shows
  as Working, because state never changes a component's status. It needs
  per-model rules for which state values are a Warning or an Error, or faults
  raised per component.
- **Units** for `cpu` and `memory_mb`, which the web UI shows without one
  today.
- **Commands**, such as restarting a container. The extension has no message
  from NervesHub to a component.
- **Updating**, described below.

## Updating containers

Not in the protocol yet. Container images would go out the way other
component artifacts are planned to: a deployment release carries the device's
firmware and one artifact per model, and an update counts as done once the
component reports the version it carried.

A container image can come from either of two places.

**An image reference.** NervesHub stores a reference such as
`ghcr.io/nerves-hub/nerves-hub:beae951@sha256:9f2c...` and hosts nothing. The
device pulls the image from the registry itself, and only the layers it
doesn't already have are downloaded.

**An uploaded image archive.** The output of `docker save` (or an OCI image
layout), gzipped and uploaded. NervesHub hosts it as it does firmware, and the
device downloads it and loads it (`docker load`). This is for devices that
can't reach the registry, or images they have no credentials for. The whole
image is downloaded every time.

Either way:

- **The image is pinned by its digest.** A tag can be moved after a release is
  made, and devices updating over several days would then run different
  images. The release stores the digest: either the reference is given with
  `@sha256:...`, or NervesHub looks the tag up once, when the artifact is
  added. NervesHub can only look up tags on a registry it can read, and a
  lookup is a request to an address someone typed, so it follows the rules
  webhooks follow (public addresses only, unless the instance allows others).
- **An update is confirmed by the version the component reports.** For a
  reference, that is `image_digest`. A loaded image has no `image_digest`, so
  for an archive it is `image_id`, which NervesHub reads from the archive when
  it is uploaded.
- **The device pulls with its own registry credentials.** NervesHub holding
  credentials for private registries, and handing them to devices, is a later
  step with secrets of its own to look after.
- **Architectures.** A reference to a multi-platform image works on every
  device, which pulls its own platform. An archive holds one platform, which
  NervesHub reads from it on upload and checks against the device before
  sending it.
- **The device recreates the service itself.** The image is only half of a
  container: its ports, volumes and environment are in the Compose file on the
  device. The device changes the service's image and recreates it
  (`docker compose up -d <service>`), keeping the old image until the new
  container is running, and healthy if it has a health check, and going back
  to the old image if it isn't.
- **Integrity.** The runtime checks a pulled image against its digest. An
  archive is checked against the SHA-256 NervesHub records when it is
  uploaded.
