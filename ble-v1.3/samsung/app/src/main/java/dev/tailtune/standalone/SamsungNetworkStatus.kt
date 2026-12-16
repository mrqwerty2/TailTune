package dev.tailtune.standalone

import org.json.JSONObject

internal data class SamsungNetworkStatus(
    val availability: Availability,
    val wifi: Boolean? = null,
    val metered: Boolean? = null,
) {
    enum class Availability(val wireValue: String) {
        NONE("none"), LOCAL("local"), VALIDATED("validated"),
    }

    fun addTo(device: JSONObject) {
        device.put("networkAvailability", availability.wireValue)
            .put("networkWifi", wifi ?: JSONObject.NULL)
            .put("networkMetered", metered ?: JSONObject.NULL)
    }

    companion object {
        fun fromCapabilities(
            internet: Boolean,
            validated: Boolean,
            wifi: Boolean,
            vpn: Boolean,
            unmetered: Boolean,
        ) = SamsungNetworkStatus(
            availability = if (internet && validated) Availability.VALIDATED else Availability.LOCAL,
            wifi = if (vpn && !wifi) null else wifi,
            metered = !unmetered,
        )
    }
}

/** Default network and passive local fallback, updated on the same callback thread. */
internal class NetworkAvailabilityTracker<N : Any> {
    private var defaultKnown = false
    private var defaultNetwork: N? = null
    private var defaultStatus: SamsungNetworkStatus? = null
    private var defaultBlocked = false
    private var localObservationAvailable = false
    private val localNetworks = linkedMapOf<N, SamsungNetworkStatus?>()
    private val blockedLocalNetworks = mutableSetOf<N>()

    val status: SamsungNetworkStatus?
        get() {
            if (!defaultKnown) return null
            if (defaultNetwork != null && !defaultBlocked) return defaultStatus

            val fallback = localNetworks.mapNotNull { (network, status) ->
                status?.takeUnless { network in blockedLocalNetworks || network == defaultNetwork }
            }
            val local = fallback.firstOrNull { it.wifi == true } ?: fallback.firstOrNull()
            if (local != null) return local.copy(availability = SamsungNetworkStatus.Availability.LOCAL)

            return if (defaultNetwork == null && localObservationAvailable && localNetworks.isEmpty()) {
                SamsungNetworkStatus(SamsungNetworkStatus.Availability.NONE)
            } else {
                null
            }
        }

    fun observeLocal(enabled: Boolean) {
        localObservationAvailable = enabled
    }

    fun defaultAvailable(network: N?) {
        if (!defaultKnown || network != defaultNetwork) {
            defaultKnown = true
            defaultNetwork = network
            defaultStatus = null
            defaultBlocked = false
        }
    }

    fun defaultCapabilities(network: N, status: SamsungNetworkStatus) {
        if (defaultNetwork == network) defaultStatus = status
    }

    fun defaultBlocked(network: N, blocked: Boolean) {
        if (defaultNetwork == network) defaultBlocked = blocked
    }

    fun defaultLost(network: N) {
        if (defaultNetwork == network) defaultAvailable(null)
    }

    fun localAvailable(network: N) {
        if (network !in localNetworks) localNetworks[network] = null
    }

    fun localCapabilities(network: N, status: SamsungNetworkStatus) {
        if (network in localNetworks) localNetworks[network] = status
    }

    fun localBlocked(network: N, blocked: Boolean) {
        if (network !in localNetworks) return
        if (blocked) blockedLocalNetworks.add(network) else blockedLocalNetworks.remove(network)
    }

    fun localLost(network: N) {
        localNetworks.remove(network)
        blockedLocalNetworks.remove(network)
    }
}
