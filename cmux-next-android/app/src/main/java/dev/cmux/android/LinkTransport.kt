package dev.cmux.android

import android.content.Context
import android.content.SharedPreferences
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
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
import uniffi.cmux_mobile_link_ffi.LinkHandle
import uniffi.cmux_mobile_link_ffi.LinkReport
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
                MacLink(
                    connectCancellable(baseUrl, token, teamId, deviceId, macDeviceId, kind, options, null, dial),
                )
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

internal class MacLink(private val handle: LinkHandle) {
    private val closed = AtomicBoolean()
    val isClosed: Boolean get() = synchronized(closed) { closed.get() || handle.isClosed() }
    val hasChatLane: Boolean get() = synchronized(closed) { !closed.get() && handle.hasChatLane() }
    val path: String get() = synchronized(closed) { if (closed.get()) "NO_PATH" else handle.path().name }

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

    suspend fun openBrowser(argsJson: String, observer: BrowserObserver): BrowserStream =
        safeLinkCall { handle.openBrowser(argsJson, observer) }

    suspend fun openSurface(argsJson: String, observer: BrowserObserver): BrowserStream =
        safeLinkCall { handle.openSurface(argsJson, observer) }

    suspend fun close() {
        synchronized(closed) {
            if (!closed.compareAndSet(false, true)) return
            try {
                handle.disconnect()
            } finally {
                handle.close()
            }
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
