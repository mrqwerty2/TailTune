# TailTune v1.5 progress

## Issue 1 · Timed-out BLE writes · DONE

The iPhone write queue drops a request's unsent frames on timeout. It also checks the deadline before handing a frame to CoreBluetooth, including when an acknowledgment arrives before the timeout callback. An in-flight frame retains its acknowledgment slot. A command already delivered to Samsung can still execute.

- Swift host suite passed 19 tests, including three targeted regressions against the production queue. The earlier sandboxed run reported a socket error, and the previous baseline session result was unavailable. The regression suite completed with local socket access.
- Changed BLE sources passed Swift type-checking against the arm64 iOS 17 target. SwiftPM's cross-build reported that it could not locate the iPhoneOS platform. Physical BLE behavior remains unverified.
- Independent diff review found no blocking defects in the timeout fix. A missing GATT acknowledgment can still stall writes until reconnection. A write error leaves a brief window for a new request while CoreBluetooth disconnects.
- Android baseline compiled before this work and reported `NO-SOURCE` for unit tests. No Android code changed for issue 1.

## Issue 2 · BLE protocol readiness · DONE

The iPhone now waits for GATT discovery, the TX subscription, and a valid response to the existing v1 `snapshot` request. Playback and library requests are gated until Ready. Discovery and initialization share a 20-second deadline. Disconnect or setup failure clears transport state, and phase, object identity and attempt checks reject stale work. The connection screen allows cancellation during setup.

- Swift host suite passed 24 tests, including five initialization regressions and the three Issue 1 queue tests. The full iPhone source type-checked against the iOS SDK. Host tests exercise the setup state machine rather than CoreBluetooth itself.
- Independent review found two issues, corrected by sharing the setup deadline with the RPC queue and exposing cancellation during setup. On-device discovery, indication subscription, and callback ordering remain unverified.

## Issue 03 · Android GATT session isolation · DONE

Requests, partial assemblies, queued events, and indications belong to the session that received or produced them. Disconnect invalidates pending work. An indication awaiting acknowledgment retains its slot across reconnect so a late callback cannot complete a newer send. An eight-second callback timeout closes and reopens only the BLE transport, leaving the playback service running.

- Android debug APK assembled and all five GATT session regressions passed. Independent review led to explicit client cancellation before GATT shutdown and moving the registration wait outside the transport lock.
- Physical Samsung testing remains pending for rapid same-address reconnection, callback delivery and timeout recovery, and offline playback continuity during BLE recovery. Android's address-only link callbacks depend on platform delivery order. A playback command already dispatched to the engine can finish after disconnect.

## Issue 04 · Playlist cache refresh · DONE

Track refreshes verify the previously loaded window before replacing it. A terminal page removes outdated tracks, including when the playlist is empty. A failed or interrupted refresh keeps the saved window. Complete catalog refreshes preserve server order and prune deleted playlist entries. Request generations reject superseded results, and the v1.4 cache file remains readable.

- All 34 Swift tests passed, including ten playlist-cache regressions. The full iPhone source type-checked against the iOS SDK. Independent review led to rebuilding stale or unknown-total prefixes before appending more tracks.
- Physical BLE and SwiftUI behavior remain unverified. Protocol v1 has no playlist revision, so a same-count edit between pages can escape detection if the library change event is lost.

## Issue 05 · Automatic BLE reconnection · DONE

iOS remembers the CoreBluetooth UUID after protocol readiness. Unexpected loss schedules up to six foreground retries with delays of 1, 2, 4, 8, 16, and 20 seconds. A foreground connect attempt has a ten-second deadline. Bluetooth recovery or returning to the foreground opens a fresh retry window. Disconnect cancels pending work and forgets the UUID. A bounded foreground scan can look for the saved UUID when retrieval fails. Changed device IDs require manual selection.

- Background recovery uses one system-managed attempt for the saved peripheral without retry timers, scans, or periodic polling. Cached playlists remain available offline. Review addressed restoration cleanup, an already-active restored subscription, and foreground-only catalog refresh.
- All 40 Swift tests passed, including six deterministic reconnect-policy tests. Full iPhone source type-checked against the iOS SDK. Samsung/iPhone radio cycling, callback ordering, background restoration, and reconnect timing require physical verification.

