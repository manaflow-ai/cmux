package dev.cmux.android

import android.content.Context
import java.nio.ByteBuffer
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import org.webrtc.CandidatePairChangeEvent
import org.webrtc.DataChannel
import org.webrtc.DefaultVideoDecoderFactory
import org.webrtc.EglBase
import org.webrtc.IceCandidate
import org.webrtc.Logging
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.MediaStreamTrack
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RtpTransceiver
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import org.webrtc.VideoTrack

/** One viewer-only peer per ticket. The Session DO authenticates the device and
 * admits the ticket before any connectivity checks. Rust verifies the Mac's
 * DTLS identity before its description or candidates reach libwebrtc.
 *
 * All peer ownership is on the UI thread. Network and native callbacks only
 * enqueue events. The UI calls close after detaching its video sink.
 */
internal class StreamRtc(
    context: Context,
    private val hub: StreamHubIdentity,
    private val ticket: JSONObject,
) : AutoCloseable {
    private val app = context.applicationContext
    private val signaling = StreamRtcSignaling(ticket)
    private val channels = mutableListOf<DataChannel>()
    private var peer: PeerConnection? = null
    private var socket: WebSocket? = null
    private var input: DataChannel? = null
    private var pointer: DataChannel? = null
    private var lastButtons = 0
    private var closed = false
    private var stopped = false
    private var leaving = false
    private var started = false
    private val events = Channel<Event>(256)
    private val incoming = Channel<String>(128)
    private val inputDrained = Channel<Unit>(Channel.CONFLATED)
    private val active = MutableStateFlow(false)
    private val track = MutableStateFlow<VideoTrack?>(null)
    private val adapter = lazy { RtcAdapter(app) }
    val eglContext: EglBase.Context get() = adapter.value.egl.eglBaseContext
    val video: StateFlow<VideoTrack?> = track
    val ready: StateFlow<Boolean> = active
    val messages: Flow<String> = incoming.receiveAsFlow()

    private sealed interface Event {
        object Opened : Event
        object LostSignaling : Event
        object InputOpen : Event
        object End : Event
        class Text(val text: String) : Event
        class LocalCandidate(val ice: IceCandidate) : Event
        class Route(val relay: Boolean) : Event
    }

    private fun post(event: Event) {
        if (!events.trySend(event).isSuccess) events.close(StreamHubError("rtc_overload"))
    }

    private val listener = object : WebSocketListener() {
        override fun onOpen(webSocket: WebSocket, response: Response) = post(Event.Opened)
        override fun onMessage(webSocket: WebSocket, text: String) =
            post(if (text.length <= 131072) Event.Text(text) else Event.End)
        override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
            webSocket.close(1000, null)
            post(Event.LostSignaling)
        }
        override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
            post(Event.LostSignaling)
        }
    }

    private val observer = object : PeerConnection.Observer {
        override fun onIceCandidate(candidate: IceCandidate) = post(Event.LocalCandidate(candidate))
        override fun onConnectionChange(state: PeerConnection.PeerConnectionState) {
            if (state == PeerConnection.PeerConnectionState.FAILED ||
                state == PeerConnection.PeerConnectionState.CLOSED) post(Event.End)
        }
        override fun onSelectedCandidatePairChanged(event: CandidatePairChangeEvent) {
            post(Event.Route(listOf(event.local, event.remote).any { it.sdp.contains(" typ relay") }))
        }
        override fun onIceConnectionChange(state: PeerConnection.IceConnectionState) = Unit
        override fun onSignalingChange(state: PeerConnection.SignalingState) = Unit
        override fun onIceConnectionReceivingChange(active: Boolean) = Unit
        override fun onIceGatheringChange(state: PeerConnection.IceGatheringState) = Unit
        override fun onIceCandidatesRemoved(candidates: Array<out IceCandidate>) = Unit
        override fun onAddStream(stream: MediaStream) = Unit
        override fun onRemoveStream(stream: MediaStream) = Unit
        override fun onDataChannel(channel: DataChannel) = Unit
        override fun onRenegotiationNeeded() = Unit
    }

    private fun openChannel(pc: PeerConnection, label: String, ordered: Boolean = true): DataChannel {
        val options = DataChannel.Init().also {
            it.ordered = ordered
            if (!ordered) it.maxRetransmits = 0
        }
        val channel = pc.createDataChannel(label, options) ?: throw StreamHubError("rtc_input")
        channels.add(channel)
        channel.registerObserver(object : DataChannel.Observer {
            override fun onBufferedAmountChange(previousAmount: Long) {
                if (label == "input") inputDrained.trySend(Unit)
            }
            override fun onStateChange() {
                if (label == "input") when (channel.state()) {
                    DataChannel.State.OPEN -> post(Event.InputOpen)
                    DataChannel.State.CLOSED -> post(Event.End)
                    else -> Unit
                }
            }

            override fun onMessage(buffer: DataChannel.Buffer) {
                // Buffer memory is valid only in this callback.
                if (buffer.binary || buffer.data.remaining() > 262144 || label == "focus") return
                val text = Charsets.UTF_8.decode(buffer.data).toString()
                if (incoming.trySend(text).isFailure && ordered) post(Event.End)
            }
        })
        return channel
    }

    /** The stream input adapter applies the shared capability and view-only rules.
     * Never queue input across a reconnect or drop a button release silently. */
    fun send(text: String): Boolean {
        val target = input ?: return false
        if (!active.value || closed) return false
        val bytes = text.toByteArray()
        // Button transitions stay ordered. Pointer motion uses the lossy
        // channel when it is available, matching the shared viewer.
        val movement = if (bytes.size < 512) runCatching { JSONObject(text) }.getOrNull() else null
        if (movement != null && movement.optString("t") == "move") {
            val buttons = movement.optInt("b")
            val motionOnly = buttons == lastButtons
            lastButtons = buttons
            val fast = pointer
            if (motionOnly && fast != null && fast.state() == DataChannel.State.OPEN &&
                fast.send(DataChannel.Buffer(ByteBuffer.wrap(bytes), false))) return true
        }
        val sent = bytes.size <= 65536 && target.bufferedAmount() <= 1024L * 1024L &&
            target.send(DataChannel.Buffer(ByteBuffer.wrap(bytes), false))
        if (!sent) post(Event.End)
        return sent
    }

    /** Wait for SCTP to drain between image chunks, leaving space for keyboard and
     * button events. Cancellation propagates back to the paste coroutine. */
    suspend fun sendImageChunk(text: String): Boolean = withContext(Dispatchers.Main.immediate) {
        val target = input ?: return@withContext false
        withTimeoutOrNull(15_000L) {
            while (!stopped && active.value && target.bufferedAmount() >= 512L * 1024L) {
                if (inputDrained.receiveCatching().isClosed) return@withTimeoutOrNull false
            }
            !stopped && send(text)
        } ?: false
    }

    private fun signal(text: String) {
        // A dropped signaling socket must not tear down a working peer.
        if (socket?.send(text) != true && !active.value) throw StreamHubError("signal_closed")
    }

    private suspend fun connect(): RtpTransceiver {
        val url = signaling.socket(System.currentTimeMillis())
        val request = hub.signalSocket(url)
        if (closed) throw StreamHubError("closed")
        socket = hub.client.newWebSocket(request, listener)
        // The hub may have queued peer frames before we connected.
        if (events.receive() != Event.Opened || closed) throw StreamHubError("signal_closed")
        val config = PeerConnection.RTCConfiguration(streamRtcIce(ticket)).apply {
            sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
            bundlePolicy = PeerConnection.BundlePolicy.MAXBUNDLE
            rtcpMuxPolicy = PeerConnection.RtcpMuxPolicy.REQUIRE
            continualGatheringPolicy = PeerConnection.ContinualGatheringPolicy.GATHER_CONTINUALLY
        }
        val factory = adapter.value.factory
        val pc = factory.createPeerConnection(config, observer) ?: throw StreamHubError("rtc_failed")
        peer = pc
        input = openChannel(pc, "input")
        pointer = openChannel(pc, "pointer", ordered = false)
        openChannel(pc, "focus")
        val videoKind = MediaStreamTrack.MediaType.MEDIA_TYPE_VIDEO
        val recvOnly = RtpTransceiver.RtpTransceiverInit(RtpTransceiver.RtpTransceiverDirection.RECV_ONLY)
        val receiver = pc.addTransceiver(videoKind, recvOnly) ?: throw StreamHubError("rtc_video")
        val codecs = factory.getRtpReceiverCapabilities(videoKind).codecs
        if (codecs.isNotEmpty()) receiver.setCodecPreferences(codecs.sortedBy { it.name != "H264" })
        val offer = describe { pc.createOffer(it, MediaConstraints()) } ?: throw StreamHubError("rtc_offer")
        describe { pc.setLocalDescription(it, offer) }
        signal(withContext(Dispatchers.IO) { signaling.offer(offer.description, hub::sign) })
        return receiver
    }

    private suspend fun consume(receiver: RtpTransceiver) {
        val pc = peer ?: throw StreamHubError("closed")
        var verified = false
        var opened = false
        var reported = false
        val pending = mutableListOf<IceCandidate>()
        for (event in events) {
            if (closed) return
            when (event) {
                is Event.LocalCandidate -> {
                    val ice = event.ice
                    val candidate = JSONObject().put("candidate", ice.sdp).put("sdpMid", ice.sdpMid)
                        .put("sdpMLineIndex", ice.sdpMLineIndex)
                    signal(signaling.outbound(JSONObject().put("type", "candidate").put("candidate", candidate)))
                }
                is Event.Route -> if (!reported) {
                    val path = JSONObject().put("type", "path").put("relay", event.relay)
                    socket?.send(signaling.outbound(path))
                    reported = true
                }
                is Event.Text -> {
                    val body = signaling.receive(event.text) ?: continue
                    when (body.getString("type")) {
                        "answer" -> {
                            if (verified) continue
                            val answer = SessionDescription(SessionDescription.Type.ANSWER, body.getString("sdp"))
                            describe { pc.setRemoteDescription(it, answer) }
                            verified = true
                            pending.forEach { pc.addIceCandidate(it) }
                            pending.clear()
                        }
                        "candidate" -> {
                            val item = body.getJSONObject("candidate")
                            val ice = IceCandidate(item.opt("sdpMid") as? String, item.optInt("sdpMLineIndex", 0),
                                item.getString("candidate"))
                            if (verified) pc.addIceCandidate(ice)
                            else if (pending.size < 128) pending.add(ice)
                            else throw StreamHubError("rtc_overload")
                        }
                        "bye" -> throw StreamHubError("ended")
                        "transport" -> throw StreamHubError("unsupported_transport")
                    }
                }
                Event.InputOpen -> opened = true
                Event.LostSignaling -> if (!active.value) throw StreamHubError("signal_closed")
                Event.End -> throw StreamHubError("connection_closed")
                Event.Opened -> Unit
            }
            if (verified && opened && !active.value && !leaving) {
                val current = receiver.receiver.track() as? VideoTrack ?: throw StreamHubError("rtc_video")
                active.value = true
                track.value = current
            }
        }
    }

    suspend fun run(): Unit = withContext(Dispatchers.Main.immediate) {
        if (started || closed) throw StreamHubError("closed")
        started = true
        try {
            val receiver = withTimeout(30_000L) { connect() }
            coroutineScope {
                val deadline = launch {
                    delay(30_000L)
                    if (!active.value) throw StreamHubError("timeout")
                }
                try {
                    consume(receiver)
                } finally {
                    deadline.cancel()
                }
            }
        } catch (_: TimeoutCancellationException) {
            throw StreamHubError("timeout")
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (failure: StreamHubError) {
            throw failure
        } catch (_: LinkageError) {
            throw StreamHubError("rtc_unavailable")
        } catch (_: Exception) {
            // Never return SDP, TURN credentials, signed requests or ticket URLs.
            throw StreamHubError("rtc_failed")
        } finally {
            stop()
        }
    }

    /** Only a deliberate departure may end the approved hub session. A peer
     * failure is retryable with a new ticket for the same session ID. */
    fun disconnect() {
        leaving = true
        if (!stopped && active.value) send("""{"t":"bye"}""")
        active.value = false
    }

    private fun stop() {
        if (stopped) return
        stopped = true
        active.value = false
        track.value = null
        inputDrained.close()
        incoming.close()
        events.cancel()
        socket?.close(1000, null)
        socket = null
        peer?.close()
    }

    override fun close() {
        if (closed) return
        stop()
        closed = true
        channels.forEach { it.unregisterObserver(); it.dispose() }
        channels.clear()
        input = null
        pointer = null
        peer?.dispose()
        peer = null
        if (adapter.isInitialized()) adapter.value.close()
    }

    private suspend fun describe(start: (SdpObserver) -> Unit): SessionDescription? {
        val result = CompletableDeferred<SessionDescription?>()
        start(object : SdpObserver {
            override fun onCreateSuccess(value: SessionDescription) { result.complete(value) }
            override fun onSetSuccess() { result.complete(null) }
            override fun onCreateFailure(error: String) { result.completeExceptionally(StreamHubError("rtc_sdp")) }
            override fun onSetFailure(error: String) { result.completeExceptionally(StreamHubError("rtc_sdp")) }
        })
        return result.await().also { if (closed) throw StreamHubError("closed") }
    }
}

internal class RtcAdapter(context: Context) : AutoCloseable {
    companion object {
        private var initialized = false
        @Synchronized internal fun initialize(context: Context) {
            if (initialized) return
            val options = PeerConnectionFactory.InitializationOptions.builder(context)
                .setInjectableLogger({ _, _, _ -> }, Logging.Severity.LS_NONE)
                .createInitializationOptions()
            PeerConnectionFactory.initialize(options)
            initialized = true
        }
    }
    init { initialize(context) }
    val egl: EglBase = EglBase.create()
    val factory: PeerConnectionFactory = try {
        PeerConnectionFactory.builder().setVideoDecoderFactory(DefaultVideoDecoderFactory(egl.eglBaseContext))
            .createPeerConnectionFactory()
    } catch (e: Exception) {
        egl.release()
        throw e
    }

    override fun close() {
        factory.dispose()
        egl.release()
    }
}
