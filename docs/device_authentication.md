# Device Authentication

This document describes how NervesHub authenticates devices.

## Background

NervesHub requires devices to present an X.509 certificate when they connect.
This certificate, called the device certificate, is normally signed by another
certificate, called the signer certificate. The signer certificate is also
called a Certificate Authority or CA certificate, but don't think of it as
coming from an Internet Certificate Authority like Let's Encrypt, etc. The
signer certificate is a self-signed certificate provided by a NervesHub user
that's registered to a NervesHub organization. The private key to the signer
certificate should be kept secret since NervesHub will trust devices.

NervesHub pins device certificates to simplify authentication for the common
case and to detect and log unusual events. It can be helpful to think of
authentication with NervesHub mostly like having a split password. I.e.,
NervesHub has the public side of the password and so long as the device can
prove that it has the private key side of the password, NervesHub will let it
in. The signing certificate comes in when NervesHub does not already have a
device's certificate on file.

A device certificate can also sign itself, which is what
`nh device certificates generate --self-signed` makes. A self-signed
certificate has no signer certificate to check it against, so NervesHub only
accepts one that is already on file: uploaded from the device's settings or
through the API. It refuses any other, and never registers one when a device
first connects with it.

## Authentication steps

Devices connect to NervesHub over TLS. NervesHub requests a certificate from the
device. After the TLS stack receives the certificate, it does some processing
and then passes it on to NervesHub code that does the following.  Note that
nothing in the X.509 certificate from the device is trusted at the beginning and
if the device has been soft deleted, all certificate validation is skipped and
authentication halted. The device record will need to be restored (or completely
deleted) to authenticate again.

1. Compute a SHA-1 hash on the device certificate in DER form. This is
   called the certificate fingerprint.
2. Look up the certificate fingerprint in the DB
    a. If it exists, allow the device. Its expiration is not checked: a
       certificate on file is allowed after it expires, whether a CA signed it
       or it signed itself
3. The certificate fingerprint is unknown. This is a new device certificate.
   If it is self-signed, reject the device: a self-signed certificate is only
   accepted when step 2 finds it.
4. Compute a SHA-1 hash of the public key in DER form. This is called the
   public key fingerprint.
5. Look the public key fingerprint up in the DB
    a. If it does not exist, go to step 6.
    b. If the common name in the device certificate does not match the
       Device ID associated with the public key SHA, reject the device.
       Two devices are not allowed to share a public key.
    c. Look up the authority that signed the device certificate (AKI) and
       verify that it is known and in the same organization. Devices
       must use registered signing certificates and can't switch
       organizations.
    d. Validate the certificate path the normal way (check signatures, expiry,
       etc. up the chain). Reject if not valid.
    e. The device rotated certificates, but did not change its public key.
       Record the new certificate fingerprint and allow.
6. Neither the certificate nor the public key have been seen before.
7. Check that the device certificate includes a common name. This will be
   the device ID should it be accepted.
8. Look up the authority that signed the device certificate and verify that
   it is known to NervesHub. Reject devices signed by certificates that have
   not been registered.
9. Validate the certificate path the normal way (check signatures, expiry,
   etc. for the chain)
10. Look up the device by it's reported device ID in the organization that
   has the signing cert that was used.
    a. If the device does not exist, reject. In the future a just-in-time
       provisioning rule would be run here.
11. Verify that the device is allowed to change its public key. If not, then
    reject. Devices that store their private keys in secure hardware devices
    may be configured to not allow this, so it would be bad for NervesHub to
    allow it under the flawed assumption that a certificate rotation was
    happening.
12. The device certificate is declared valid. Record public key and certificate
    fingerprints in the database and allow the device to proceed.

![auth-flow](assets/nh_cert_validation.png)

## Shared secrets