## Issue 06 · Remember the Samsung · DONE

TailTune stores the CoreBluetooth UUID after protocol readiness using the existing local preferences key. Launch, CoreBluetooth restoration, and foreground fallback scanning match that exact UUID. Invalid values behave like a missing device. To replace an outdated identity, forget the saved Samsung or manually select another device and let setup complete.

- All 45 Swift tests passed, including five new tests for legacy storage, reopen, exact-match fallback, invalid values, and changing or forgetting a device. The full iPhone source type-checked against the iOS SDK.
- Independent review clarified when cancelling also forgets the saved device. Physical-device app relaunch, restoration, and stale-identifier recovery remain unverified.

## Issue #07 · Automatic Boot Recovery · P0 · DONE

After first unlock, Android starts the existing foreground service from `BOOT_COMPLETED` when **Start on Boot** is enabled (the default). The service stays available while Bluetooth is off and reuses the existing radio-state handling to advertise once Bluetooth is available. The iPhone uses its existing remembered-device reconnect path.

- Playback checkpoints capture the ordered queue, selected slot, position, shuffle, and repeat. Changes are saved after about one second and position is saved every 15 seconds during playback. Recovery loads tracks from the local catalog, stays paused, and needs no network. A sudden loss of power can lose the most recent changes. Restoration supports queues of up to 20,000 entries.
- All 36 Android host tests passed, including nine new tests. The debug APK built. The new tests cover boot dispatch, the default and opt-out policy, launch rejection, duplicate initialization, foreground types, and offline checkpoint restoration. Focused review corrected repeated initialization after a partial startup failure and overlapping seeks during position restoration.
- Galaxy M30s reboot, power-loss and first-unlock behavior, iPhone reconnection, and paused offline playback remain pending. See the [acceptance checklist](TEST_MATRIX.md) and [platform limitations](../releases/v1.5.0.md).

## Issue 08 · Offline playback continuity · DONE

MusicService owns one playback engine, and GATT recovery stays within the BLE transport. Playback publishes status through a separate worker. Network state only affects fetching an uncached track. A failed transition moves on to eligible downloaded tracks without removing queue entries or changing shuffle and repeat settings. If a remote track has a downloaded fallback, the player waits up to eight seconds before continuing. Late results cannot replace the active track. Missing or unreadable files surface an error without being deleted. Temporary audio focus loss pauses playback, and a user pause or permanent loss prevents automatic resumption.

- Android debug APK built with the existing package ID. All 16 Android host tests passed, including 11 new tests for offline selection, failed and late downloads, focus, and publishing through BLE disconnect and recovery. Independent review identified the remote wait and transient focus issues, both addressed.
- Physical verification remains pending. Play a downloaded track with a mixed queue, then disconnect the iPhone, interrupt network access, and reconnect after GATT recovery. Check position, queue order, shuffle and repeat, and test transient focus loss followed by a user Pause. Use disposable test media to check decoder errors.

## Issue 09 · Samsung battery status · DONE

Samsung uses Android battery level and charging status, and keeps the legacy BLE fields alongside an optional detailed charging state. The iPhone shows low battery below 15 percent, labels readings from a prior connection or at least 90 seconds old as historical, and shows an unavailable state for missing data. The iPhone uses existing status pushes and manual refresh in place of its repeating BLE poll. Samsung skips battery reads for periodic updates when no client is subscribed.

- All 20 Android and 51 Swift host tests passed, including four new Android and six new Swift battery tests. Android assembled a debug APK and the full iPhone source type-checked against the iOS SDK. Independent review clarified how stale charging state is presented.
- Physical checks remain for charger plug and unplug, crossing the low-battery threshold, and losing and restoring the BLE link. The additive wire fields are documented in [the BLE protocol notes](../../ble-v1.3/PROTOCOL.md).

## Issue 10 · Samsung network availability · DONE

