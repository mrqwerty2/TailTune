package dev.tailtune.standalone

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.AudioFocusRequest
import android.media.MediaPlayer
import android.net.ConnectivityManager
import android.net.Uri
import android.os.BatteryManager
import android.content.Intent
import android.content.IntentFilter
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import java.io.File
import org.json.JSONObject
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit

/** All MediaPlayer interactions are serialized on a dedicated Looper; never block a BLE binder callback. */
class PlaybackEngine(
    private val context: Context,
    private val library: MusicLibrary,
    private val changed: () -> Unit,
    private val fetchRemote: (RemoteSong, (Result<File>) -> Unit) -> Unit,
) : AutoCloseable {
    private val thread = HandlerThread("TailTune-Player").apply { start() }
    private val handler = Handler(thread.looper)
    private val audio = context.getSystemService(AudioManager::class.java)
    private var player: MediaPlayer? = null
    private var prepared = false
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
    private fun notifyChange() { changed() }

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
        if (!prepared || !focus.wantsPlayback) return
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
        runCatching { old?.release() }
    }

    private fun startSelection(newIndex: Int) {
        advancePlan = null
        focus.play()
        startAt(newIndex)
    }

    private fun startAt(newIndex: Int) {
        val song = queue.getOrNull(newIndex) ?: return
        index = newIndex
        val expectedVersion = ++requestVersion
        releasePlayer()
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
                startPreparedAudio()
                notifyChange()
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
        if (queue.size >= 20000) throw IllegalArgumentException("Queue full")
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
                            startSelection(index)
                        }
                    }
                }
                "pause" -> pausePlayback()
                "next" -> advance()
                "previous" -> if (queue.isNotEmpty()) {
                    startSelection((index - 1).coerceAtLeast(0))
                }
                "seek" -> if (prepared) {
                    val duration = player?.duration ?: 0
                    player?.seekTo((value ?: 0).coerceIn(0, duration.coerceAtLeast(0)))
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
        val playing = prepared && runCatching { player?.isPlaying == true }.getOrDefault(false)
        val position = if (prepared) runCatching { player?.currentPosition ?: 0 }.getOrDefault(0) else 0
        val duration = if (prepared) runCatching { player?.duration ?: 0 }.getOrDefault(0)
            else current?.durationMs?.toInt() ?: 0
        val batteryManager = context.getSystemService(BatteryManager::class.java)
        val sticky = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = sticky?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = sticky?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
        val battery = if (level >= 0 && scale > 0) (100.0 * level / scale).toInt().coerceIn(0, 100)
            else batteryManager.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
        val charging = if (sticky != null) {
            val status = sticky.getIntExtra(BatteryManager.EXTRA_STATUS, -1)
            status == BatteryManager.BATTERY_STATUS_CHARGING || status == BatteryManager.BATTERY_STATUS_FULL
        } else batteryManager.isCharging
        val volMax = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC).coerceAtLeast(1)
        val volume = audio.getStreamVolume(AudioManager.STREAM_MUSIC) * 100 / volMax
        JSONObject()
            .put("device", JSONObject().put("name", android.os.Build.MODEL)
                .put("batteryPercent", if (battery in 0..100) battery else JSONObject.NULL)
                .put("charging", charging)
                .put("navidromeOnline", navidromeOnline))
            .put("playback", JSONObject()
                .put("isPlaying", playing).put("positionMs", position.coerceAtLeast(0))
                .put("durationMs", duration.coerceAtLeast(0))
                .put("volume", volume).put("shuffle", shuffle).put("repeatMode", repeat.wireValue)
                .put("current", current?.json() ?: JSONObject.NULL))
            .put("queueRevision", revision)
            .put("error", failure?.let { it } ?: JSONObject.NULL)
    }

    override fun close() {
        if (closed) return
        // Release on player Looper, not on BLE Binder thread or UI thread.
        closed = true
        handler.post {
            cancelDownloadTimer()
            download.cancel()
            focus.pause()
            releasePlayer()
            thread.quitSafely()
        }
    }
    private companion object {
        const val REMOTE_ADVANCE_WAIT_MS = 8_000L
    }
}