With `DEVICE_SHARED_SECRETS_ENABLED=true`, a device can authenticate with a key
and secret instead of a certificate. It sends the key and signs its identifier
with the secret, which
[NervesHubLink](https://github.com/nerves-hub/nerves_hub_link) does when it is
given a key and secret. There are two kinds of key:

- **Product keys** (`nhp_`) are shared by every device in a product. A device
  holding one can connect as any identifier in the product, and is created when
  it first connects. Onboarding is easy, but one leaked device exposes the whole
  product.
- **Device keys** (`nhd_`) belong to one device and only authenticate as that
  device. One leaked device exposes only itself. They are issued from the
  device's settings or through the API, typically by a provisioning station,
  which can create them along with the device itself.

A device key's secret is shown once, when it is created, and cannot be
retrieved again. Deactivating a device key closes the connections made with it
and refuses it from then on. Issuing and deactivating device keys are recorded
in the device's audit log.

Device keys stay with the device when it moves to another product or
organization, as its certificates do, so whoever holds a secret can still
connect as the device afterwards. When a device moves to an organization that
shouldn't share credentials with the one it left, such as from a manufacturer to
a customer, issue it a new key there and deactivate the old ones.

Product keys work differently. Their secrets stay visible on the product's
settings page to members with the `manage` or `admin` role. Deactivating one
refuses new connections with it, but devices already connected with it stay
connected until they reconnect.

The signature carries the time the device signed it, so the device's clock
matters. It can be up to 90 seconds behind the server's, or up to an hour ahead,
which leaves room for a device that keeps time with an RTC and no NTP to drift.
Outside that the device is refused.

### Why a device was refused

The device is only told that it was refused. The node that checked it logs
`Device auth failed` with the reason and the key it used (`shared_key`):

| `reason` | What happened |
|---|---|
| `:signed_in_future` | Its clock is more than an hour ahead. `identifier` says which device, and `clock_offset_seconds` how far ahead. |
| `:signature_expired` | It was signed more than 90 seconds ago, usually because its clock is behind. Logged with `identifier` and a negative `clock_offset_seconds`. |
| `:signature_mismatch` | It holds the wrong secret for the key, or signed other headers than it sent. |
| `:malformed_token` | `x-nh-signature` isn't a signed token. |
| `:invalid_payload` | Signed correctly, but it doesn't hold a string identifier and two integers. |
| `:key_not_found` | The key doesn't exist or is deactivated, its device is deleted, or it is a product key whose product is deleted. A device key whose product is deleted is logged as `:deleted`. |
| `:bad_identifier` | A device key was used by another device, named in `identifier`. |
| `:duplicate_device_identifier` | A product key was used by a new device whose identifier is already taken. |
| `{:missing_header, name}` | It didn't send that header. |
| `:unsupported_algorithm` | `x-nh-alg` isn't `NH1-HMAC-<digest>-<iterations>-<key length>` with a SHA-1 or SHA-2 digest. |
| `:key_derivation_out_of_range` | `x-nh-alg` asks for no iterations or more than 10,000, or for a key that is empty or longer than 64 bytes. |
| `:invalid_time_header` | `x-nh-time` isn't a whole number of seconds. |
| `:shared_secrets_not_enabled` | `DEVICE_SHARED_SECRETS_ENABLED` isn't `true`. |

An identifier is only logged once the signature has been checked, so it was
signed by something holding the secret.

### Telling the product's members

A device that keeps being refused for one of these becomes a notification on
its product's Notifications page, and in the Slack, Teams and Discord channels
and webhooks that are sent notifications:

| Notification | When |
|---|---|
| Its clock is wrong | `:signature_expired` or `:signed_in_future`. Says how far off the clock is, and to check that the device can reach an NTP server. |
| Its shared secret was deactivated | `:key_not_found`, where the key exists but is deactivated, the signature matches its secret, and the product has the device. |
| A deactivated shared secret is used for unregistered devices | The same, for devices the product doesn't have. One for each key. Names none of them, only the device the key belongs to if it's a device key, and says the secret may have leaked. |
| Its shared secret is wrong | `:signature_mismatch`. One for each key. Names the device only when the key is the device's own, since an identifier signed with the wrong secret can't be believed. |
| It uses another device's shared secret | `:bad_identifier`, or a device key signed for another identifier at the wrong time. One for each key's device. Only for an active key. |

Members are notified once a device has been refused for 10 minutes without
connecting. A device with a slow clock is normally refused once: NervesHubLink
2.13.0 and later reads the time from the refusal and connects on its next try,
and other clients connect once NTP has set the clock. A clock that is too far
ahead isn't corrected this way.

The notification goes away when the device connects. One that names no device
can't be put right that way, so it goes away after a day without a refusal. One
that somebody dismisses stays dismissed until the device connects or a day
passes without a refusal. Refusals are counted in `device_connection_refusals`,
at most once a minute for each device on each node
(`NervesHub.Devices.ConnectionRefusals`).

### History of refused attempts

Where analytics is on, each refusal in the table above that names a device is
also a row in ClickHouse's `device_connection_refusal_history`, kept for 90
days: when it was, the product, the device's identifier, and why. Every attempt
is kept, not one a minute, and connecting doesn't remove them.

They show on the Health tab of the device's page, in the Connection row of its
History card. Attempts less than 10 minutes apart are one stretch. A stretch
that lasted 10 minutes, the same wait as the notification, is filled in on the
bar, with how many were refused and why in the row's summary and tooltip. A
shorter one is only mentioned in the tooltip of the offline time it fell in. A
device with no metrics gets a History card with this row alone if a stretch
lasted that long in the last 7 days.

A connection refused for using another device's secret names that device in the
tooltip. A member whose role is limited to some devices sees the name only if
they can see that device, and "another device" otherwise.

An attempt means somebody tried to connect as that device, or with its key. Whoever
holds a product's secret can sign as any of its devices, so it isn't proof that
the device did.

A deactivated key, a product's or a device's, may have leaked, and whoever holds
it can sign for any identifier. So only devices the product already has get a
notification each, and any others share one for the key, which names none of
them and keeps a card of its own.

## Deleted devices

Deleting a device closes the connection it has open and takes it out of its
deployment group. It cannot connect again while it is deleted: certificate
authentication rejects it as described above, its device keys stop
authenticating, and a product key cannot create a new device under its
identifier. A restored device is matched to a deployment group again the next
time it connects.