Samsung observes Android’s app-default network and visible local Wi-Fi or Ethernet. The iPhone shows no network, local access with internet unverified, or validated internet, with Wi-Fi and metering details when available. Connectivity changes use existing BLE state events, and older protocol v1 peers can omit these fields. TailTune relies on Android’s validation and makes no external probe requests.

- All 26 Android and 55 Swift host tests passed, including six Android and four Swift network regressions. The Android debug APK built, and the full iPhone source type-checked against the iOS SDK. Independent review added protection for blocked network access when capabilities stay the same.
- Physical checks remain for Wi-Fi without internet, captive portals, metered Wi-Fi and changes between routes while BLE stays connected. See [BLE protocol notes](../../ble-v1.3/PROTOCOL.md).

## Issue 11 · Connection diagnostics · DONE

The iPhone Bluetooth screen links to diagnostics for the current app session. It shows BLE state, remembered Samsung availability, successful connection and request times, retries, pending requests, last verified protocol, battery and network status, and both app versions. Error history holds eight entries and groups consecutive repeats. Copy Diagnostics uses fixed categories, relative times and numeric app versions. The local-only clipboard item expires after ten minutes.

- All 60 Swift and 26 Android host tests passed, including five new tests for diagnostic updates, history limits and sanitized export. Android built the debug APK, and the full iPhone source type-checked against the iOS SDK. Independent review led to reporting an incompatible protocol response immediately instead of letting it become a timeout.
- Physical checks remain for live connection counters, app versions over BLE, and copying and pasting the report on iPhone.

## Issue 12 · Release preparation · BLOCKED

Version metadata, local integration verification, and draft PR materials are complete. Physical-device acceptance remains open. See the final verification entry below for the current source baseline.

- Independent integration review led to cancellation and a 24-request limit on iPhone, recovery from a missing write acknowledgment, a bounded per-connection duplicate-ID window on Android, and serialized GATT registration and teardown. The review also confirmed the boot recovery gap.
- All 27 Android unit tests and 62 Swift host tests passed. Android produced a verified debug APK with package `dev.tailtune.standalone`, version 1.5.0 and version code 6. Swift tests ran in external scratch directories. `xtool dev build` produced the full unsigned arm64 iPhone app with bundle ID `dev.mahimn.tailtuneble`, version 1.5.0 and build 6.
- The v1.4 cache compatibility test passed. Navidrome client, cache, library and credential source files match the v1.4 base. Offline queue and audio-focus host tests passed. End-to-end verification of all three remains part of device acceptance.
- The previous macOS Swift workflow failed on a one-nanosecond assertion that could round to the same Darwin clock tick. The revised test checks one millisecond before the deadline and at the exact deadline. See the [acceptance checklist](TEST_MATRIX.md) and [draft release notes](../releases/v1.5.0.md).


## Issue #13 · iOS signing expiry reminders · DONE

**Connect → Signing & Renewal** shows the date in the installed provisioning profile, the remaining time and iOS notification permission. Reminders are opt-in. TailTune schedules the remaining 48-hour, 24-hour and 6-hour alerts locally, reconciles them on launch and foreground activation, and removes reminders belonging to a superseded profile. Missing or unsupported profiles display an unknown date. Copy renewal command supplies `xtool dev`.

- All 69 Swift host tests passed, including seven expiry and scheduling regressions. The complete unsigned iOS app built with xtool. Focused review added support for streamed CMS containers and corrupt out-of-range dates.
- A signed iPhone build is needed to verify the actual profile date, notification delivery and replacement after renewal. Open TailTune once after renewing so it can read the new installed profile. See the [device acceptance checklist](TEST_MATRIX.md).


## Issue #14 · Wi-Fi metadata and offline artwork · DONE

The Navidrome adapter dropped cover IDs and additional album and artist fields, and the iPhone rendered artwork placeholders. TailTune now retains those fields on Samsung and shares an authenticated metadata catalog with the iPhone. The Now Playing screen, mini player, library, playlist details and track rows use the cached artwork.

