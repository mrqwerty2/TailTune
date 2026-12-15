package dev.tailtune.standalone

import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler

/** Passive observations for the lifetime of MusicService. Never acquires or configures a network. */
internal class SamsungNetworkMonitor(
    private val manager: ConnectivityManager?,
    private val handler: Handler,
    private val changed: () -> Unit,
    private val topologyChanged: () -> Unit = {},
) : AutoCloseable {
    private val tracker = NetworkAvailabilityTracker<Network>()
    private var started = false
    private var defaultRegistered = false
    private var localRegistered = false
    @Volatile var status: SamsungNetworkStatus? = null
        private set

    private val defaultCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            if (started) tracker.defaultAvailable(network)
        }

        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
            if (!started) return
            tracker.defaultCapabilities(network, capabilities.toStatus())
            publish()
        }

        override fun onBlockedStatusChanged(network: Network, blocked: Boolean) {
            if (!started) return
            tracker.defaultBlocked(network, blocked)
            publish()
        }

        override fun onLost(network: Network) {
            if (!started) return
            tracker.defaultLost(network)
            publish()
        }
    }

    private val localCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            if (started) tracker.localAvailable(network)
        }

        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
            if (!started) return
            tracker.localCapabilities(network, capabilities.toStatus())
            publish()
        }

        override fun onBlockedStatusChanged(network: Network, blocked: Boolean) {
            if (!started) return
            tracker.localBlocked(network, blocked)
            publish()
        }

        override fun onLinkPropertiesChanged(network: Network, properties: android.net.LinkProperties) {
            if (started) topologyChanged()
        }

        override fun onLost(network: Network) {
            if (!started) return
            tracker.localLost(network)
            publish()
            topologyChanged()
        }
    }

    fun start() {
        val connectivity = manager ?: return
        if (started) return
        started = true
        defaultRegistered = runCatching {
            connectivity.registerDefaultNetworkCallback(defaultCallback, handler)
        }.isSuccess
        if (!defaultRegistered) return

        // Local-only Wi-Fi may be visible without being selected as the default network.
        val localRequest = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .addTransportType(NetworkCapabilities.TRANSPORT_ETHERNET)
            .build()
        localRegistered = runCatching {
            connectivity.registerNetworkCallback(localRequest, localCallback, handler)
        }.isSuccess
        tracker.observeLocal(localRegistered)

        // Seed before the first callback on this handler. Later updates use callback data.
        runCatching {
            val active = connectivity.activeNetwork
            tracker.defaultAvailable(active)
            if (active != null) {
                connectivity.getNetworkCapabilities(active)?.let {
                    tracker.defaultCapabilities(active, it.toStatus())
                }
            }
        }
        publish()
    }

    private fun publish() {
        val next = tracker.status
        if (status == next) return
        status = next
        changed()
    }

    private fun NetworkCapabilities.toStatus() = SamsungNetworkStatus.fromCapabilities(
        internet = hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET),
        validated = hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED),
        wifi = hasTransport(NetworkCapabilities.TRANSPORT_WIFI),
        vpn = hasTransport(NetworkCapabilities.TRANSPORT_VPN),
        unmetered = hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) ||
            (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
                hasCapability(NetworkCapabilities.NET_CAPABILITY_TEMPORARILY_NOT_METERED)),
    )

    override fun close() {
        started = false
        if (defaultRegistered) runCatching { manager?.unregisterNetworkCallback(defaultCallback) }
        if (localRegistered) runCatching { manager?.unregisterNetworkCallback(localCallback) }
        defaultRegistered = false
        localRegistered = false
        status = null
    }
}
