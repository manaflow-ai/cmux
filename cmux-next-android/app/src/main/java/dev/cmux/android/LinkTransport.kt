package dev.cmux.android

import android.content.Context
import android.content.SharedPreferences
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.CopyOnWriteArraySet
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import uniffi.cmux_mobile_link_ffi.BrowserObserver
import uniffi.cmux_mobile_link_ffi.BrowserStream
import uniffi.cmux_mobile_link_ffi.ChannelHandle
import uniffi.cmux_mobile_link_ffi.ChannelMessage
import uniffi.cmux_mobile_link_ffi.CmuxMobileException
import uniffi.cmux_mobile_link_ffi.ConnectOptions
import uniffi.cmux_mobile_link_ffi.DialCancel
import uniffi.cmux_mobile_link_ffi.LinkEvent
import uniffi.cmux_mobile_link_ffi.LinkHandle
import uniffi.cmux_mobile_link_ffi.LinkObserver
import uniffi.cmux_mobile_link_ffi.LinkReport
import uniffi.cmux_mobile_link_ffi.BandwidthWindow
import uniffi.cmux_mobile_link_ffi.LinkProofWindow
import uniffi.cmux_mobile_link_ffi.RepairNotes
import uniffi.cmux_mobile_link_ffi.TailnetFailure
import uniffi.cmux_mobile_link_ffi.Transport
import uniffi.cmux_mobile_link_ffi.connectCancellable
import uniffi.cmux_mobile_link_ffi.setCellularPath
import uniffi.cmux_mobile_link_ffi.setKeepaliveAlignment
import uniffi.cmux_mobile_link_ffi.tailnetFailure

/** Android lifecycle and Kotlin resource ownership around the same link used by FFIMacLink. */
internal object LinkTransport {
    private var initialized = false
    private val activeNetwork = MutableStateFlow<Network?>(null)
    val network = activeNetwork.asStateFlow()
    private val warmState = Mutex()
    private const val ALIGN_KEEPALIVES = "alignKeepalives"
    private val settings = SharedPreferences.OnSharedPreferenceChangeListener { prefs, key ->
        if (key == ALIGN_KEEPALIVES || key == null) {
            setKeepaliveAlignment(prefs.getBoolean(ALIGN_KEEPALIVES, false))
        }
    }

    @JvmStatic
    private external fun initialize(context: Context)

    @Synchronized
    fun init(context: Context) {
        if (initialized) return
        val app = context.applicationContext
        System.loadLibrary("cmux_mobile_link_ffi")
        initialize(app)
        val prefs = app.getSharedPreferences("cmux", Context.MODE_PRIVATE)
        prefs.registerOnSharedPreferenceChangeListener(settings)
        setKeepaliveAlignment(prefs.getBoolean(ALIGN_KEEPALIVES, false))
        // Process-wide, just like Rust's shared link runtime. Never capture an Activity.
        val manager = checkNotNull(app.getSystemService(ConnectivityManager::class.java))
        activeNetwork.value = manager.activeNetwork
        manager.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
            override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
                setCellularPath(capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR))
                activeNetwork.value = network
            }

            override fun onLost(network: Network) {
                if (activeNetwork.compareAndSet(network, null)) setCellularPath(false)
            }
        })
        initialized = true
    }

    fun setBuildSpace(value: String?) = uniffi.cmux_mobile_link_ffi.setBuildSpace(value)

    suspend fun prepare(baseUrl: String, token: String, teamId: String, deviceId: String, networkChanged: Boolean) {
        warmState.withLock {
            currentCoroutineContext().ensureActive()
            // These Rust operations run on Tokio even if the Kotlin waiter is cancelled.
            // Wait for the result before letting sign-out clear the shared socket pool.
            withContext(NonCancellable) {
                if (networkChanged) {
                    uniffi.cmux_mobile_link_ffi.networkChanged(baseUrl, token, teamId, deviceId)
                } else {
                    uniffi.cmux_mobile_link_ffi.prewarm(baseUrl, token, teamId, deviceId)
                }
            }
        }
        currentCoroutineContext().ensureActive()
    }

    suspend fun resetWarmState() = withContext(NonCancellable) {
        warmState.withLock { uniffi.cmux_mobile_link_ffi.resetWarmState() }
    }

    suspend fun connect(
        baseUrl: String,
        token: String,
        teamId: String,
        deviceId: String,
        macDeviceId: String,
        transport: String = "wireguard",
        relayOnly: Boolean = false,
        blockUdp: Boolean = false,
        proxyOnly: Boolean = false,
        dropWireguard: Boolean = false,
        forceRelay: Boolean = false,
        noVideoLane: Boolean = false,
        noWebrtcMedia: Boolean = false,
        ultra: String = "auto",
    ): MacLink {
        val kind = when (transport) {
            "wireguard" -> Transport.WIRE_GUARD
            "webrtc" -> Transport.WEB_RTC
            "tailnet" -> Transport.TAILNET
            else -> throw IllegalArgumentException("Unknown transport")
        }
        val options = ConnectOptions(
            relayOnly, blockUdp, proxyOnly, dropWireguard, forceRelay, noVideoLane, noWebrtcMedia, ultra,
        )
        val dial = DialCancel()
        return try {
            safeLinkCall(tailnet = kind == Transport.TAILNET) {
                val observer = AndroidLinkObserver()
                val handle = connectCancellable(baseUrl, token, teamId, deviceId, macDeviceId, kind, options, observer, dial)
                MacLink(handle, observer)
            }
        } catch (cancelled: CancellationException) {
            // Dropping a UniFFI future alone does not cancel the Tokio dial.
            dial.cancel()
            throw cancelled
        } finally {
            dial.close()
        }
    }
}