- On Samsung, open **Wi-Fi Metadata → Show pairing code**. Transfer the code privately to **Connect → Metadata & Storage** on iPhone and allow Local Network access. The iPhone stores the pairing credential in Keychain. The server binds to a private Wi-Fi or supported hotspot address, pins the Samsung TLS certificate, and requires a revocable random token. A connected BLE peer can supply a new IP hint. [Apple’s Local Network permission documentation](https://developer.apple.com/documentation/bundleresources/information-property-list/nslocalnetworkusagedescription)
- Samsung keeps its existing offline Navidrome index and up to 64 MiB of 384-pixel artwork fetched on demand. iPhone reuses the existing track and playlist models and keeps the v1.4/v1.5 BLE playlist cache as a fallback. Wi-Fi sync downloads only changed buckets, atomically commits complete revisions and reuses staged buckets on retry. Artwork uses stable IDs, conditional refresh and a separate 64 MiB limit. Clearing artwork affects only the iPhone artwork directory.
- All 44 Android and 76 Swift host tests passed, including eight new Android and seven new Swift tests. The Android debug APK and complete unsigned iOS app built. Focused review corrected stale metadata publication, artwork backoff, listener shutdown and request deadlines.
- First-time artwork fetch requires Navidrome. Foreground artwork sync limits each pass. Guest Wi-Fi isolation and IPv6-only networks can prevent direct pairing and synchronization. Actual pairing, certificate negotiation, permission prompts, hotspot operation and in-place renewal persistence remain pending on hardware. See the [device acceptance checklist](TEST_MATRIX.md).


## Final v1.5.0 release-candidate verification

Implementation for Issues 01–11, 13 and 14 is present. Issue 06 persists the CoreBluetooth identifier after protocol readiness, restores it across launches, scans for that exact saved ID when retrieval fails, and clears it on explicit forget. Issue 12 covers release verification and remains open for device acceptance.

- On application source `eb65a52`, a clean Android rerun passed all 44 tests and built a signature-verified debug APK. A fresh Swift scratch build passed all 76 host tests. `xtool dev build` built the complete unsigned iPhone app. Package IDs are `dev.tailtune.standalone` and `dev.mahimn.tailtuneble`. Both builds report version 1.5.0 and build 6. The Android Gradle and iPhone xtool signing configuration matches the previous integration baseline.
- Focused review covered first-unlock boot and paused restore, renewal scheduling, certificate pinning and bearer authorization, read-only metadata routes, interrupted sync, and bounded artwork storage. The reviewed changes contain no detected committed credentials or generated build output. No release-blocking source defect was confirmed.
- The prior Android pull-request check for `eb65a52` failed while resolving the Kotlin Gradle plugin. Its Android push check and fresh local build passed. Use the checks on draft PR #7 for the final commit status.
- Signed-device acceptance still needs an approved in-place update, reboot and first unlock, iPhone reconnect, paused offline playback, real provisioning expiry and notification delivery, Wi-Fi pairing and revocation, hotspot reachability, and offline artwork after a signing renewal. See the [test matrix](TEST_MATRIX.md).


## Issue #14 follow-up · Wi-Fi reachability and PIN pairing

The old iPhone label showed “Reachability unverified” whenever a pairing and Wi-Fi existed without a successful probe. Automatic probing was gated by the download setting, and the app ignored an unchanged address on a fresh BLE session. Samsung also needed explicit link-address callbacks for DHCP changes. The Wi-Fi status now probes independently of automatic download settings, rechecks after BLE or Wi-Fi changes and foreground activation, and offers Retry Connection. Errors distinguish permission denial, authentication failure and an unavailable server.

- Samsung’s Wi-Fi Metadata section accepts a locally chosen four-digit PIN and saves only a Keystore-backed verifier. Open **Pair with PIN** on Samsung to display the connection ID and enable five attempts during a two-minute window. The iPhone uses the connection ID to pin TLS, verifies the PIN inside TLS, and stores the resulting random credential in Keychain. Reset Wi-Fi pairing revokes it.
- Android TLS uses a new dedicated local certificate with the raw key authorizations required by Android’s TLS stack. Existing installations may need to pair once with the new identity. Re-pairing with the same bearer credential retains the artwork namespace. Application signing is unchanged. [Android Keystore TLS key requirements](https://developer.android.com/reference/android/security/keystore/KeyGenParameterSpec.Builder#setDigests(java.lang.String...))
- All 47 Android and 81 Swift host tests passed. The debug APK and complete unsigned iPhone app built.
- Physical checks remain for Android 11 TLS, Local Network prompts, real DHCP rebinding, and restart persistence. IP rediscovery uses BLE when Samsung changes addresses. [Apple Local Network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)


## Issue #14 · Galaxy M30s device diagnosis

Read-only USB ADB verified the Android 11 metadata foreground service and private Wi-Fi listener on port 48332. From a separate LAN peer, TLS 1.2 and 1.3 negotiated, the pinned certificate matched, unauthenticated metadata returned HTTP 401, and the active bearer credential returned HTTP 200. The installed iPhone app logged a TLS trust failure. An observed “Samsung did not respond in time” alert came from the BLE request path. The current iOS Local Network declaration is present, but the phone’s privacy switch and live BLE endpoint delivery were not independently verified.

The PIN verifier is stored. The installed Android server returned HTTP 429 even when the pairing dialog was reported open, before checking the PIN. The new Samsung UI shows a connection ID only after the service acknowledges an open window and distinguishes a closed window from cooldown. The iPhone now anchors trust to the exact pinned certificate for local HTTPS, with ATS exceptions scoped to the private address ranges the client accepts. Retry remains actionable and the Wi-Fi Diagnostics panel reports only endpoint and fixed status categories. [Apple ATS domain exceptions](https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity/nsexceptiondomains)

All 47 Android and 83 Swift host tests passed. Both builds succeeded. The updated applications were not installed, and the personal PIN and end-to-end iPhone synchronization still need a live retest.


## Issue #14 · PIN-only metadata pairing

New Android installations generate a six-digit PIN. Samsung supports custom four- to six-digit strings and stores the PIN and Wi-Fi credential with Android Keystore-backed encryption. Existing HMAC-only PINs need to be entered again on Samsung if a new remote needs to pair. Existing TT14 credentials keep their bearer token and TLS identity. IP addresses and Wi-Fi changes leave the PIN unchanged.

The iPhone reads the endpoint, certificate fingerprint and short-lived challenge over an optional authenticated BLE characteristic, then runs mutual SRP-6a authentication over pinned TLS. The PIN is never sent. The SRP identity binds the certificate and BLE challenge. Pairing rejects attempts without the BLE challenge and maintains the attempt limit. App playback and offline caches keep their existing paths. First-time system Bluetooth confirmation, Android Keystore persistence and migration still need a physical test. [Android encrypted read permissions](https://developer.android.com/reference/android/bluetooth/BluetoothGattCharacteristic#PERMISSION_READ_ENCRYPTED_MITM)

All 51 Android and 86 Swift host tests passed, including the cross-platform SRP vector and wrong PIN and certificate identity regressions. The debug APK and complete unsigned iOS app built.

### PIN form availability

The Pair button used shared sync progress, and the repair form disappeared when a saved-credential check changed reachability to Checking. The PIN form now uses its own pairing state and displays the actual blocker. A valid PIN and ready Bluetooth can start pairing without a verified Wi-Fi connection. Explicit re-pairing waits for cancellation of the old check without discarding the saved credential or caches.

### Device certificate and PIN keyboard

The live Samsung negotiated TLS 1.3 and served the same SHA-256 fingerprint it publishes for BLE. Its self-signed leaf validated against itself, and IP hostname verification rejected it because it has no IP subject alternative name. Metadata now uses Network.framework TLS with the exact pinned leaf as its only trust anchor. The Android certificate, PIN, SRP exchange, bearer credential, and cache formats retain their existing paths. Pair and Done dismiss the PIN keyboard, and outside taps and scrolling dismiss it. All 94 Swift tests passed and the complete unsigned iOS app built. Physical iPhone testing remains pending.
