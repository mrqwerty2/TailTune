package dev.tailtune.standalone

import java.util.concurrent.Executor
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean

/** Coalesce playback changes and do BLE telemetry work off the player thread. */
internal class PlaybackStatePublisher(private val executor: Executor, private val publish: () -> Unit) {
    private val scheduled = AtomicBoolean(false)

    fun changed() {
        if (!scheduled.compareAndSet(false, true)) return
        try {
            executor.execute {
                // A change during the send must be able to schedule another snapshot.
                scheduled.set(false)
                runCatching(publish)
            }
        } catch (_: RejectedExecutionException) {
            scheduled.set(false)
        }
    }
}
