package dev.tailtune.remote.ble

import java.util.ArrayDeque

/** Access under the transport lock. Each accepted connection owns its own request and TX state. */
internal class GattSessions<D> {
    class Session<D>(val address: String, val device: D) {
        // Used only by the RPC worker.
        val assembler = TailTuneBleMessageAssembler()
        private val recentRequests = linkedSetOf<Long>()

        fun claimRequest(id: Long): Boolean {
            if (!recentRequests.add(id)) return false
            if (recentRequests.size > 256) {
                recentRequests.remove(recentRequests.first())
            }
            return true
        }

        var mtu = 23
        var subscribed = false
        var pairingRead: ByteArray? = null
        internal val outgoing = ArrayDeque<ByteArray>()
    }

    class Indication<D>(val session: Session<D>, val frame: ByteArray)

    private val clients = linkedMapOf<String, Session<D>>()
    var inFlight: Indication<D>? = null
        private set

    fun connect(address: String, device: D) {
        clients.getOrPut(address) { Session(address, device) }
    }

    fun current(address: String): Session<D>? = clients[address]

    fun isCurrent(session: Session<D>): Boolean = current(session.address) === session

    fun disconnect(address: String) {
        clients.remove(address)?.let {
            it.subscribed = false
            it.outgoing.clear()
        }
        // The callback carries an address and status, with no connection handle.
        // Retain the old send slot so its callback cannot acknowledge a new send.
    }

    fun connectedDevices(): List<D> = clients.values.map { it.device }

    fun hasSubscribers(): Boolean = clients.values.any { it.subscribed }

    fun subscribed(): List<Session<D>> = clients.values.filter { it.subscribed }

    fun subscribe(session: Session<D>, enable: Boolean) {
        if (!isCurrent(session)) return
        session.subscribed = enable
        if (!enable) session.outgoing.clear()
    }

    fun enqueue(session: Session<D>, frames: List<ByteArray>) {
        if (!isCurrent(session) || !session.subscribed) return
        val limit = TailTuneBleConstants.MAX_MESSAGE_BYTES * 2
        if (session.outgoing.sumOf { it.size } + frames.sumOf { it.size } > limit) {
            session.outgoing.clear()
        }
        session.outgoing.addAll(frames)
    }

    fun beginIndication(): Indication<D>? {
        if (inFlight != null) return null
        val session = clients.values.firstOrNull { it.subscribed && it.outgoing.isNotEmpty() }
            ?: return null
        return Indication(session, session.outgoing.removeFirst()).also { inFlight = it }
    }

    fun acknowledge(address: String, success: Boolean): Boolean {
        val send = inFlight ?: return false
        if (send.session.address != address) return false
        finish(send, success)
        return true
    }

    fun finish(send: Indication<D>, success: Boolean) {
        if (inFlight !== send) return
        inFlight = null
        if (!success) send.session.outgoing.clear()
    }

    fun clear() {
        clients.keys.toList().forEach(::disconnect)
        inFlight = null
    }
}
