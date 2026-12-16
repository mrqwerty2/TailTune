package dev.tailtune.standalone

/** Player-thread playback intent and focus state, independent of the Android callback adapter. */
internal class PlaybackFocus(
    private val request: () -> Boolean,
    private val abandon: () -> Unit,
) {
    var wantsPlayback: Boolean = false
        private set
    private var requested = false
    private var held = false

    fun play() {
        wantsPlayback = true
    }

    fun canStart(): Boolean {
        if (!wantsPlayback) return false
        if (requested) return held
        held = request()
        requested = held
        if (!held) wantsPlayback = false
        return held
    }

    fun gain() {
        held = requested
    }

    fun loseTransiently() {
        held = false
    }

    fun releaseIfHeld() {
        // During transient loss retain the grant request and wait for the matching gain.
        if (held) release()
    }

    private fun release() {
        val shouldAbandon = requested
        requested = false
        held = false
        if (shouldAbandon) abandon()
    }

    fun pause() {
        wantsPlayback = false
        release()
    }
}
