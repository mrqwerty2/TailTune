package dev.tailtune.standalone

import dev.tailtune.remote.ble.GattSessions
import java.util.concurrent.Executor
import java.util.concurrent.RejectedExecutionException
import kotlin.random.Random
import org.junit.Assert.*
import org.junit.Test

class PlaybackContinuityTest {
    @Test
    fun wifiLossSkipsMissingTracksAndKeepsSequentialOrderAndDuplicates() {
        val queue = listOf("playing", "remote only", "next", "next", "also remote")
        val offline = setOf("playing", "next")
        val advance = PlaybackAdvance(queue.size, 0, RepeatMode.OFF, false, replayCurrent = true)

        assertEquals(2, advance.next(networkAvailable = false) { queue[it] in offline })
        assertEquals(3, advance.next(networkAvailable = false) { queue[it] in offline })
        assertNull(advance.next(networkAvailable = false) { queue[it] in offline })
        assertEquals(listOf("playing", "remote only", "next", "next", "also remote"), queue)
    }

    @Test
    fun serverDownloadFailureSkipsFurtherDownloadsForThisTransition() {
        val advance = PlaybackAdvance(4, 0, RepeatMode.OFF, false, replayCurrent = true)
        assertEquals(1, advance.next(networkAvailable = true) { it == 3 })
        advance.downloadFailed()
        assertEquals(3, advance.next(networkAvailable = true) { it == 3 })
        assertNull(advance.next(networkAvailable = true) { it == 3 })
    }

    @Test
    fun timedOutRemoteLoadCannotReplaceDownloadedSuccessor() {
        val advance = PlaybackAdvance(4, 0, RepeatMode.OFF, false, replayCurrent = true)
        assertEquals(1, advance.next(networkAvailable = true) { it == 3 })
        assertTrue(advance.hasLocalFallback { it == 3 })
        val downloads = PlaybackDownload()
        val remote = downloads.begin(deadlineMs = 8_000L)
        assertEquals(PlaybackDownload.Resolution.TIMED_OUT, downloads.resolve(remote, 8_000L))
        advance.downloadFailed()
        assertEquals(3, advance.next(networkAvailable = true) { it == 3 })
        assertFalse(downloads.isPending)
        assertEquals(PlaybackDownload.Resolution.OBSOLETE, downloads.resolve(remote, 8_001L))
    }

    @Test
    fun explicitRemoteLoadKeepsItsResultAndIgnoresSupersededDownloads() {
        val downloads = PlaybackDownload()
        val obsolete = downloads.begin(deadlineMs = 8_000L)
        downloads.cancel()
        val explicit = downloads.begin(deadlineMs = null)
        assertEquals(PlaybackDownload.Resolution.OBSOLETE, downloads.resolve(obsolete, 9_000L))
        assertTrue(downloads.isPending)
        assertEquals(PlaybackDownload.Resolution.RESULT, downloads.resolve(explicit, 30_000L))
        assertFalse(downloads.isPending)
    }

    @Test
    fun transitionDoesNotStartNewFocusRequestDuringTransientLoss() {
        var requests = 0
        var releases = 0
        val focus = PlaybackFocus(request = { requests++; true }, abandon = { releases++ })
        focus.play()
        assertTrue(focus.canStart())
        focus.loseTransiently()
        focus.releaseIfHeld()
        assertFalse(focus.canStart())
        assertEquals(1, requests)
        assertEquals(0, releases)
        focus.gain()
        assertTrue(focus.canStart())
    }

    @Test
    fun repeatOneCanContinuePastCorruptTrackAndRepeatAllIsBounded() {
        val repeatOne = PlaybackAdvance(3, 1, RepeatMode.ONE, false, replayCurrent = true)
        assertEquals(1, repeatOne.next(networkAvailable = false) { true })
        assertEquals(2, repeatOne.next(networkAvailable = false) { true })
        assertNull(repeatOne.next(networkAvailable = false) { true })

        val repeatAll = PlaybackAdvance(3, 1, RepeatMode.ALL, false, replayCurrent = true)
        assertEquals(listOf(2, 0, 1), generateSequence {
            repeatAll.next(networkAvailable = false) { true }
        }.toList())
    }

    @Test
    fun shuffleDuringFailureTriesEachOtherQueueSlotAtMostOnce() {
        val advance = PlaybackAdvance(5, 1, RepeatMode.OFF, true, true, Random(7))
        val candidates = generateSequence { advance.next(networkAvailable = false) { true } }.toList()
        assertEquals(setOf(0, 2, 3, 4), candidates.toSet())
        assertEquals(4, candidates.size)
    }

    @Test
    fun userPauseDuringTransientLossPreventsResumeFromLateFocusGain() {
        var released = 0
        val focus = PlaybackFocus(request = { true }, abandon = { released++ })
        focus.play()
        assertTrue(focus.canStart())
        focus.loseTransiently()
        assertFalse(focus.canStart())
        focus.pause()
        focus.gain()
        assertFalse(focus.canStart())
        assertEquals(1, released)
    }

    @Test
    fun onlyGrantedFocusCanPlayAndGainResumesTransientLoss() {
        var granted = false
        val focus = PlaybackFocus(request = { granted }, abandon = {})
        focus.play()
        assertFalse(focus.canStart())
        assertFalse(focus.wantsPlayback)

        granted = true
        focus.play()
        assertTrue(focus.canStart())
        focus.loseTransiently()
        assertTrue(focus.wantsPlayback)
        assertFalse(focus.canStart())
        focus.gain()
        assertTrue(focus.canStart())
    }

    @Test
    fun disconnectedBleSessionCannotBlockLatestPlaybackStateAfterReconnect() {
        val executor = ArrayDeque<Runnable>()
        var sessions = GattSessions<String>()
        fun connect(): GattSessions.Session<String> {
            sessions.connect("iphone", "iphone")
            return checkNotNull(sessions.current("iphone")).also { sessions.subscribe(it, true) }
        }
        var position = 6
        val publisher = PlaybackStatePublisher(Executor { executor.add(it) }) {
            val current = sessions
            for (client in current.subscribed()) {
                current.enqueue(client, listOf(byteArrayOf(position.toByte())))
            }
        }
        val old = connect()
        publisher.changed()
        assertNull(sessions.beginIndication())

        sessions.disconnect("iphone")
        position = 7
        publisher.changed()
        assertEquals(1, executor.size)
        executor.removeFirst().run()
        assertNull(sessions.beginIndication())

        sessions.clear()
        sessions = GattSessions()
        val replacement = connect()
        position = 8
        publisher.changed()
        executor.removeFirst().run()
        assertArrayEquals(byteArrayOf(8), sessions.beginIndication()?.frame)
        assertNotSame(old, replacement)
        assertSame(replacement, sessions.inFlight?.session)
    }

    @Test
    fun telemetryFailureAndRejectedExecutorLeavePublisherUsable() {
        var rejected = true
        var sends = 0
        val publisher = PlaybackStatePublisher(Executor {
            if (rejected) throw RejectedExecutionException()
            it.run()
        }) {
            if (++sends == 1) throw IllegalStateException("BLE transport unavailable")
        }
        publisher.changed()
        assertEquals(0, sends)
        rejected = false
        publisher.changed()
        publisher.changed()
        assertEquals(2, sends)
    }
}
