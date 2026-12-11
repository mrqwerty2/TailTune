package dev.tailtune.remote.ble

import org.junit.Assert.*
import org.junit.Test

class GattSessionsTest {
    private val sessions = GattSessions<String>()

    private fun subscribe(address: String = "phone"): GattSessions.Session<String> {
        sessions.connect(address, address)
        return checkNotNull(sessions.current(address)).also { sessions.subscribe(it, true) }
    }

    private fun frame(value: Int) = byteArrayOf(value.toByte())

    @Test
    fun completedRequestIdsAreBoundedAndScopedToOneConnection() {
        val old = subscribe()
        assertTrue(old.claimRequest(1))
        assertFalse(old.claimRequest(1))
        for (id in 2L..257L) assertTrue(old.claimRequest(id))
        assertFalse(old.claimRequest(257))
        assertTrue(old.claimRequest(1))

        sessions.disconnect("phone")
        val current = subscribe()
        assertTrue(current.claimRequest(257))
    }

    @Test
    fun disconnectInvalidatesCapturedRequestsEventsAndPartialAssemblies() {
        val old = subscribe()
        val packets = TailTuneBleFrameCodec.encodeMessage(ByteArray(16), 42L, 20)
        assertNull(old.assembler.ingest(packets.first()))
        sessions.enqueue(old, listOf(frame(1)))

        sessions.disconnect("phone")
        val current = subscribe()
        assertFalse(sessions.isCurrent(old))
        assertTrue(sessions.isCurrent(current))
        assertTrue(old.outgoing.isEmpty())
        assertNull(current.assembler.ingest(packets.last()))
        sessions.enqueue(old, listOf(frame(2)))
        assertNull(sessions.beginIndication())
    }

    @Test
    fun lateFailureFromDisconnectedSessionReleasesOnlyItsOwnSend() {
        val old = subscribe()
        sessions.enqueue(old, listOf(frame(1), frame(2)))
        val inFlight = sessions.beginIndication()
        assertArrayEquals(frame(1), inFlight?.frame)

        sessions.disconnect("phone")
        val current = subscribe()
        sessions.enqueue(current, listOf(frame(3)))
        assertNull(sessions.beginIndication())
        assertFalse(sessions.acknowledge("different phone", success = true))
        assertSame(inFlight, sessions.inFlight)

        assertTrue(sessions.acknowledge("phone", success = false))
        assertSame(current, sessions.beginIndication()?.session)
        assertArrayEquals(frame(3), sessions.inFlight?.frame)
    }

    @Test
    fun failedSendDiscardsFragmentsAndAllowsFollowingMessages() {
        val session = subscribe()
        sessions.enqueue(session, listOf(frame(1), frame(2)))
        val failed = checkNotNull(sessions.beginIndication())
        sessions.finish(failed, success = false)
        assertNull(sessions.beginIndication())

        sessions.enqueue(session, listOf(frame(3), frame(4)))
        val next = sessions.beginIndication()
        sessions.finish(failed, success = false)
        assertSame(next, sessions.inFlight)
        assertArrayEquals(frame(3), next?.frame)
        assertTrue(sessions.acknowledge("phone", success = true))
        assertArrayEquals(frame(4), sessions.beginIndication()?.frame)
    }

    @Test
    fun clearDropsPendingNotificationsAndInvalidatesOldSessions() {
        val old = subscribe()
        sessions.enqueue(old, listOf(frame(1), frame(2)))
        assertNotNull(sessions.beginIndication())

        sessions.clear()
        assertNull(sessions.inFlight)
        assertFalse(sessions.acknowledge("phone", success = true))
        assertFalse(sessions.isCurrent(old))
        assertTrue(old.outgoing.isEmpty())
        assertNull(sessions.beginIndication())
    }

    @Test
    fun duplicateConnectPreservesSessionAndUnsubscribeDropsQueuedFrames() {
        val session = subscribe()
        sessions.connect("phone", "duplicate callback")
        assertSame(session, sessions.current("phone"))
        sessions.enqueue(session, listOf(frame(1), frame(2)))
        assertNotNull(sessions.beginIndication())
        sessions.subscribe(session, false)
        sessions.subscribe(session, true)
        assertTrue(sessions.acknowledge("phone", success = true))
        assertNull(sessions.beginIndication())
    }
}
