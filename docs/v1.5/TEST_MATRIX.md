# v1.5 physical-device acceptance

All device checks are pending. Record the exact app commits, Samsung Android version, iPhone iOS version, observations, and pass or fail for each row. Use compatible signing and an authorized in-place update when device testing is approved. Preserve existing downloads, cache, device access, and credentials. Treat disposable test data and a separately approved reboot as prerequisites for destructive or reboot scenarios.

| Area | Action | Expected result |
| --- | --- | --- |
| In-place upgrade | Start with the v1.4 cache, saved Samsung and downloaded media. Verify both app identifiers and compatible signing before the upgrade. | Existing playlists, downloads, saved Navidrome login, and device settings remain available. |
| Readiness | Connect while service discovery or notification subscription is delayed. Try playback and library commands during setup. | The iPhone reaches Ready after a valid snapshot. Commands wait for readiness. |
| Timeouts and stale work | Interrupt a pending request and reconnect rapidly to the same Samsung. In a controlled test, delay its write acknowledgment. | Expired unsent commands are dropped, the link recovers from the stalled write, and stale replies cannot complete a new request. |
| Reconnection | Walk out of range, return, relaunch the iPhone app, cycle Bluetooth on each phone, and check background restoration. Cancel recovery and try a new device. | Retries stay bounded. The saved device reconnects when available. Cancelled recovery stays stopped, and replacement requires manual selection. |
| Offline playback | Play a downloaded song on the Samsung speaker or wired audio. Disconnect the iPhone, turn off network access, and make Navidrome unavailable while connected to Wi-Fi. | The active song continues and playback modes are intact. At a track boundary the queue can continue through available downloads. |
| Audio focus | Interrupt playback with a second audio app, then pause TailTune during the interruption. | A temporary interruption can resume with focus, and an explicit pause stays paused. |
| Navidrome and cache | Sync playlists, including duplicates and several pages. Shorten or reorder tracks, interrupt a later page, then refresh successfully and reopen the app offline. | Original order and duplicates are preserved. Failed refreshes keep valid cached data. Complete refreshes remove deleted tracks and playlists. |
| Battery | Plug in and unplug the charger, observe a reading below 15 percent, then disconnect and reconnect BLE. | Charging, low battery, stale and unavailable states are distinguishable. |
| Network | Check validated and metered Wi-Fi, a local-only access point or captive portal, and no network. | The iPhone follows Samsung’s status without issuing external probes or changing network settings. |
| Diagnostics | Observe a reconnect and pending request. Copy diagnostics and paste locally. | Counts and both versions match the tested app session. The report contains fixed categories and excludes credentials and device identifiers. |
| Older peer | Repeat a basic playback and playlist session with one phone on v1.4. | Existing controls work. Optional health fields or app versions can show unavailable. |
| Boot recovery | After Issue #07 is implemented and a physical reboot is approved, check power loss, first unlock, Bluetooth off/on, offline state restoration and the Start on Boot setting. | Samsung resumes supported BLE advertising without opening the app, restores available playback state paused, and respects the disabled setting. |
