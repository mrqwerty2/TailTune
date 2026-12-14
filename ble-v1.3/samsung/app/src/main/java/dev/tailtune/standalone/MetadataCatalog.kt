package dev.tailtune.standalone

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import java.io.File
import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject

internal fun sha256(bytes: ByteArray): String {
    val hex = "0123456789abcdef"
    return buildString(64) {
        MessageDigest.getInstance("SHA-256").digest(bytes).forEach {
            val value = it.toInt() and 255
            append(hex[value ushr 4])
            append(hex[value and 15])
        }
    }
}

internal fun artworkID(cover: String): String = sha256(cover.toByteArray(Charsets.UTF_8))

internal class MetadataCatalog(private val library: MusicLibrary) {
    data class Bucket(val bytes: ByteArray, val revision: String)
    data class Index(val manifest: ByteArray, val buckets: List<Bucket>, val artwork: Map<String, String>)

    private var source: Pair<List<LocalSong>, List<RemotePlaylist>>? = null
    private var cached: Index? = null

    @Synchronized fun index(): Index {
        val current = library.metadataSource()
        cached?.let { if (source?.first === current.first && source?.second === current.second) return it }
        val (songs, playlists) = current
        val tracks = Array(64) { JSONArray() }
        val groups = Array(64) { JSONArray() }
        val artwork = mutableMapOf<String, String>()
        for (song in songs.sortedBy { it.id }) {
            tracks[bucket(song.id)].put(song.metadata())
            song.remote.coverArt?.let { artwork[artworkID(it)] = it }
        }
        val available = songs.mapTo(HashSet()) { it.id }
        for ((position, playlist) in playlists.withIndex()) {
            val id = "navplaylist:${playlist.id}"
            val ids = playlist.trackIds.map { "nav:$it" }.filter(available::contains)
            val art = playlist.coverArt?.let { artworkID(it).also { key -> artwork[key] = it } }
            groups[bucket(id)].put(JSONObject().put("id", id).put("name", playlist.name)
                .put("songCount", ids.size).put("artworkID", art).put("position", position)
                .put("trackIDs", JSONArray(ids)))
        }
        val buckets = tracks.indices.map { slot ->
            val bytes = JSONObject().put("tracks", tracks[slot]).put("playlists", groups[slot])
                .toString().toByteArray(Charsets.UTF_8)
            Bucket(bytes, sha256(bytes))
        }
        val manifest = JSONObject().put("version", 1).put("buckets", JSONArray(buckets.map { it.revision }))
            .toString().toByteArray(Charsets.UTF_8)
        return Index(manifest, buckets, artwork).also {
            source = current
            cached = it
        }
    }

    companion object {
        fun bucket(id: String): Int = (id.hashCode() and Int.MAX_VALUE) % 64
    }
}

// Only resized artwork is written here. The audio download directories aren't reachable from this store.
internal class MetadataArtwork(
    private val folder: File,
    private val fetch: (String) -> ByteArray?,
    private val prepare: (ByteArray) -> ByteArray? = ::resizeMetadataArtwork,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val failed = LinkedHashMap<String, Long>()
    private var retryNavidromeAt = 0L

    @Synchronized fun image(key: String, sourceID: String): ByteArray? {
        val file = File(folder, "$key.jpg")
        val now = clock()
        val existing = file.takeIf { it.isFile && it.length() in 1..512_000 }
        if (existing != null && now - existing.lastModified() < REFRESH_MS) return existing.readBytes()
        if (now < retryNavidromeAt || failed[key]?.let { now - it < RETRY_MS } == true) return existing?.readBytes()
        val raw = try { fetch(sourceID) } catch (_: java.io.IOException) {
            retryNavidromeAt = now + 60_000
            return existing?.readBytes()
        }
        val data = raw?.let { runCatching { prepare(it) }.getOrNull() }?.takeIf { it.size in 1..512_000 }
        if (data == null) {
            if (failed.size >= 512) failed.remove(failed.keys.first())
            failed[key] = now
            return existing?.readBytes()
        }
        failed.remove(key)
        if (!folder.isDirectory && !folder.mkdirs()) return data
        val temporary = File(folder, "$key.partial")
        try {
            temporary.writeBytes(data)
            if (temporary.renameTo(file)) {
                file.setLastModified(now)
                trim()
            }
        } finally {
            temporary.delete()
        }
        return data
    }

    private fun trim() {
        val files = folder.listFiles()?.filter { it.extension == "jpg" }.orEmpty()
        var bytes = files.sumOf { it.length() }
        for (file in files.sortedBy { it.lastModified() }) {
            if (bytes <= 64L * 1024 * 1024) break
            val length = file.length()
            if (file.delete()) bytes -= length
        }
    }

    companion object {
        private const val REFRESH_MS = 7L * 24 * 60 * 60 * 1000
        private const val RETRY_MS = 15L * 60 * 1000
    }
}

private fun resizeMetadataArtwork(data: ByteArray): ByteArray? {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(data, 0, data.size, bounds)
    val side = maxOf(bounds.outWidth, bounds.outHeight)
    if (side <= 0 || side > 16_384) return null
    val options = BitmapFactory.Options().apply {
        while (side / inSampleSize.coerceAtLeast(1) > 768) inSampleSize = inSampleSize.coerceAtLeast(1) * 2
    }
    val original = BitmapFactory.decodeByteArray(data, 0, data.size, options) ?: return null
    val ratio = minOf(1.0, 384.0 / maxOf(original.width, original.height))
    val scaled = Bitmap.createScaledBitmap(
        original, (original.width * ratio).toInt().coerceAtLeast(1),
        (original.height * ratio).toInt().coerceAtLeast(1), true,
    )
    return try {
        val output = ByteArrayOutputStream()
        if (scaled.compress(Bitmap.CompressFormat.JPEG, 82, output)) output.toByteArray() else null
    } finally {
        if (scaled !== original) scaled.recycle()
        original.recycle()
    }
}