/** Rust link events are delivered on a library thread. Keep a bounded hot stream so
 * connection surfaces can observe path, RTT, media and disconnect transitions without polling. */
internal class AndroidLinkObserver : LinkObserver {
    private val safeDisconnectReasons = setOf("closed", "timeout", "network", "cancelled", "unauthorized", "unpaired")
    val events = MutableSharedFlow<LinkEvent>(replay = 8, extraBufferCapacity = 8)
    override fun onEvent(event: LinkEvent) {
        // The Rust callback's reason can contain peer text. Keep only the fixed lifecycle word.
        val safe = if (event is LinkEvent.Disconnected) {
            LinkEvent.Disconnected(event.reason.takeIf(safeDisconnectReasons::contains) ?: "other")
        } else event
        events.tryEmit(safe)
    }
}

internal class MacLink(
    private val handle: LinkHandle,
    private val observer: AndroidLinkObserver,
) {
    val events = observer.events
    private val closed = AtomicBoolean()
    /** Prevent two callers from retiring the same diagnostics owners concurrently. */
    private val closeStarted = AtomicBoolean()
    private val diagnosticSessions = CopyOnWriteArraySet<LinkDiagnosticsSession>()
    val isClosed: Boolean get() = synchronized(closed) { closed.get() || handle.isClosed() }
    val hasChatLane: Boolean get() = synchronized(closed) { !closed.get() && handle.hasChatLane() }
    val path: String get() = synchronized(closed) { if (closed.get()) "NO_PATH" else handle.path().name }
    val peerScope: String get() = synchronized(closed) { if (closed.get()) "" else handle.peerScope() }

    fun report(): LinkReport? = synchronized(closed) { if (isClosed) null else handle.report() }

    suspend fun ping(): UInt = safeLinkCall { handle.ping() }

    suspend fun openChannel(service: String, argsJson: String = "{}", lane: String = "bulk"): MacChannel =
        safeLinkCall {
            MacChannel(
                when (lane) {
                    "input" -> handle.openInputChannel(service, argsJson)
                    "list" -> handle.openListChannel(service, argsJson)
                    "chat" -> handle.openChatChannel(service, argsJson)
                    "body" -> handle.openBodyChannel(service, argsJson)
                    "bulk" -> handle.openChannel(service, argsJson)
                    else -> throw IllegalArgumentException("Unknown lane")
                },
            )
        }

    /** One Rust split handle supplies the shared, on-screen chat and body lanes. */
    suspend fun openAcpmuxSplit(argsJson: String = "{}", secondOnMain: Boolean = true): AcpmuxSplitChannel =
        safeLinkCall {
            generatedAcpmuxSplitChannel(handle.openAcpmuxSplit(argsJson, secondOnMain), ownerStillCurrent = { true })
        }

    suspend fun openBrowser(argsJson: String, observer: BrowserObserver): BrowserStream =
        safeLinkCall { handle.openBrowser(argsJson, observer) }

    suspend fun openSurface(argsJson: String, observer: BrowserObserver): BrowserStream =
        safeLinkCall { handle.openSurface(argsJson, observer) }

    /** One diagnostics owner per link generation. Heartbeats and path events drive it. */
    fun startDiagnostics(
        scope: kotlinx.coroutines.CoroutineScope,
        timelineOn: () -> Boolean,
        onSample: (LinkDiagnosticsSample) -> Unit,
        onRepair: (LinkRepairSample) -> Unit = {},
    ): LinkDiagnosticsSession {
        var owner: LinkDiagnosticsSession? = null
        val session = LinkDiagnosticsSession(object : LinkDiagnosticsApi {
            override fun isClosed() = synchronized(closed) { closed.get() || handle.isClosed() }
            override fun peerScope() = synchronized(closed) { if (closed.get()) "" else handle.peerScope() }
            override fun receivedAgoMs() = synchronized(closed) { if (closed.get()) ULong.MAX_VALUE else handle.receivedAgoMs() }
            override fun trafficAgoMs() = synchronized(closed) { if (closed.get()) ULong.MAX_VALUE else handle.trafficAgoMs() }
            override fun bandwidthTick(): BandwidthWindow? = synchronized(closed) { if (closed.get()) null else handle.bandwidthTick() }
            override fun bandwidthFlush(): BandwidthWindow? = synchronized(closed) { if (closed.get()) null else handle.bandwidthFlush() }
            override fun bandwidthReset() = synchronized(closed) { if (!closed.get()) handle.bandwidthReset() }
            override fun takeProof(): LinkProofWindow = synchronized(closed) { handle.takeProof() }
            override fun repairNotes(): RepairNotes? = synchronized(closed) { if (closed.get()) null else handle.repairNotes() }
        }, scope, timelineOn, onSample, onRepair, events, onRetire = {
            owner?.let { diagnosticSessions.remove(it) }
        })
        owner = session
        val admitted = synchronized(closed) {
            if (closed.get() || closeStarted.get()) false else {
                diagnosticSessions += session
                true
            }
        }
        if (admitted) session.start() else session.retire(flush = false)
        return session
    }

    suspend fun close() {
        if (!closeStarted.compareAndSet(false, true)) return

        // Snapshot and detach owners before retiring them. Retirement performs reads through
        // this link's API, whose methods also synchronize on `closed`, so holding that monitor
        // while retiring would invert the API/session lock order. Keep `closed` false until all
        // final samples have been read, then close the Rust handle exactly once.
        val sessions = synchronized(closed) {
            if (closed.get()) return
            diagnosticSessions.toList().also { diagnosticSessions.clear() }
        }
        sessions.forEach { it.retire(flush = true) }

        val shouldClose = synchronized(closed) {
            if (closed.get()) false else {
                closed.set(true)
                true
            }
        }
        if (!shouldClose) return
        try {
            handle.disconnect()
        } finally {
            handle.close()
        }
    }
}

