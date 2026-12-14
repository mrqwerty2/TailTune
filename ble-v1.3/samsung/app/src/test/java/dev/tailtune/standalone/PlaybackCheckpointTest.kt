package dev.tailtune.standalone

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class PlaybackCheckpointTest {
    @Test fun restoresSelectedDuplicateAndPositionFromLocalCatalog() {
        val checkpoint = PlaybackCheckpoint(listOf("a", "b", "a"), 2, 42_000, true, RepeatMode.ONE)
        val decoded = requireNotNull(PlaybackCheckpoint.decode(checkpoint.encode()))
        val diskCatalog = mapOf("a" to "Track A", "b" to "Track B")
        assertEquals(checkpoint, decoded)
        assertEquals(
            PlaybackCheckpoint.Restored(listOf("Track A", "Track B", "Track A"), 2, 42_000),
            decoded.restore(diskCatalog::get),
        )
    }

    @Test fun skipsMissingTracksWithoutApplyingTheirPositionToASurvivor() {
        val checkpoint = PlaybackCheckpoint(listOf("a", "missing", "b", "c"), 1, 5_000, false, RepeatMode.OFF)
        assertEquals(
            PlaybackCheckpoint.Restored(listOf("a", "b", "c"), 1, 0),
            checkpoint.restore { it.takeUnless { id -> id == "missing" } },
        )
        assertEquals(
            PlaybackCheckpoint.Restored(listOf("a"), 0, 0),
            checkpoint.restore { it.takeIf { id -> id == "a" } },
        )
        assertEquals(PlaybackCheckpoint.Restored<String>(emptyList(), -1, 0), checkpoint.restore { null })
    }

    @Test fun restoresUnselectedQueueAndRejectsMalformedCheckpoints() {
        val checkpoint = PlaybackCheckpoint(listOf("a"), -1, 0, false, RepeatMode.OFF)
        val encoded = checkpoint.encode()
        val restored = requireNotNull(PlaybackCheckpoint.decode(encoded)).restore { it }
        assertEquals(PlaybackCheckpoint.Restored(listOf("a"), -1, 0), restored)
        assertNull(PlaybackCheckpoint.decode(encoded.dropLast(5)))
        assertNull(PlaybackCheckpoint.decode(checkpoint.copy(index = 1).encode()))
        assertNull(PlaybackCheckpoint.decode(null))
    }
}
