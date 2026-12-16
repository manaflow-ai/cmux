package dev.cmux.android

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Base64
import java.security.MessageDigest
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject

/** Single-use Realtime connection. Only the session decides when to connect and send
 * context. PCM is never written to disk, logged or retained for reconnection. */
internal class ChiefCallTransport(
    context: Context,
    private val onEvent: (JSONObject) -> Unit,
    private val onDisconnected: () -> Unit,
) {
    private val app = context.applicationContext
    private val audio = requireNotNull(app.getSystemService(AudioManager::class.java))
    private val main = Handler(Looper.getMainLooper())
    private val closed = AtomicBoolean()
    private val outgoing = ArrayBlockingQueue<Chunk>(256)
    private data class Chunk(val pcm: ByteArray, val epoch: Long)
    @Volatile private var link: WebSocket? = null
    private var started = false
    private var savedMode = AudioManager.MODE_NORMAL
    private var savedSpeaker = false
    private var savedDevice: AudioDeviceInfo? = null
    private var routingChanged = false
    private var discard = false
    private var itemId = ""
    private var contentIndex = 0
    private var done = false
    private var itemStart = 0L
    private var queuedFrames = 0L
    @Volatile private var epoch = 0L
    @Volatile private var muted = false
    @Volatile private var played = 0L

    fun connect(apiKey: String, model: String, accountId: String) {
        check(link == null && !closed.get())
        val safety = MessageDigest.getInstance("SHA-256")
            .digest("cmux-chief-call:$accountId".toByteArray())
            .joinToString("") { "%02x".format(it) }
        val endpoint = "https://api.openai.com/v1/realtime".toHttpUrl()
            .newBuilder().addQueryParameter("model", model).build()
        val request = Request.Builder().url(endpoint)
            .header("Authorization", "Bearer $apiKey")
            .header("OpenAI-Safety-Identifier", safety)
            .build()
        link = client.newWebSocket(request, object : WebSocketListener() {
            override fun onMessage(webSocket: WebSocket, text: String) {
                if (closed.get()) return
                try {
                    val event = JSONObject(text)
                    val type = event.optString("type")
                    if (type == "response.output_audio.delta" || type == "response.audio.delta") {
                        val bytes = Base64.decode(event.getString("delta"), Base64.DEFAULT)
                        val id = event.getString("item_id")
                        val index = event.optInt("content_index")
                        main.post {
                            if (!closed.get() && !discard) {
                                if (itemId != id || contentIndex != index) {
                                    itemStart = queuedFrames
                                }
                                queuedFrames += bytes.size / 2
                                itemId = id
                                contentIndex = index
                                if (!outgoing.offer(Chunk(bytes, epoch))) disconnect()
                            }
                        }
                    } else main.post {
                        if (!closed.get()) {
                            when (type) {
                                "session.updated" -> if (!started && !startAudio()) {
                                    disconnect()
                                    return@post
                                }
                                "input_audio_buffer.speech_started" -> interrupt()
                                "response.created" -> {
                                    discard = false
                                    done = false
                                }
                                "response.output_audio.done", "response.audio.done" -> {
                                    done = true
                                    if (played >= queuedFrames && outgoing.isEmpty()) itemId = ""
                                }
                            }
                            onEvent(event)
                        }
                    }
                } catch (_: Exception) {
                    disconnect()
                }
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                val code = when (response?.code) {
                    401 -> "invalid_api_key"
                    403, 404 -> "model_not_found"
                    429 -> "rate_limit_exceeded"
                    else -> null
                }
                response?.close()
                if (code != null) main.post {
                    if (!closed.get()) {
                        onEvent(JSONObject().put("type", "error").put("error", JSONObject().put("code", code)))
                    }
                }
                disconnect()
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) = disconnect()
        })
        main.postDelayed({ if (!started && !closed.get()) disconnect() }, 25_000)
    }

    fun send(event: JSONObject): Boolean {
        val socket = link ?: return false
        return !closed.get() && socket.send(event.toString())
    }

    fun mute(value: Boolean) { muted = value }

    /** Realtime WebSocket clients must truncate any part not yet played on barge-in. */
    fun interrupt() {
        if (closed.get() || discard || itemId.isEmpty() && done) return
        discard = true
        val item = itemId
        itemId = ""
        val millis = (played - itemStart).coerceIn(0L, queuedFrames - itemStart) * 1000 / RATE
        queuedFrames = 0L
        itemStart = 0L
        epoch++
        outgoing.clear()
        if (item.isNotEmpty()) {
            send(JSONObject().put("type", "conversation.item.truncate")
                .put("item_id", item).put("content_index", contentIndex).put("audio_end_ms", millis))
            signal("cleared")
        }
    }

    @Suppress("DEPRECATION")
    fun speaker(enabled: Boolean): Boolean {
        if (!started || closed.get()) return false
        return runCatching {
            if (Build.VERSION.SDK_INT >= 31) {
                val target = if (enabled) AudioDeviceInfo.TYPE_BUILTIN_SPEAKER else AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
                val device = audio.availableCommunicationDevices.firstOrNull { it.type == target }
                device != null && audio.setCommunicationDevice(device)
            } else {
                audio.isSpeakerphoneOn = enabled
                audio.isSpeakerphoneOn == enabled
            }
        }.getOrDefault(false).also { if (it) routingChanged = true }
    }

    @Suppress("DEPRECATION")
    private fun startAudio(): Boolean {
        if (app.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) return false
        return runCatching {
            savedMode = audio.mode
            if (Build.VERSION.SDK_INT >= 31) savedDevice = audio.communicationDevice
            else savedSpeaker = audio.isSpeakerphoneOn
            audio.mode = AudioManager.MODE_IN_COMMUNICATION
            started = true
            thread(name = "Chief capture") { runCatching { capture() }.onFailure { disconnect() } }
            thread(name = "Chief playback") { runCatching { playback() }.onFailure { disconnect() } }
            true
        }.getOrDefault(false)
    }

    private fun format(mask: Int) = AudioFormat.Builder().setSampleRate(RATE)
        .setEncoding(PCM).setChannelMask(mask).build()

    private fun capture() {
        if (app.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            disconnect()
            return
        }
        val mask = AudioFormat.CHANNEL_IN_MONO
        val min = AudioRecord.getMinBufferSize(RATE, mask, PCM)
        check(min > 0)
        val mic = AudioRecord.Builder().setAudioSource(MediaRecorder.AudioSource.VOICE_COMMUNICATION)
            .setAudioFormat(format(mask)).setBufferSizeInBytes(maxOf(min, 3840)).build()
        var echo: AcousticEchoCanceler? = null
        try {
            if (closed.get()) return
            if (AcousticEchoCanceler.isAvailable()) {
                echo = AcousticEchoCanceler.create(mic.audioSessionId)
                echo?.setEnabled(true)
            }
            mic.startRecording()
            val buffer = ByteArray(RATE / 50 * 2) // 20 ms of little-endian, mono PCM16
            while (!closed.get()) {
                val wasMuted = muted
                val count = mic.read(buffer, 0, buffer.size)
                check(count > 0)
                if (wasMuted || muted) buffer.fill(0)
                // Silence lets the server finish a turn when mute is tapped mid-word.
                val audio = Base64.encodeToString(buffer, 0, count, Base64.NO_WRAP)
                check(send(JSONObject().put("type", "input_audio_buffer.append").put("audio", audio)))
            }
        } finally {
            echo?.release()
            mic.release()
        }
    }

    private fun playback() {
        val mask = AudioFormat.CHANNEL_OUT_MONO
        val min = AudioTrack.getMinBufferSize(RATE, mask, PCM)
        check(min > 0)
        val track = AudioTrack.Builder().setAudioAttributes(AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
            .setAudioFormat(format(mask)).setBufferSizeInBytes(maxOf(min, 3840))
            .setTransferMode(AudioTrack.MODE_STREAM).build()
        try {
            var active = 0L
            var written = 0L
            var speaking = false
            track.play()
            while (!closed.get()) {
                val chunk = outgoing.poll(20, TimeUnit.MILLISECONDS)
                if (active != epoch) {
                    track.pause()
                    track.flush()
                    track.play()
                    written = 0
                    played = 0
                    active = epoch
                    speaking = false
                }
                if (chunk != null && chunk.epoch == active) {
                    if (!speaking) {
                        speaking = true
                        signal("started", active)
                    }
                    var offset = 0
                    while (offset < chunk.pcm.size && active == epoch && !closed.get()) {
                        val size = minOf(chunk.pcm.size - offset, 960)
                        val n = track.write(chunk.pcm, offset, size, AudioTrack.WRITE_BLOCKING)
                        check(n > 0)
                        offset += n
                        written += n / 2
                        played = track.playbackHeadPosition.toLong() and 0xffffffffL
                    }
                } else if (speaking) {
                    played = track.playbackHeadPosition.toLong() and 0xffffffffL
                    if (played >= written) {
                        speaking = false
                        signal("stopped", active)
                    }
                }
            }
        } finally {
            track.release()
        }
    }

    private fun signal(status: String, turn: Long = epoch) {
        main.post {
            if (turn == epoch && !closed.get()) {
                if (status == "stopped" && done && played >= queuedFrames && outgoing.isEmpty()) itemId = ""
                onEvent(JSONObject().put("type", "output_audio_buffer.$status"))
            }
        }
    }

    private fun disconnect() {
        main.post {
            if (!closed.get()) {
                close()
                onDisconnected()
            }
        }
    }

    @Suppress("DEPRECATION")
    fun close() {
        if (!closed.compareAndSet(false, true)) return
        main.removeCallbacksAndMessages(null)
        link?.cancel()
        link = null
        outgoing.clear()
        if (started) {
            if (routingChanged) runCatching {
                if (Build.VERSION.SDK_INT >= 31) {
                    val previous = savedDevice
                    if (previous == null || !audio.setCommunicationDevice(previous)) audio.clearCommunicationDevice()
                } else audio.isSpeakerphoneOn = savedSpeaker
            }
            runCatching { audio.mode = savedMode }
        }
    }

    private companion object {
        const val RATE = 24_000
        const val PCM = AudioFormat.ENCODING_PCM_16BIT
        val client = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false)
            .retryOnConnectionFailure(false).pingInterval(15, TimeUnit.SECONDS).build()
    }
}
