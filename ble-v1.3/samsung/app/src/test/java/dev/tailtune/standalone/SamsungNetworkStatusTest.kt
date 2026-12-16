package dev.tailtune.standalone

import dev.tailtune.standalone.SamsungNetworkStatus.Availability
import org.junit.Assert.*
import org.junit.Test

class SamsungNetworkStatusTest {
    private val tracker = NetworkAvailabilityTracker<String>()
    private val wifi = SamsungNetworkStatus(Availability.VALIDATED, wifi = true, metered = false)
    private val cellular = SamsungNetworkStatus(Availability.VALIDATED, wifi = false, metered = true)

    @Test
    fun capabilityTransitionsDistinguishNoNetworkLocalAndValidated() {
        tracker.observeLocal(true)
        tracker.defaultAvailable(null)
        assertEquals(SamsungNetworkStatus(Availability.NONE), tracker.status)

        tracker.defaultAvailable("wifi")
        assertNull(tracker.status)
        tracker.defaultCapabilities("wifi", wifi.copy(availability = Availability.LOCAL))
        assertEquals(SamsungNetworkStatus(Availability.LOCAL, true, false), tracker.status)
        tracker.defaultCapabilities("wifi", wifi)
        assertEquals(wifi, tracker.status)
        tracker.defaultCapabilities("wifi", wifi.copy(availability = Availability.LOCAL, metered = true))
        assertEquals(SamsungNetworkStatus(Availability.LOCAL, true, true), tracker.status)
        tracker.defaultLost("wifi")
        assertEquals(SamsungNetworkStatus(Availability.NONE), tracker.status)
    }

    @Test
    fun staleDefaultCallbacksCannotOverwriteHandover() {
        tracker.observeLocal(true)
        tracker.defaultAvailable("wifi")
        tracker.defaultCapabilities("wifi", wifi)
        tracker.defaultAvailable("cell")
        tracker.defaultCapabilities("cell", cellular)

        tracker.defaultLost("wifi")
        tracker.defaultCapabilities("wifi", wifi)
        assertEquals(cellular, tracker.status)
        tracker.defaultLost("cell")
        tracker.defaultCapabilities("cell", cellular)
        assertEquals(SamsungNetworkStatus(Availability.NONE), tracker.status)
    }

    @Test
    fun wifiOnlyFallbackIsLocalAndDoesNotOverrideTheAppDefault() {
        tracker.observeLocal(true)
        tracker.defaultAvailable(null)
        tracker.localAvailable("wifi")
        tracker.localCapabilities("wifi", wifi)
        assertEquals(wifi.copy(availability = Availability.LOCAL), tracker.status)

        tracker.defaultAvailable("cell")
        tracker.defaultCapabilities("cell", cellular)
        assertEquals(cellular, tracker.status)
        tracker.defaultLost("cell")
        assertEquals(wifi.copy(availability = Availability.LOCAL), tracker.status)

        tracker.localLost("wifi")
        tracker.localCapabilities("wifi", wifi)
        assertEquals(SamsungNetworkStatus(Availability.NONE), tracker.status)
    }

    @Test
    fun blockAndUnblockRecomputeStatusWithoutNewCapabilities() {
        tracker.observeLocal(true)
        tracker.localAvailable("wifi")
        tracker.localCapabilities("wifi", wifi)
        tracker.defaultAvailable("wifi")
        tracker.defaultCapabilities("wifi", wifi)

        tracker.defaultBlocked("wifi", true)
        assertNull(tracker.status)
        tracker.localBlocked("wifi", true)
        tracker.defaultLost("wifi")
        assertNull(tracker.status)
        tracker.localBlocked("wifi", false)
        assertEquals(wifi.copy(availability = Availability.LOCAL), tracker.status)

        tracker.defaultAvailable("cell")
        tracker.defaultCapabilities("cell", cellular)
        tracker.defaultBlocked("cell", true)
        assertEquals(wifi.copy(availability = Availability.LOCAL), tracker.status)
        tracker.defaultBlocked("cell", false)
        assertEquals(cellular, tracker.status)
    }

    @Test
    fun missingObservationAndPendingCapabilitiesStayUnknown() {
        assertNull(tracker.status)
        tracker.defaultAvailable(null)
        assertNull(tracker.status)
        tracker.observeLocal(true)
        tracker.localAvailable("wifi")
        assertNull(tracker.status)
        tracker.defaultAvailable("wifi")
        assertNull(tracker.status)
    }

    @Test
    fun validationRequiresInternetAndVpnMayHideWifiTransport() {
        assertEquals(
            SamsungNetworkStatus(Availability.LOCAL, false, true),
            SamsungNetworkStatus.fromCapabilities(
                internet = false, validated = true, wifi = false, vpn = false, unmetered = false,
            ),
        )
        assertEquals(
            SamsungNetworkStatus(Availability.VALIDATED, null, false),
            SamsungNetworkStatus.fromCapabilities(
                internet = true, validated = true, wifi = false, vpn = true, unmetered = true,
            ),
        )
        assertEquals(
            wifi,
            SamsungNetworkStatus.fromCapabilities(
                internet = true, validated = true, wifi = true, vpn = true, unmetered = true,
            ),
        )
    }
}
