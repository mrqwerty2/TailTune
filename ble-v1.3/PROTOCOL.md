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

The BLE wire version stays at 1. A snapshot can include `device.metadataHost` and `device.metadataPort` as an untrusted IPv4 endpoint hint, `device.metadataServerStatus` for listener diagnostics, and the current track can include `artworkID`. Older clients can ignore these fields. A remembered iPhone can try the indicated endpoint and still requires its saved TLS pin and bearer credential.

The locally bound HTTPS server uses port 48332. Authenticated routes are limited to GET `/v1/manifest`, GET `/v1/bucket/{slot}/{sha256}`, and GET `/v1/art/{artworkID}`. The manifest lists 64 content hashes. A bucket version mismatch returns 409. iPhone verifies bucket hashes and installs an atomic catalog revision only after checking that the manifest remains current. Playlist membership is an ordered list and may include duplicate track IDs. Artwork IDs are SHA-256 hashes of Navidrome cover IDs, and artwork responses support conditional refresh by content hash. Navidrome credentials and audio downloads stay on Samsung.


For initial PIN pairing, the optional GATT characteristic `73F1B100-7A11-4A6A-9B42-54A14C9E0004` requires an authenticated, encrypted read. The platform may prompt for Bluetooth pairing. Its ASCII response is `1:<private IPv4>:<port>:<leaf SHA-256>:<random challenge>`, or `locked` or `unavailable`. Playback characteristics are unchanged.

The iPhone pins TLS to the BLE fingerprint and authenticates the PIN mutually using SRP-6a (RFC 5054 2048-bit group, SHA-256, fixed-width padded public values and proofs). The SRP identity binds the actual server certificate fingerprint and BLE challenge. POST `/v1/pair/start` sends the client public value and BLE challenge. POST `/v1/pair/finish` sends the challenge, attempt ID and client proof. The server allows five attempts per two-minute window with five minutes between windows. The iPhone verifies the server proof before saving the TLS-delivered 256-bit bearer credential. The PIN is never transmitted. Existing TT14 bearer credentials and saved certificate pins continue to work after an in-place update.
