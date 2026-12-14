package dev.tailtune.standalone

import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class MetadataArtworkTest {
    @get:Rule val folder = TemporaryFolder()

    @Test fun enrichesPlaylistTracksWithoutChangingTheDownloadFileSuffix() {
        val playlistTrack = RemoteSong("id", "Title", "Artist", "Album", 3200, "flac")
        val albumTrack = playlistTrack.copy(suffix = "bin", coverArt = "album-art", year = 2022)
        val merged = playlistTrack.withAlbumMetadata(albumTrack)
        assertEquals("flac", merged.suffix)
        assertEquals("album-art", merged.coverArt)
        assertEquals(2022, merged.year)
    }

    @Test fun reusesDownloadedArtworkAcrossRequestsAndServiceRestarts() {
        val root = folder.newFolder()
        var fetched = 0
        val key = artworkID("album")
        val cache = MetadataArtwork(root, fetch = { fetched++; byteArrayOf(1, 2) }, prepare = { it })
        assertArrayEquals(byteArrayOf(1, 2), cache.image(key, "album"))
        assertArrayEquals(byteArrayOf(1, 2), cache.image(key, "album"))
        val offline = MetadataArtwork(root, fetch = { error("Read the persistent copy") }, prepare = { it })
        assertArrayEquals(byteArrayOf(1, 2), offline.image(key, "album"))
        assertEquals(1, fetched)
    }

    @Test fun backsOffAllMissingArtworkWhenNavidromeIsUnreachable() {
        var attempts = 0
        val cache = MetadataArtwork(folder.newFolder(), fetch = {
            attempts++
            throw java.io.IOException("Server unreachable")
        }, prepare = { it })
        assertNull(cache.image(artworkID("one"), "one"))
        assertNull(cache.image(artworkID("two"), "two"))
        assertEquals(1, attempts)
    }

    @Test fun keepsStaleArtworkWhenRefreshFailsAndReplacesItLater() {
        var now = 1_700_000_000_000L
        var payload: ByteArray? = byteArrayOf(1)
        val key = artworkID("playlist")
        val cache = MetadataArtwork(folder.newFolder(), fetch = { payload }, prepare = { it }, clock = { now })
        assertArrayEquals(byteArrayOf(1), cache.image(key, "playlist"))
        now += 8L * 24 * 60 * 60 * 1000
        payload = null
        assertArrayEquals(byteArrayOf(1), cache.image(key, "playlist"))
        payload = byteArrayOf(2)
        assertArrayEquals(byteArrayOf(1), cache.image(key, "playlist"))
        now += 16L * 60 * 1000
        assertArrayEquals(byteArrayOf(2), cache.image(key, "playlist"))
    }
}
