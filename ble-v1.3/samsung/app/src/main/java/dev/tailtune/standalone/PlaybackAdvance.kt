package dev.tailtune.standalone

import kotlin.random.Random

internal enum class RepeatMode(val wireValue: String) {
    OFF("off"), ALL("all"), ONE("one");

    fun next(): RepeatMode = entries[(ordinal + 1) % entries.size]
}

/** One bounded attempt to find playable audio without changing the queue. */
internal class PlaybackAdvance(
    size: Int,
    current: Int,
    repeat: RepeatMode,
    shuffle: Boolean,
    replayCurrent: Boolean,
    random: Random = Random.Default,
) {
    private var canDownload = true
    var skippedUnavailable = false
        private set
    private var cursor = 0
    private val candidates = buildList {
        if (replayCurrent && repeat == RepeatMode.ONE && current in 0 until size) add(current)
        if (shuffle && size > 1) {
            addAll((0 until size).filter { it != current }.shuffled(random))
            if (repeat == RepeatMode.ALL && current in 0 until size) add(current)
        } else {
            addAll((current + 1) until size)
            if (repeat == RepeatMode.ALL) addAll(0..current)
        }
    }

    fun downloadFailed() {
        // Once a download fails, try local candidates for the rest of this transition.
        canDownload = false
    }

    fun hasLocalFallback(isDownloaded: (Int) -> Boolean): Boolean =
        (cursor until candidates.size).any { isDownloaded(candidates[it]) }

    fun next(networkAvailable: Boolean, isDownloaded: (Int) -> Boolean): Int? {
        while (cursor < candidates.size) {
            val index = candidates[cursor++]
            if (isDownloaded(index) || (canDownload && networkAvailable)) return index
            skippedUnavailable = true
        }
        return null
    }
}

/** Resolve an automatic remote load exactly once, even when the result races its deadline. */
internal class PlaybackDownload {
    class Request(val deadlineMs: Long?)
    enum class Resolution { RESULT, TIMED_OUT, OBSOLETE }

    private var pending: Request? = null
    val isPending: Boolean get() = pending != null

    fun begin(deadlineMs: Long?): Request = Request(deadlineMs).also { pending = it }

    fun resolve(request: Request, nowMs: Long): Resolution {
        if (pending !== request) return Resolution.OBSOLETE
        pending = null
        val deadline = request.deadlineMs
        return if (deadline != null && nowMs >= deadline) Resolution.TIMED_OUT else Resolution.RESULT
    }

    fun cancel() {
        pending = null
    }
}
