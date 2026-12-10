# TailTune v1.5 progress

## Issue 1 · Timed-out BLE writes · DONE

The iPhone write queue drops a request's unsent frames on timeout. It also checks the deadline before handing a frame to CoreBluetooth, including when an acknowledgment arrives before the timeout callback. An in-flight frame retains its acknowledgment slot. A command already delivered to Samsung can still execute.

- Swift host suite passed 19 tests, including three targeted regressions against the production queue. The earlier sandboxed run reported a socket error, and the previous baseline session result was unavailable. The regression suite completed with local socket access.
- Changed BLE sources passed Swift type-checking against the arm64 iOS 17 target. SwiftPM's cross-build reported that it could not locate the iPhoneOS platform. Physical BLE behavior remains unverified.
- Independent diff review found no blocking defects in the timeout fix. A missing GATT acknowledgment can still stall writes until reconnection. A write error leaves a brief window for a new request while CoreBluetooth disconnects.
- Android baseline compiled before this work and reported `NO-SOURCE` for unit tests. No Android code changed for issue 1.

Next issue is readiness after protocol initialization.
