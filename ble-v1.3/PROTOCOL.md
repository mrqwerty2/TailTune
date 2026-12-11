# TailTune BLE protocol v1

## Battery status

The `snapshot` response and pushed `state` event carry these optional fields in `device`.

| Field | Value |
| --- | --- |
| `batteryPercent` | Integer from 0 to 100, or null if unavailable |
| `charging` | Legacy boolean. True for charging or full, false for not charging, and null if unknown |
| `batteryStatus` | Added in v1.5. `charging`, `full`, `not_charging`, or null |

A v1.5 iPhone uses `charging` when the detailed status is absent or unrecognized. The wire version remains 1. Samsung sends status with playback changes and the existing 30-second snapshot updates while a client is subscribed. The iPhone treats a previous session’s reading or a reading received at least 90 seconds ago as stale. A current reading below 15 percent is shown as low battery.
