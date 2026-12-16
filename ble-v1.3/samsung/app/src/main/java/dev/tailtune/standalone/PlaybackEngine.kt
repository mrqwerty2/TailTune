package dev.tailtune.standalone

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.AudioFocusRequest
import android.media.MediaPlayer
import android.net.ConnectivityManager
import android.net.Uri
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import java.io.File
import org.json.JSONObject
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit

/** All MediaPlayer interactions are serialized on a dedicated Looper; never block a BLE binder callback. */
internal class PlaybackEngine(
    private val context: Context,
    private val library: MusicLibrary,
    private val changed: () -> Unit,
    private val fetchRemote: (RemoteSong, (Result<File>) -> Unit) -> Unit,
    private val networkStatus: () -> SamsungNetworkStatus?,
    private val metadataHost: () -> String?,
    private val metadataStatus: () -> String,
) : AutoCloseable {
    private val thread = HandlerThread("TailTune-Player").apply { start() }
    private val handler = Handler(thread.looper)
    private val audio = context.getSystemService(AudioManager::class.java)
    private var player: MediaPlayer? = null
    private var prepared = false
    private val battery = SamsungBatteryReader(context)
    private val connectivity = context.getSystemService(ConnectivityManager::class.java)
    private val audioAttributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA)
        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
        .build()
    private var focusRequest: AudioFocusRequest? = null
    private val focus = PlaybackFocus(::requestAudioFocus, ::abandonAudioFocus)
    private var advancePlan: PlaybackAdvance? = null
    private var queue: MutableList<LocalSong> = mutableListOf()
    private var index = -1
    private var revision = 0
    private var shuffle = false
    private var repeat = RepeatMode.OFF
    private var failure: String? = null
    private var requestVersion = 0L
    private val download = PlaybackDownload()
    private var downloadTimer: Runnable? = null
    @Volatile var navidromeOnline: Boolean = false
    @Volatile private var closed = false
    private val checkpoints = PlaybackCheckpointStore(context)
    private var lastCheckpoint: PlaybackCheckpoint? = null
    private var resumePosition: Int? = null
    private var restoringPosition: Int? = null
    private var checkpointAt: Long? = null
    private val checkpointTask = Runnable {
        checkpointAt = null
        if (!closed) {
            saveCheckpoint()
            if (isPlaying()) scheduleCheckpoint(CHECKPOINT_PERIOD_MS)
        }
    }

    init {
        // Restore before serving BLE commands, without opening audio or asking for focus.
        handler.post {
            if (closed) return@post
            val checkpoint = checkpoints.read() ?: return@post
            val restored = checkpoint.restore(library::find)
            queue = restored.queue.toMutableList()
            index = restored.index
            resumePosition = restored.positionMs.takeIf { index >= 0 && it > 0 }
            shuffle = checkpoint.shuffle
            repeat = checkpoint.repeat
            lastCheckpoint = checkpoint
            revision++
        }
    }

    private fun <T> onPlayer(block: () -> T): T {
        if (closed) throw IllegalStateException("Player stopped")
        if (Looper.myLooper() == thread.looper) return block()
        val result = CompletableFuture<T>()
        val accepted = handler.post {
            try {
                check(!closed) { "Player stopped" }
                result.complete(block())
            } catch (e: Exception) {
                result.completeExceptionally(e)
            }
        }
        check(accepted) { "Player stopped" }
        return result.get(8, TimeUnit.SECONDS)
    }

    private fun active(): LocalSong? = queue.getOrNull(index)
    private fun isPlaying(): Boolean =
        prepared && runCatching { player?.isPlaying == true }.getOrDefault(false)

    private fun positionMs(): Int = resumePosition ?: if (prepared) {
        runCatching { player?.currentPosition ?: 0 }.getOrDefault(0).coerceAtLeast(0)
    } else {
        0
    }

    private fun notifyChange() {
        scheduleCheckpoint(CHECKPOINT_CHANGE_MS)
        changed()
    }

    private fun scheduleCheckpoint(delayMs: Long) {
        if (closed) return
        val due = SystemClock.uptimeMillis() + delayMs
        if (checkpointAt?.let { it <= due } == true) return
        handler.removeCallbacks(checkpointTask)
        checkpointAt = due
        handler.postAtTime(checkpointTask, due)
    }

    private fun saveCheckpoint() {
        if (queue.size > PlaybackCheckpoint.QUEUE_LIMIT) return
        val checkpoint = PlaybackCheckpoint(queue.map { it.id }, index, positionMs(), shuffle, repeat)
        if (checkpoint != lastCheckpoint && !closed && checkpoints.save(checkpoint)) {
            lastCheckpoint = checkpoint
        }
    }

    private fun requestAudioFocus(): Boolean {
        lateinit var request: AudioFocusRequest
        request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(audioAttributes)
            .setWillPauseWhenDucked(true)
            .setOnAudioFocusChangeListener({ change ->
                if (closed || focusRequest !== request) return@setOnAudioFocusChangeListener
                when (change) {
                    AudioManager.AUDIOFOCUS_GAIN -> {
                        focus.gain()
                        startPreparedAudio()
                    }
                    AudioManager.AUDIOFOCUS_LOSS -> pausePlayback()
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT,
                    AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                        focus.loseTransiently()
                        pauseAudio()
                    }
                }
                notifyChange()
            }, handler)
            .build()
        if (audio.requestAudioFocus(request) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
            failure = "Audio focus is unavailable. Try Play again."
            return false
        }
        focusRequest = request
        return true
    }

    private fun abandonAudioFocus() {
        val request = focusRequest ?: return
        focusRequest = null
        audio.abandonAudioFocusRequest(request)
    }

    private fun startPreparedAudio() {
        if (!prepared || restoringPosition != null || !focus.wantsPlayback) return
        val mp = player ?: return
        try {
            if (focus.canStart() && !mp.isPlaying) mp.start()
        } catch (_: IllegalStateException) {
            failTrack("Could not start audio")
        }
    }

    private fun pauseAudio() {
        if (!prepared) return
        try {
            player?.let { if (it.isPlaying) it.pause() }
        } catch (_: IllegalStateException) {
            failTrack("Could not pause audio")
        }
    }

    private fun pausePlayback() {
        focus.pause()
        pauseAudio()
    }

    private fun hasNetwork(): Boolean = connectivity.activeNetwork != null

    private fun releasePlayer() {
        val old = player
        player = null
        prepared = false
        restoringPosition = null
        runCatching { old?.release() }
    }

    private fun startSelection(newIndex: Int) {
        advancePlan = null
        focus.play()
        startAt(newIndex)
    }

    private fun startAt(newIndex: Int, position: Int? = null) {
        val song = queue.getOrNull(newIndex) ?: return
        index = newIndex
        val expectedVersion = ++requestVersion
        releasePlayer()
        resumePosition = position
        cancelDownloadTimer()
        download.cancel()
        failure = null
        revision++

        if (song.downloaded) {
            openAudio(song.uri, expectedVersion)
        } else if (hasNetwork()) {
            focus.releaseIfHeld()
            val hasFallback = advancePlan?.hasLocalFallback { queue[it].downloaded } == true
            val deadline = if (hasFallback) SystemClock.uptimeMillis() + REMOTE_ADVANCE_WAIT_MS else null
            val request = download.begin(deadline)
            if (deadline != null) {
                val timer = Runnable { finishDownload(request, expectedVersion, result = null) }
                downloadTimer = timer
                handler.postAtTime(timer, deadline)
            }
            fetchRemote(song.remote) { result ->
                if (!closed) handler.post { finishDownload(request, expectedVersion, result) }
            }
        } else {
            advancePlan?.downloadFailed()
            failTrack("Track is unavailable offline")
        }
        notifyChange()
    }

    private fun cancelDownloadTimer() {
        downloadTimer?.let(handler::removeCallbacks)
        downloadTimer = null
    }

    private fun finishDownload(
        request: PlaybackDownload.Request,
        version: Long,
        result: Result<File>?,
    ) {
        if (closed || version != requestVersion) return
        when (download.resolve(request, SystemClock.uptimeMillis())) {
            PlaybackDownload.Resolution.OBSOLETE -> return
            PlaybackDownload.Resolution.TIMED_OUT -> {
                cancelDownloadTimer()
                advancePlan?.downloadFailed()
                failTrack("Navidrome did not respond in time")
            }
            PlaybackDownload.Resolution.RESULT -> {
                cancelDownloadTimer()
                val file = result?.getOrNull()
                if (file != null) {
                    openAudio(Uri.fromFile(file), version)
                } else {
                    advancePlan?.downloadFailed()
                    failTrack("Could not download track from Navidrome")
                }
            }
        }
    }

    private fun openAudio(mediaUri: Uri, expectedVersion: Long) {
        try {
            // Use a new instance so delayed callbacks from a released track cannot target new listeners.
            val mp = MediaPlayer().also { player = it }
            mp.setAudioAttributes(audioAttributes)
            mp.setDataSource(context, mediaUri)
            mp.setOnPreparedListener { ready ->
                if (!isCurrent(ready, expectedVersion)) return@setOnPreparedListener
                prepared = true
                finishRestoreSeek(ready)
            }
            mp.setOnSeekCompleteListener { ready ->
                if (isCurrent(ready, expectedVersion) && restoringPosition != null) {
                    finishRestoreSeek(ready)
                }
            }
            mp.setOnCompletionListener { completed ->
                if (isCurrent(completed, expectedVersion) && focus.wantsPlayback) {
                    advance(completion = true)
                }
            }
            mp.setOnErrorListener { failed, _, _ ->
                if (isCurrent(failed, expectedVersion)) failTrack("Could not decode music file")
                true
            }
            mp.prepareAsync()
        } catch (_: Exception) {
            failTrack("Could not open music file")
        }
    }

    private fun finishRestoreSeek(mp: MediaPlayer) {
        try {
            val target = resumePosition?.coerceAtMost(mp.duration.coerceAtLeast(0)) ?: 0
            val completed = restoringPosition
            if (target != completed && (target > 0 || completed != null)) {
                restoringPosition = target
                mp.seekTo(target.toLong(), MediaPlayer.SEEK_CLOSEST)
            } else {
                restoringPosition = null
                resumePosition = null
                startPreparedAudio()
            }
            notifyChange()
        } catch (_: IllegalStateException) {
            failTrack("Could not resume audio")
        }
    }

    private fun isCurrent(mp: MediaPlayer, version: Long): Boolean =
        !closed && player === mp && requestVersion == version

    private fun failTrack(message: String) {
        releasePlayer()
        failure = message
        val plan = advancePlan
        if (focus.wantsPlayback && plan != null) {
            // Queue the next candidate so many synchronous decode failures cannot recurse.
            handler.post {
                if (!closed && advancePlan === plan && focus.wantsPlayback) {
                    continueAdvance(plan, completion = false)
                }
            }
        } else {
            focus.pause()
        }
        notifyChange()
    }

    private fun advance(completion: Boolean = false) {
        if (queue.isEmpty()) return
        val plan = PlaybackAdvance(queue.size, index, repeat, shuffle, replayCurrent = completion)
        advancePlan = plan
        focus.play()
        continueAdvance(plan, completion)
    }

    private fun continueAdvance(plan: PlaybackAdvance, completion: Boolean) {
        val next = plan.next(hasNetwork()) { queue[it].downloaded }
        if (next != null) {
            startAt(next)
            return
        }
        advancePlan = null
        pausePlayback()
        if (completion && prepared) runCatching { player?.seekTo(0) }
        if (failure == null && plan.skippedUnavailable) {
            failure = "No more tracks are available offline"
        }
        notifyChange()
    }

    fun playPlaylist(id: String, startIndex: Int): JSONObject = onPlayer {
        val items = library.playlist(id)
        if (items.isEmpty()) throw IllegalArgumentException("No tracks in this playlist")
        queue = items.toMutableList()
        startSelection(startIndex.coerceIn(queue.indices))
        JSONObject().put("accepted", true)
    }

    fun playTrack(id: String): JSONObject = onPlayer {
        val track = library.find(id) ?: throw IllegalArgumentException("Track not found")
        if (queue.isEmpty()) queue.add(track)
        else if (queue.none { it.id == id }) queue.add(track)
        startSelection(queue.indexOfFirst { it.id == id })
        JSONObject().put("accepted", true)
    }

    fun addToQueue(id: String): JSONObject = onPlayer {
        val track = library.find(id) ?: throw IllegalArgumentException("Track not found")
        if (queue.size >= PlaybackCheckpoint.QUEUE_LIMIT) throw IllegalArgumentException("Queue full")
        queue.add(track)
        revision++
        notifyChange()
        JSONObject().put("accepted", true)
    }

    fun control(action: String, value: Int?): JSONObject = onPlayer {
        try {
            when (action) {
                "play", "toggle" -> {
                    if (action == "toggle" && focus.wantsPlayback) {
                        pausePlayback()
                    } else if (index < 0 && library.songs.isNotEmpty()) {
                        queue = library.songs.toMutableList()
                        startSelection(0)
                    } else {
                        focus.play()
                        if (prepared) {
                            failure = null
                            startPreparedAudio()
                        } else if (!download.isPending && player == null && index in queue.indices) {
                            advancePlan = null
                            startAt(index, resumePosition)
                        }
                    }
                }
                "pause" -> pausePlayback()
                "next" -> advance()
                "previous" -> if (queue.isNotEmpty()) {
                    startSelection((index - 1).coerceAtLeast(0))
                }
                "seek" -> active()?.let { track ->
                    val duration = player?.takeIf { prepared }?.duration
                        ?: track.durationMs.coerceIn(0, Int.MAX_VALUE.toLong()).toInt()
                    val target = (value ?: 0).coerceIn(0, duration.coerceAtLeast(0))
                    when {
                        restoringPosition != null || !prepared -> resumePosition = target
                        else -> player?.seekTo(target)
                    }
                }
                "volume" -> {
                    val max = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1)
                    audio.setStreamVolume(AudioManager.STREAM_MUSIC, (max * (value ?: 50) / 100).coerceIn(0, max), 0)
                }
                "shuffle" -> shuffle = !shuffle
                "repeat" -> repeat = repeat.next()
                else -> throw IllegalArgumentException("Unknown control")
            }
        } catch (e: IllegalStateException) {
            failure = e.message ?: "Playback state error"
        }
        notifyChange()
        JSONObject().put("accepted", true)
    }

    fun queue(offset: Int, limit: Int): JSONObject = onPlayer {
        MusicLibrary.page(queue.drop(offset).take(limit).map { it.json() }, offset, limit, queue.size, prePaged = true)
    }

    fun snapshot(): JSONObject = onPlayer {
        val current = active()
        val duration = if (prepared) runCatching { player?.duration ?: 0 }.getOrDefault(0)
            else current?.durationMs?.toInt() ?: 0
        val volMax = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1)
        val volume = audio.getStreamVolume(AudioManager.STREAM_MUSIC) * 100 / volMax
        val device = JSONObject().put("name", android.os.Build.MODEL)
            .put("navidromeOnline", navidromeOnline)
            .put("appVersion", BuildConfig.VERSION_NAME)
        metadataHost()?.let { device.put("metadataHost", it).put("metadataPort", MetadataHttp.PORT) }
        device.put("metadataServerStatus", metadataStatus())
        battery.read().addTo(device)
        networkStatus()?.addTo(device)
        JSONObject()
            .put("device", device)
            .put("playback", JSONObject()
                .put("isPlaying", isPlaying()).put("positionMs", positionMs())
                .put("durationMs", duration.coerceAtLeast(0))
                .put("volume", volume).put("shuffle", shuffle).put("repeatMode", repeat.wireValue)
                .put("current", current?.json(includeArtwork = true) ?: JSONObject.NULL))
            .put("queueRevision", revision)
            .put("error", failure?.let { it } ?: JSONObject.NULL)
    }

    override fun close() {
        if (closed) return
        // Release on player Looper, not on BLE Binder thread or UI thread.
        closed = true
        handler.post {
            handler.removeCallbacks(checkpointTask)
            cancelDownloadTimer()
            download.cancel()
            focus.pause()
            releasePlayer()
            thread.quitSafely()
        }
    }
    private companion object {
        const val REMOTE_ADVANCE_WAIT_MS = 8_000L
        const val CHECKPOINT_CHANGE_MS = 1_000L
        const val CHECKPOINT_PERIOD_MS = 15_000L
    }
}
