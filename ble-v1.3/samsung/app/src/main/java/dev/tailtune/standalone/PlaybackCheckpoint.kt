package dev.tailtune.standalone

import android.content.Context
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.util.Base64

internal data class PlaybackCheckpoint(
    val queueIds: List<String>,
    val index: Int,
    val positionMs: Int,
    val shuffle: Boolean,
    val repeat: RepeatMode,
) {
    data class Restored<T>(val queue: List<T>, val index: Int, val positionMs: Int)

    fun <T : Any> restore(find: (String) -> T?): Restored<T> {
        val queue = mutableListOf<T>()
        var selected = -1
        var next = -1
        queueIds.forEachIndexed { slot, id ->
            val item = find(id) ?: return@forEachIndexed
            if (slot == index) selected = queue.size
            if (slot > index && next < 0) next = queue.size
            queue.add(item)
        }
        return Restored(
            queue,
            when {
                index < 0 -> -1
                selected >= 0 -> selected
                next >= 0 -> next
                else -> queue.lastIndex
            },
            if (selected >= 0) positionMs else 0,
        )
    }

    fun encode(): String {
        val bytes = ByteArrayOutputStream()
        DataOutputStream(bytes).use { out ->
            out.writeInt(1)
            out.writeInt(queueIds.size)
            out.writeInt(index)
            out.writeInt(positionMs)
            out.writeBoolean(shuffle)
            out.writeUTF(repeat.wireValue)
            queueIds.forEach(out::writeUTF)
        }
        return Base64.getEncoder().encodeToString(bytes.toByteArray())
    }

    companion object {
        const val QUEUE_LIMIT = 20_000

        fun decode(encoded: String?): PlaybackCheckpoint? {
            if (encoded == null || encoded.length > 32 * 1024 * 1024) return null
            return runCatching {
                DataInputStream(ByteArrayInputStream(Base64.getDecoder().decode(encoded))).use { input ->
                    require(input.readInt() == 1)
                    val count = input.readInt()
                    require(count in 0..QUEUE_LIMIT)
                    val index = input.readInt()
                    require(index in -1 until count)
                    val position = input.readInt()
                    require(position >= 0)
                    val shuffle = input.readBoolean()
                    val repeatValue = input.readUTF()
                    val repeat = RepeatMode.entries.first { it.wireValue == repeatValue }
                    val queue = List(count) { input.readUTF().also { require(it.isNotEmpty()) } }
                    require(input.read() == -1)
                    PlaybackCheckpoint(queue, index, position, shuffle, repeat)
                }
            }.getOrNull()
        }
    }
}

internal class PlaybackCheckpointStore(context: Context) {
    private val preferences = context.getSharedPreferences("tailtune_playback", Context.MODE_PRIVATE)

    fun read(): PlaybackCheckpoint? = runCatching {
        PlaybackCheckpoint.decode(preferences.getString("checkpoint", null))
    }.getOrNull()

    fun save(checkpoint: PlaybackCheckpoint): Boolean = runCatching {
        preferences.edit().putString("checkpoint", checkpoint.encode()).apply()
    }.isSuccess
}