internal class MacChannel(private val handle: ChannelHandle) {
    private val closed = AtomicBoolean()

    suspend fun send(data: ByteArray) = safeLinkCall { handle.send(data) }

    suspend fun recv(): ByteArray? = safeLinkCall {
        when (val message = handle.recv()) {
            is ChannelMessage.Data -> message.bytes
            is ChannelMessage.Closed -> when (message.code) {
                "", "closed", "ok", "done", "eof", "normal" -> null
                else -> throw LinkFailure(message.code)
            }
        }
    }

    suspend fun close() {
        if (!closed.compareAndSet(false, true)) return
        try {
            withContext(NonCancellable) { safeLinkCall { handle.close("closed", "") } }
        } finally {
            handle.close()
        }
    }
}

/** Reasons and transport errors can contain raw peer responses. Only present known categories. */
internal class LinkFailure(code: String, val tailnet: TailnetFailure? = null) : IOException(
    when (code) {
        "unauthorized" -> "Sign in again to connect."
        "unpaired" -> "Pair with this Mac again."
        "network_blocked" -> "This network blocked the connection."
        "unknown_service" -> "Update cmux on the Mac to use this feature."
        "timeout" -> "The Mac took too long to reply."
        "closed" -> "The Mac disconnected."
        else -> when (tailnet) {
            TailnetFailure.PHONE_OFF -> "Connect this device to Tailscale and try again."
            TailnetFailure.MAC_OFF -> "Connect the Mac to Tailscale and try again."
            TailnetFailure.UNREACHABLE -> "The Mac is unreachable over Tailscale."
            TailnetFailure.NO_ANSWER -> "Check Tailscale on the Mac and try again."
            TailnetFailure.SERVICE_TOO_OLD -> "Update cmux on the Mac to connect over Tailscale."
            null -> "Couldn’t connect to the Mac."
        }
    },
) {
    val unauthorized = code == "unauthorized"
    val unpaired = code == "unpaired"
    val unknownService = code == "unknown_service"

    fun allowsFallback(optedIn: Boolean) = optedIn && tailnet != null && !unauthorized && !unpaired
    val cloudDesktopCode: String? = when (code) {
        "asleep", "forbidden", "no_surface_host", "unknown_service", "bad_request", "unavailable" -> code
        else -> null
    }
    val folderCode: String? = when (code) {
        "off", "not_granted", "privacy", "not_found", "unreadable", "not_a_folder", "unknown_service" -> code
        else -> null
    }
}

// Match FFIMacLink. Only the Rust classifier can identify a missing Tailscale
// path. Never retain raw peer text or reinterpret an arbitrary dial failure.
internal fun CmuxMobileException.linkFailure(tailnet: Boolean): LinkFailure {
    val code = when (this) {
        is CmuxMobileException.Refused -> this.code
        is CmuxMobileException.Timeout -> "timeout"
        is CmuxMobileException.Closed -> "closed"
        else -> "transport"
    }
    val problem = if (!tailnet) null else when (this) {
        is CmuxMobileException.Refused -> tailnetFailure(detail)
        is CmuxMobileException.Signaling -> tailnetFailure(detail)
        is CmuxMobileException.Transport -> tailnetFailure(detail)
        else -> null
    }
    return LinkFailure(code, problem)
}

private inline fun <T> safeLinkCall(tailnet: Boolean = false, block: () -> T): T = try {
    block()
} catch (failure: CmuxMobileException) {
    throw failure.linkFailure(tailnet)
}
