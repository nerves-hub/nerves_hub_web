# Containers as Components

A Linux device that runs its application as containers (Docker, Podman) can
report each one as a component, using nothing beyond what the
[`components` extension](components.md) already carries: a snapshot lists the
containers, `versions` says which image each one runs, `state` says whether it
is running and healthy, and readings carry what it uses.

This is a convention on top of [components.md](components.md), not a separate
protocol. A release can send a container a new image;
[Updating containers](#updating-containers) says how, and what a device
should report so NervesHub can tell it took.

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
| `image` | What a person reads, and what NervesHub's pages show as the container's version: the image's `org.opencontainers.image.version` label when it has one, otherwise the tag it runs under (`beae951`). |
| `image_digest` | The digest of the manifest the image was pulled by: the part after `@` in the `RepoDigests` entry (from `docker image inspect`) for the repository the container runs, such as `sha256:9f2c...`. An image can have several entries, and each starts with its repository, so never send one whole. Podman lists two for a multi-platform image pulled by tag, the index's digest and its platform's manifest's; send either. Leave it out for an image loaded from a file or built on the device, which has none. |
| `image_id` | The image's ID as the runtime reports it (`docker image inspect --format '{{.Id}}'`). Every image has one. Podman and Docker's classic image store report the digest of the image's config. Docker's containerd image store, the default on new installs, reports the digest of its manifest or index instead. Send whichever the runtime gives. |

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
| `health` | `starting`, `healthy`, `unhealthy`. Leave it out for a container with no health check. | For `unhealthy`, the first line of the failing check's output, cut to 255 characters. A longer `detail` gets the change dropped. |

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
- **Signed images**, so a device can refuse one NervesHub was told to send by
  somebody who shouldn't have. See [On the device](#on-the-device).

## Updating containers

A container image goes out as every component artifact does, in the frames
under [Updates](components.md#updates).

Versions are added on the model's page, under the product's Components. A
deployment release carries the device's firmware plus one artifact per model
and `versions` key, and one image per container: never an archive and a
registry image for the same one, since the container runs only one of them. A
device gets its firmware first, then the list of its release's artifacts, and
updates its containers in the order it chooses. An update counts as done once
the component reports, under that key, the version the artifact carries.

A container image can come from any of three places, picked when the version
is added.

**From its registry.** NervesHub stores a reference such as
`ghcr.io/nerves-hub/nerves-hub:2.6.1` and hosts nothing. The device pulls the
image from the registry itself, and only the layers it doesn't already have
are downloaded.

**From its index.** For a private image, which NervesHub can't read. Somebody
who can pull it saves the index the tag points to, exactly as the registry
serves it, and uploads that file on the model's page:

```sh
docker buildx imagetools inspect docker.io/acme/web:1.4.0 --raw > index.json
```

CI sends the same file as a string to
`POST /api/orgs/:org/products/:product/component_artifacts/images`. NervesHub
works the digest out from the file's bytes and reads the platforms from it,
without asking the registry anything. The device pulls from the registry as
it does for any other reference, with its own credentials.

The digest is of the bytes as they are, so a file that was reformatted or had
a newline added has a digest no registry serves, and devices fail to pull it.
Give the digest as the reference (`@sha256:...`, the `containerimage.digest`
that `docker buildx build --metadata-file` writes) to have such a file refused.

Only an index is taken. An image pushed for one platform alone, with plain
`docker push` or buildx's `--provenance=false`, has a single manifest instead,
which is refused.

What the index lists is taken on trust, including each platform's manifest
digest, which counts as done just as a looked-up one does.

**From an uploaded archive.** An OCI image layout, gzipped and uploaded, on
the model's page or [through the API](components.md#uploading-artifacts): the
output of `docker save` or `podman save --format oci-archive`. NervesHub
hosts it as it does firmware, and the device downloads it and loads it
(`docker load`). This is for devices that can't reach the registry, or images
they have no credentials for. The whole image is downloaded every time.

On the wire, a version from its registry is an `image_reference` artifact,
whose `reference` is always pinned by digest, and one from an archive is a
`docker_archive` file with its `platform`. A device that can't install an
archive's platform reports the container as `not_applicable`.

### What NervesHub reads when a version is added

| | From its registry | From its index | From an uploaded archive |
| --- | --- | --- | --- |
| Read from | The registry, once, when the version is added | The index file given, with nothing sent | The archive, when it is uploaded |
| Version | The digest the reference points to, and each platform's manifest digest under it | The digest of the file, and each platform's manifest digest it lists | The config digest, and the digest `index.json` points to |
| Key it updates | `image_digest` | `image_digest` | `image_id` |
| Label | The tag in the reference | The tag given beside it, if any | The tag saved in the archive |
| Platforms | Every platform the image has | Every platform the index lists | The one platform the archive holds |
| Size | The largest download among the platforms the model's devices run, or the first platform's if they run none of them | Unknown | The archive's |

The key isn't picked by hand: it follows from where the image comes from. A
loaded image has no `image_digest`, which is why an archive is checked by
`image_id`.

What `image_id` holds depends on the runtime, so an archive has two versions:
the config digest, for Podman and Docker's classic store, and the digest its
`index.json` points to, for Docker's containerd store. A container reporting
either one is up to date. That is why an archive must be an OCI image
layout, which `docker save` writes from Docker 25 on. One without an
`index.json` is turned away when it is uploaded.

A tar file is taken as an image archive by the layout's `oci-layout` file,
or by Docker's older `manifest.json`; any other is a plain file, whatever
its files are named. It is read once, without unpacking its layers, and one
with more than 10,000 entries, more than 4 GiB unpacked, or more than 32 MiB
of manifests and configs is turned away.

A registry image has more than one version for a similar reason. Docker
reports the digest it pulled by, which for a multi-platform image is the
index's, but a Podman client may send its platform's manifest digest instead.
So a container reporting the index's digest, or the digest of any platform's
manifest under it, is up to date.

The version is what an update is checked against, compared exactly as
written. The label (`2.6.1`) is what the web UI shows in its place, since a
digest means nothing to a person. It can be changed when the version is added,
and changing it never changes what counts as done.

### Pinned by digest

A tag can be moved after a release is made, and devices updating over several
days would then run different images. So the release never stores a tag on
its own: either the reference is given with `@sha256:...`, or NervesHub looks
the tag up once, when the version is added, and keeps the digest it found.
Moving the tag afterwards changes nothing.

NervesHub only looks a tag up as anybody may: it asks the registry for a
token without credentials, as `docker pull` does for a public image. An
image the registry only shows to a signed-in client is added from its index,
or uploaded as an archive, instead. Every lookup comes from the instance's own address, which a
registry such as Docker Hub counts anonymous pulls by, so each member can
look up 30 references every ten minutes. A reference that isn't the model's
image is turned away before anything is sent, and doesn't count. A lookup is a
request to an address someone typed, so it follows the rules webhooks follow
(public addresses only, unless the instance allows others). The same goes for
every further address the registry hands back during a lookup: the token
server it names and any redirect.

### Architectures

A reference to a multi-platform image works on every device, which pulls its
own platform. When the version is added, NervesHub says whether the image has
a platform for each architecture the devices with the model's containers run,
as their firmware names it (`aarch64` is `arm64`). A device whose firmware
doesn't say is left out.

An archive holds one platform. NervesHub reads it on upload and says which of
those devices can't run it. Neither stops the version being added: a device
that can't run it reports the container as `not_applicable` and keeps the
version it has.

### Components that never reported the key

A container that has never reported the key a version updates (its client was
written before it sent `image_id`, say) is still sent the update. NervesHub
can't tell whether it took, so the rollout shows it as sent, can't confirm. It
never counts as done or as failed, and the release dialog counts these before
the release is made.

### On the device

- **The device pulls with its own registry credentials.** NervesHub holding
  credentials for private registries, and handing them to devices, is a later
  step with secrets of its own to look after.
- **The device recreates the service itself.** The image is only half of a
  container: its ports, volumes and environment are in the Compose file on the
  device. The device changes the service's image and recreates it
  (`docker compose up -d <service>`), keeping the old image until the new
  container is running, and healthy if it has a health check, and going back
  to the old image if it isn't. A container that goes back has failed to
  update: the device reports it as `failed` with `rolled_back`.
- **Integrity.** The runtime checks a pulled image against its digest. An
  archive is checked against the SHA-256 NervesHub records when it is
  uploaded.
- **Not signed, unlike firmware.** A device only installs firmware signed by
  a key it already holds, so nobody who controls NervesHub can run their own
  code on it. A digest or SHA-256 only proves the image is the one NervesHub
  named: anybody who can make a release, or who takes over the NervesHub
  instance, can name any image and the device will run it. Closing that needs
  a check on the device against a key NervesHub doesn't hold, such as a
  cosign signature on a registry image, or an archive signed with the
  product's firmware keys. Until then, containers are only as safe as
  NervesHub's own access controls.
