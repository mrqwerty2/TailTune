# TailTune BLE protocol v1

## Battery status

The `snapshot` response and pushed `state` event carry these optional fields in `device`.

| Field | Value |
| --- | --- |
| `batteryPercent` | Integer from 0 to 100, or null if unavailable |
| `charging` | Legacy boolean. True for charging or full, false for not charging, and null if unknown |
| `batteryStatus` | Added in v1.5. `charging`, `full`, `not_charging`, or null |

A v1.5 iPhone uses `charging` when the detailed status is absent or unrecognized. The wire version remains 1. Samsung sends status with playback changes and the existing 30-second snapshot updates while a client is subscribed. The iPhone treats a previous session’s reading or a reading received at least 90 seconds ago as stale. A current reading below 15 percent is shown as low battery.

## Samsung network status

The same `device` object can carry the following optional v1.5 fields.

| Field | Value |
| --- | --- |
| `networkAvailability` | `none` when Android reports no default or visible local network, `local` for a network without validated internet, or `validated` for an app-default network that Android has validated |
| `networkWifi` | True if Android reports Wi-Fi, false for another known transport, or null when unavailable |
| `networkMetered` | True for a metered route, false for an unmetered route, or null when unavailable |

An absent or unrecognized availability value means the information is unavailable. The app-default network takes precedence. When the default is absent or blocked, an accessible Wi-Fi or Ethernet fallback can be reported as local. Samsung queues updates on changes reported by Android. This is separate from `navidromeOnline`, and the BLE wire version remains 1.

## App versions

Samsung includes its Gradle `versionName` as the optional `device.appVersion` field in snapshots and state events. Older peers may omit it. The iPhone diagnostics report accepts only a numeric three-component version and shows unknown when the field is absent or malformed.

## Connection and request lifecycle

The iPhone reports Ready after discovering the service and characteristics, subscribing to TX, and decoding a successful v1 `snapshot` response. Application requests wait for Ready.

Request IDs are in the range `1...0x7fffffff` and match the frame and JSON envelope. The client accepts up to 24 pending requests. A timeout or task cancellation discards unsent frames. If a write receives no acknowledgment after eight seconds, the client closes the link and recovers through its reconnect policy. A command already delivered may execute, and playback commands are never automatically replayed.

Samsung ignores duplicates among the most recent 256 claimed request IDs in each GATT connection. Disconnect discards that history and queued work. Pushed events continue to use the high-bit message ID range.


## Optional Wi-Fi metadata synchronization

The BLE wire version stays at 1. A snapshot can include `device.metadataHost` and `device.metadataPort` as an untrusted IPv4 endpoint hint, `device.metadataServerStatus` for listener diagnostics, and the current track can include `artworkID`. Older clients can ignore both fields. The user establishes Wi-Fi trust by transferring a private pairing code from Samsung. The code supplies the initial address, a TLS certificate SHA-256 pin and a random bearer token. BLE never sends that token or pin.

The locally bound HTTPS server uses port 48332. Authenticated routes are limited to GET `/v1/manifest`, GET `/v1/bucket/{slot}/{sha256}`, and GET `/v1/art/{artworkID}`. The manifest lists 64 content hashes. A bucket version mismatch returns 409. iPhone verifies bucket hashes and installs an atomic catalog revision only after checking that the manifest remains current. Playlist membership is an ordered list and may include duplicate track IDs. Artwork IDs are SHA-256 hashes of Navidrome cover IDs, and artwork responses support conditional refresh by content hash. Navidrome credentials and audio downloads stay on Samsung.


For PIN pairing, the connection ID shown on Samsung provides the TLS certificate fingerprint and local endpoint. A user on Samsung opens a limited pairing window. The iPhone sends the four-digit string in the Authorization header on POST `/v1/pair` after verifying the pinned TLS identity. The authenticated TLS response supplies the existing random bearer credential. A PIN grants no access to metadata routes, and BLE carries neither the PIN nor the bearer credential.
