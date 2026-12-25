package dev.cmux.android

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.withTimeout
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartBody
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import org.webrtc.AudioSource
import org.webrtc.AudioTrack
import org.webrtc.DataChannel
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription

/** Errors returned by POST /v1/realtime/calls. The message never contains the
 * response body, key or SDP. */
internal class ChiefCallTransportError(val code: String) : Exception(code)

/** Stable, body-free mapping used by the call and JVM tests. */
internal fun chiefCallHttpErrorCode(status: Int) = when (status) {
    401 -> "invalid_api_key"
    403, 404 -> "model_not_found"
    429 -> "rate_limit_exceeded"
    in 500..599 -> "server"
    else -> "refused"
}

internal fun chiefCallAnswerOrNull(body: String): String? = body.takeIf { it.startsWith("v=") }

internal fun chiefCallSessionConfig(session: JSONObject, model: String): JSONObject =
    JSONObject(session.toString()).put("model", model)

/** One WebRTC Realtime connection. The API key is used only by the SDP exchange.
 * Audio is carried by WebRTC and server events by the oai-events data channel,
 * matching iOS VoiceCallLink. */
internal class ChiefCallTransport(
    context: Context,
    private val onEvent: (JSONObject) -> Unit,
    private val onDisconnected: () -> Unit,
) {
    private val app = context.applicationContext
    private val audio = requireNotNull(app.getSystemService(AudioManager::class.java))
    private val main = Handler(Looper.getMainLooper())
    private val closed = AtomicBoolean()
    private val adapter = lazy { ChiefCallRtcAdapter(app) }
    private var peer: PeerConnection? = null
    private var events: DataChannel? = null
    private var microphone: AudioTrack? = null
    private var microphoneSource: AudioSource? = null
    private var connected = false
    private var savedMode: Int? = null
    private var savedSpeaker = false
    private var savedDevice: AudioDeviceInfo? = null
    private var routed = false

    /** Opens the WebRTC offer, exchanges it with OpenAI, and waits for the
     * oai-events data channel. `session` is the iOS VoiceCallSessionConfig
     * object, without the outer session.update event wrapper. */
    suspend fun connect(apiKey: String, model: String, accountId: String, session: JSONObject) {
        check(!closed.get() && peer == null)
        if (app.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            throw ChiefCallTransportError("microphone_denied")
        }
        withContext(Dispatchers.Main.immediate) {
            savedMode = audio.mode
            if (Build.VERSION.SDK_INT >= 31) savedDevice = audio.communicationDevice
            else @Suppress("DEPRECATION") run { savedSpeaker = audio.isSpeakerphoneOn }
            audio.mode = AudioManager.MODE_IN_COMMUNICATION

            val opened = CompletableDeferred<Unit>()
            val gathered = CompletableDeferred<Unit>()
            val observer = observer(opened, gathered)
            val config = PeerConnection.RTCConfiguration(emptyList()).apply {
                sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
                bundlePolicy = PeerConnection.BundlePolicy.MAXBUNDLE
                rtcpMuxPolicy = PeerConnection.RtcpMuxPolicy.REQUIRE
                iceTransportsType = PeerConnection.IceTransportsType.ALL
                continualGatheringPolicy = PeerConnection.ContinualGatheringPolicy.GATHER_ONCE
            }
            val factory = adapter.value.factory
            val pc = factory.createPeerConnection(config, observer)
                ?: throw ChiefCallTransportError("rtc_failed")
            peer = pc
            val source = factory.createAudioSource(MediaConstraints())
            val track = factory.createAudioTrack("cmux-chief-microphone", source)
            microphoneSource = source
            microphone = track
            check(pc.addTrack(track) != null) { "rtc_audio" }
            events = makeEvents(pc, opened)

            try {
                val offer = withTimeout(10_000) { createOffer(pc) }
                withTimeout(10_000) { setLocal(pc, offer) }
                withTimeout(10_000) { gathered.await() }
                val local = pc.localDescription?.description ?: throw ChiefCallTransportError("rtc_offer")
                val answer = exchange(local, chiefCallSessionConfig(session, model), apiKey, accountId)
                if (closed.get()) throw ChiefCallTransportError("network")
                withTimeout(15_000) {
                    setRemote(pc, SessionDescription(SessionDescription.Type.ANSWER, answer))
                    opened.await()
                }
                if (closed.get()) throw ChiefCallTransportError("network")
                connected = true
            } catch (failure: ChiefCallTransportError) {
                close()
                throw failure
            } catch (_: TimeoutCancellationException) {
                close()
                throw ChiefCallTransportError("network")
            } catch (cancel: CancellationException) {
                close()
                throw cancel
            } catch (_: Exception) {
                close()
                throw ChiefCallTransportError("network")
            }
        }
    }

    fun send(event: JSONObject): Boolean {
        val channel = events ?: return false
        if (closed.get() || channel.state() != DataChannel.State.OPEN) return false
        return channel.send(DataChannel.Buffer(ByteBuffer.wrap(event.toString().toByteArray(Charsets.UTF_8)), false))
    }

    fun mute(value: Boolean) { microphone?.setEnabled(!value) }

    /** The server has already stopped the response. Clear only unplayed
     * WebRTC audio, as iOS does. ChiefCallSession sends response.cancel. */
    fun interrupt() {
        if (!closed.get()) send(JSONObject().put("type", "output_audio_buffer.clear"))
    }

    @Suppress("DEPRECATION")
    fun speaker(enabled: Boolean): Boolean {
        if (!connected || closed.get()) return false
        return runCatching {
            val changed = if (Build.VERSION.SDK_INT >= 31) {
                val type = if (enabled) AudioDeviceInfo.TYPE_BUILTIN_SPEAKER else AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
                audio.availableCommunicationDevices.firstOrNull { it.type == type }?.let(audio::setCommunicationDevice) == true
            } else {
                audio.isSpeakerphoneOn = enabled
                audio.isSpeakerphoneOn == enabled
            }
            if (changed) routed = true
            changed
        }.getOrDefault(false)
    }

    fun close() {
        if (!closed.compareAndSet(false, true)) return
        connected = false
        main.post {
            events?.unregisterObserver()
            events?.dispose()
            events = null
            microphone?.setEnabled(false)
            microphone?.dispose()
            microphone = null
            microphoneSource?.dispose()
            microphoneSource = null
            peer?.close()
            peer?.dispose()
            peer = null
            if (routed) @Suppress("DEPRECATION") run {
                if (Build.VERSION.SDK_INT >= 31) {
                    val previous = savedDevice
                    if (previous == null || !audio.setCommunicationDevice(previous)) audio.clearCommunicationDevice()
                } else audio.isSpeakerphoneOn = savedSpeaker
            }
            savedMode?.let { previous -> runCatching { audio.mode = previous } }
            if (adapter.isInitialized()) adapter.value.close()
        }
    }

    private fun observer(
        opened: CompletableDeferred<Unit>, gathered: CompletableDeferred<Unit>,
    ) = object : PeerConnection.Observer {
        override fun onIceGatheringChange(state: PeerConnection.IceGatheringState) {
            if (state == PeerConnection.IceGatheringState.COMPLETE) gathered.complete(Unit)
        }
        override fun onDataChannel(channel: DataChannel) {
            if (channel.label() == "oai-events" && events == null) events = installEvents(channel, opened)
        }
        override fun onConnectionChange(state: PeerConnection.PeerConnectionState) {
            if (state == PeerConnection.PeerConnectionState.FAILED || state == PeerConnection.PeerConnectionState.CLOSED) {
                opened.completeExceptionally(ChiefCallTransportError("network"))
                main.post { if (!closed.get()) { close(); onDisconnected() } }
            }
        }
        override fun onTrack(transceiver: org.webrtc.RtpTransceiver) {
            (transceiver.receiver.track() as? AudioTrack)?.setEnabled(true)
        }
        override fun onSignalingChange(state: PeerConnection.SignalingState) = Unit
        override fun onIceConnectionChange(state: PeerConnection.IceConnectionState) = Unit
        override fun onIceConnectionReceivingChange(receiving: Boolean) = Unit
        override fun onIceCandidate(candidate: org.webrtc.IceCandidate) = Unit
        override fun onIceCandidatesRemoved(candidates: Array<out org.webrtc.IceCandidate>) = Unit
        override fun onAddStream(stream: MediaStream) = Unit
        override fun onRemoveStream(stream: MediaStream) = Unit
        override fun onRenegotiationNeeded() = Unit
    }

    private fun makeEvents(pc: PeerConnection, opened: CompletableDeferred<Unit>) =
        installEvents(pc.createDataChannel("oai-events", DataChannel.Init()), opened)

    private fun installEvents(channel: DataChannel, opened: CompletableDeferred<Unit>): DataChannel {
        channel.registerObserver(object : DataChannel.Observer {
            override fun onStateChange() {
                when (channel.state()) {
                    DataChannel.State.OPEN -> opened.complete(Unit)
                    DataChannel.State.CLOSED -> {
                        opened.completeExceptionally(ChiefCallTransportError("network"))
                        main.post { if (!closed.get()) { close(); onDisconnected() } }
                    }
                    else -> Unit
                }
            }
            override fun onMessage(buffer: DataChannel.Buffer) {
                if (closed.get() || buffer.binary || buffer.data.remaining() > 262_144) return
                val bytes = ByteArray(buffer.data.remaining())
                buffer.data.get(bytes)
                runCatching { JSONObject(String(bytes, Charsets.UTF_8)) }
                    .onSuccess { main.post { if (!closed.get()) onEvent(it) } }
            }
            override fun onBufferedAmountChange(previousAmount: Long) = Unit
        })
        return channel
    }

    private suspend fun createOffer(pc: PeerConnection): SessionDescription = suspendCancellableCoroutine { continuation ->
        pc.createOffer(object : SdpObserver {
            override fun onCreateSuccess(value: SessionDescription) = continuation.resume(value)
            override fun onCreateFailure(error: String) = continuation.resumeWithException(ChiefCallTransportError("rtc_offer"))
            override fun onSetSuccess() = Unit
            override fun onSetFailure(error: String) = Unit
        }, MediaConstraints())
    }

    private suspend fun setLocal(pc: PeerConnection, description: SessionDescription) = setDescription { observer ->
        pc.setLocalDescription(observer, description)
    }

    private suspend fun setRemote(pc: PeerConnection, description: SessionDescription) = setDescription { observer ->
        pc.setRemoteDescription(observer, description)
    }

    private suspend fun setDescription(start: (SdpObserver) -> Unit) = suspendCancellableCoroutine<Unit> { continuation ->
        start(object : SdpObserver {
            override fun onSetSuccess() = continuation.resume(Unit)
            override fun onSetFailure(error: String) = continuation.resumeWithException(ChiefCallTransportError("rtc_sdp"))
            override fun onCreateSuccess(value: SessionDescription) = Unit
            override fun onCreateFailure(error: String) = Unit
        })
    }

    private suspend fun exchange(sdp: String, session: JSONObject, apiKey: String, accountId: String): String = withContext(Dispatchers.IO) {
        val safety = MessageDigest.getInstance("SHA-256")
            .digest("cmux-chief-call:$accountId".toByteArray())
            .joinToString("") { "%02x".format(it) }
        var last: ChiefCallTransportError? = null
        repeat(2) { attempt ->
            if (closed.get()) throw ChiefCallTransportError("network")
            val body = MultipartBody.Builder("cmux-$attempt-${safety.take(12)}")
                .setType(MultipartBody.FORM)
                .addFormDataPart("sdp", null, sdp.toRequestBody("application/sdp".toMediaType()))
                .addFormDataPart("session", null, session.toString().toRequestBody("application/json".toMediaType()))
                .build()
            val request = Request.Builder().url("https://api.openai.com/v1/realtime/calls")
                .header("Authorization", "Bearer $apiKey")
                .header("OpenAI-Safety-Identifier", safety).post(body).build()
            val response = runCatching { client.newCall(request).execute() }.getOrElse {
                last = ChiefCallTransportError("network")
                return@repeat
            }
            response.use {
                if (it.isSuccessful) {
                    val answer = chiefCallAnswerOrNull(it.body?.string().orEmpty())
                    if (answer != null) return@withContext answer
                    last = ChiefCallTransportError("refused")
                } else {
                    val code = chiefCallHttpErrorCode(it.code)
                    last = ChiefCallTransportError(code)
                    if (it.code !in 500..599 || attempt == 1) return@repeat
                }
            }
        }
        throw (last ?: ChiefCallTransportError("network"))
    }

    private companion object {
        val client = OkHttpClient.Builder().followRedirects(false).followSslRedirects(false)
            .retryOnConnectionFailure(false).callTimeout(20, TimeUnit.SECONDS).build()
    }
}

private class ChiefCallRtcAdapter(context: Context) : AutoCloseable {
    // Both stream and audio calls share one process-wide WebRTC initializer.
    init { RtcAdapter.initialize(context) }
    val factory: PeerConnectionFactory = PeerConnectionFactory.builder().createPeerConnectionFactory()
    override fun close() = factory.dispose()
}
