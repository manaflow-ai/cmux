package dev.cmux.android

import android.os.SystemClock
import com.sun.jna.Library
import com.sun.jna.Native
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject

/** cmux_screen_kit.h. Rust's C bool is a byte. */
@Suppress("FunctionName")
internal interface StreamReconnectABI : Library {
    fun cmux_screen_reconnect_gives_up(attempts: Long, limit: Long, elapsed: Double): Byte
    fun cmux_screen_reconnect_attempt_timeout(elapsed: Double): Double
    fun cmux_screen_reconnect_backoff_delay(attempt: Long): Double
}

private val reconnect by lazy { Native.load("cmux_mobile_link_ffi", StreamReconnectABI::class.java) }

internal data class StreamHubMac(
    val id: String,
    val name: String,
    val online: Boolean,
    val shared: Boolean = false,
    val access: String = "ask",
)

internal fun streamViewerAccess(data: JSONObject, viewer: String): String {
    val rows = data.optJSONArray("permissions") ?: return "ask"
    for (index in 0 until rows.length()) {
        val row = rows.optJSONObject(index) ?: continue
        if (row.optString("viewerId") == viewer) {
            return row.optString("scope").takeIf { it in listOf("none", "view", "ask", "full") } ?: "ask"
        }
    }
    return "ask"
}

/**
 * One viewer request. The socket can receive the ticket or the revocation before
 * the HTTP answer. Only the id returned by our own POST can select a ticket.
 */
internal class StreamHubRequest(val host: StreamHubMac, val viewOnly: Boolean) {
    var id: String? = null
        private set
    private var allowControl = !viewOnly
    private val early = mutableMapOf<String, JSONObject>()

    fun bind(session: JSONObject): JSONObject? {
        val sid = session.optString("id")
        require(sid.matches(Regex("[A-Za-z0-9_-]{1,128}")))
        id = sid
        if (session.optString("scope") == "view") allowControl = false
        return early[sid].also { early.clear() }
    }

    fun matches(message: JSONObject): Boolean {
        val sid = message.optString("sessionId")
        if (sid.isBlank()) return false
        val terminal = when (message.optString("type")) {
            "session.ticket" -> {
                if (message.optString("role") != "viewer" ||
                    message.optJSONObject("peer")?.optString("id") != host.id ||
                    message.optBoolean("pushed") ||
                    message.optString("scope") !in listOf("view", "full") ||
                    (!allowControl && message.optString("scope") == "full")) return false
                false
            }
            "session.denied", "session.ended", "session.revoked" -> true
            else -> return false
        }
        if (id != null) {
            if (id != sid) return false
            // Once a host has granted view-only, a reattachment cannot broaden access.
            if (!terminal && message.optString("scope") == "view") allowControl = false
            return true
        }
        // A revocation always wins, including when delivered before its ticket.
        if (early.size < 16 || early.containsKey(sid)) {
            if (terminal || !early.containsKey(sid)) early[sid] = message
        }
        return false
    }
}

private fun sessionFailure(code: String?) = when (code) {
    "unsupported_viewer" -> "This server doesn’t support Android screen sharing yet."
    "identity" -> "Couldn’t access this device’s secure keys."
    "sign_in", "unauthorized", "device_removed", "signed_out" -> "Sign in again to use Screen Sharing."
    "permission_none", "permission_revoked" -> "This Mac hasn’t granted access to this phone."
    "not_shared", "sharing_off" -> "Turn on Screen Sharing in cmux on this Mac."
    "host_offline" -> "This Mac is offline."
    "host_stopped" -> "Screen Sharing stopped on the Mac."
    "scope_exceeds_permission" -> "Try connecting with View Only."
    "denied" -> "This Mac declined the request."
    "expired" -> "The request expired. Try again."
    "replaced" -> "Screen Sharing opened in another session."
    "session_not_active", "ended" -> "The screen sharing session ended."
    else -> "Couldn’t connect to Screen Sharing. Check your connection and try again."
}

/** Owned by the viewer's main-thread composition scope. Never persist tickets or server errors. */
internal class StreamHubSession(identity: IdentityService, private val scope: CoroutineScope) {
    val hub = StreamHubIdentity(identity)
    private val hosts = MutableStateFlow<List<StreamHubMac>>(emptyList())
    private val phase = MutableStateFlow("loading")
    private val failure = MutableStateFlow<String?>(null)
    private val approved = MutableStateFlow<JSONObject?>(null)
    val macs: StateFlow<List<StreamHubMac>> get() = hosts
    val status: StateFlow<String> get() = phase
    val error: StateFlow<String?> get() = failure
    val ticket: StateFlow<JSONObject?> get() = approved
    private var socket: WebSocket? = null
    private var online = false
    private var missedPongs = 0
    private var closed = false
    private var attempt: StreamHubRequest? = null
    private var discovery: Job? = null
    private var heartbeat: Job? = null
    private var deadline: Job? = null
    private var connect: Job? = null
    private var epoch = 0
    private var retryCount = 0L
    private var retryStart: Long? = null
    private var previousTicket: String? = null

    fun refresh() {
        if (closed || attempt != null) return
        failure.value = null
        phase.value = "loading"
        if (online) {
            listMacs()
            return
        }
        if (connect?.isActive == true || socket != null) return
        val generation = ++epoch
        connect = scope.launch {
            try {
                hub.register()
                val request = hub.userSocket()
                if (generation != epoch || closed) return@launch
                socket = hub.client.newWebSocket(request, listener)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (generation == epoch && !closed) fail((e as? StreamHubError)?.code)
            }
        }
    }

    private fun listMacs() {
        discovery?.cancel()
        val generation = epoch
        discovery = scope.launch {
            try {
                val devices = hub.macs().mapNotNull { device ->
                    val id = device.optString("id").takeIf { it.isNotBlank() } ?: return@mapNotNull null
                    StreamHubMac(id, device.optString("name").ifBlank { "Mac" }, device.optBoolean("online"),
                        device.optBoolean("macScreenShared"))
                }
                if (closed || generation != epoch) return@launch
                hosts.value = devices
                if (attempt == null && phase.value == "loading") phase.value = "ready"
                // A missing access row has the same conservative UI default as iOS.
                // The server enforces permissions on every request and reattach.
                for (host in devices.filter { it.online && it.shared }) {
                    val encoded = java.net.URLEncoder.encode(host.id, "UTF-8").replace("+", "%20")
                    val access = try {
                        streamViewerAccess(hub.call("GET", "/v1/permissions?host=$encoded"), hub.deviceId)
                    } catch (e: StreamHubError) {
                        if (e.code == "sign_in") throw e
                        continue
                    }
                    if (closed || generation != epoch) return@launch
                    hosts.value = hosts.value.map { if (it.id == host.id) it.copy(access = access) else it }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (attempt == null && generation == epoch && !closed) fail((e as? StreamHubError)?.code)
            }
        }
    }

    fun request(mac: StreamHubMac, viewOnly: Boolean) {
        if (closed || attempt != null) return
        if (!online) return fail("network")
        val selected = hosts.value.find { it.id == mac.id && it.online } ?: return fail("host_offline")
        if (!selected.shared) return fail("not_shared")
        if (selected.access == "none") return fail("permission_none")
        failure.value = null
        phase.value = "requesting"
        val pending = StreamHubRequest(selected, viewOnly)
        attempt = pending
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            // Once the POST is sent, read its answer even when the person
            // leaves. Only that answer identifies the orphan session to end.
            withContext(NonCancellable) {
                try {
                    val body = JSONObject().put("hostId", mac.id).put("scope", if (viewOnly) "view" else "full")
                    val session = hub.call("POST", "/v1/sessions", body).getJSONObject("session")
                    val early = pending.bind(session)
                    val sid = requireNotNull(pending.id)
                    if (attempt !== pending || closed) {
                        end(sid)
                        return@withContext
                    }
                    when (session.optString("state")) {
                        "pending" -> phase.value = "waiting"
                        "approved", "live" -> phase.value = "approved"
                        else -> return@withContext fail("ended")
                    }
                    if (early != null) pushed(early)
                    if (attempt === pending && approved.value == null) {
                        val waiting = phase.value == "waiting"
                        waitForTicket(pending, sid, if (waiting) 305_000L else 8_000L)
                    }
                } catch (e: Exception) {
                    if (attempt === pending) fail((e as? StreamHubError)?.code)
                }
            }
        }
    }

    fun connected(ticket: JSONObject) {
        if (approved.value === ticket) {
            retryCount = 0L
            retryStart = null
        }
    }

    /** Refresh a lost media connection without creating a second approval request. */
    fun reattach(ticket: JSONObject): Boolean {
        if (approved.value !== ticket || closed || !online) return false
        val pending = attempt ?: return false
        val sid = pending.id ?: return false
        previousTicket = ticket.optString("ticket")
        approved.value = null
        phase.value = "reconnecting"
        retry(pending, sid)
        return true
    }

    private fun elapsed(): Double =
        retryStart?.let { (SystemClock.elapsedRealtime() - it) / 1000.0 } ?: 0.0

    private fun retry(pending: StreamHubRequest, sid: String) {
        if (retryStart == null) retryStart = SystemClock.elapsedRealtime()
        // ScreenSession.swift's default limit. The shared core also bounds wall time.
        if (reconnect.cmux_screen_reconnect_gives_up(retryCount, 5L, elapsed()).toInt() != 0) {
            return fail("network")
        }
        phase.value = "reconnecting"
        val delay = reconnect.cmux_screen_reconnect_backoff_delay(++retryCount)
        waitForTicket(pending, sid, (delay * 1_000).toLong())
    }

    private fun waitForTicket(pending: StreamHubRequest, sid: String, wait: Long) {
        deadline?.cancel()
        deadline = scope.launch {
            delay(wait)
            if (attempt !== pending || approved.value != null) return@launch
            if (phase.value == "waiting") return@launch fail("expired")
            try {
                val timeout = reconnect.cmux_screen_reconnect_attempt_timeout(elapsed())
                val reply = withTimeoutOrNull((timeout * 1_000).toLong()) {
                    hub.call("POST", "/v1/sessions/$sid/reattach", JSONObject())
                } ?: throw StreamHubError("network")
                if (attempt !== pending || approved.value != null) return@launch
                pushed(reply.getJSONObject("ticket").put("type", "session.ticket"))
                if (attempt === pending && approved.value == null) fail("invalid_response")
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (attempt === pending && approved.value == null) {
                    val code = (e as? StreamHubError)?.code
                    if (code == "network") retry(pending, sid) else fail(code)
                }
            }
        }
    }

    private fun pushed(event: JSONObject) {
        val pending = attempt ?: return
        if (!pending.matches(event)) {
            if (pending.id != null && event.optString("sessionId") == pending.id &&
                event.optString("type") == "session.ticket") fail("invalid_response")
            return
        }
        when (event.optString("type")) {
            "session.ticket" -> {
                if (approved.value != null || event.optString("ticket") == previousTicket) return
                deadline?.cancel()
                phase.value = "approved"
                approved.value = event
            }
            "session.denied" -> fail("denied")
            else -> fail(event.optString("reason", "ended"))
        }
    }

    private fun end(sid: String) {
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            withContext(NonCancellable) {
                runCatching {
                    hub.call("POST", "/v1/sessions/$sid/end", JSONObject().put("reason", "viewer_disconnected"))
                }
            }
        }
    }

    fun cancel() {
        deadline?.cancel()
        retryCount = 0L
        retryStart = null
        previousTicket = null
        approved.value = null
        val sid = attempt?.id
        attempt = null
        if (sid != null) end(sid)
        phase.value = if (online) "ready" else "failed"
        failure.value = if (online) null else sessionFailure("network")
    }

    private fun fail(code: String?) {
        cancel()
        failure.value = sessionFailure(code)
        phase.value = "failed"
    }

    private fun disconnect() {
        ++epoch
        online = false
        heartbeat?.cancel()
        discovery?.cancel()
        connect?.cancel()
        val old = socket
        socket = null
        old?.close(1000, null)
    }

    fun close() {
        if (closed) return
        closed = true
        cancel()
        disconnect()
    }

    private val listener = object : WebSocketListener() {
        override fun onOpen(webSocket: WebSocket, response: Response) {
            scope.launch {
                if (webSocket !== socket || closed) return@launch
                online = true
                missedPongs = 0
                listMacs()
                heartbeat = scope.launch {
                    while (webSocket === socket && !closed) {
                        delay(30_000)
                        if (++missedPongs > 2 || !webSocket.send("{\"type\":\"ping\"}")) {
                            lost(webSocket, null)
                            break
                        }
                    }
                }
            }
        }

        override fun onMessage(webSocket: WebSocket, text: String) {
            if (text.length > 256 * 1024) return
            scope.launch {
                if (webSocket !== socket || closed) return@launch
                val event = runCatching { JSONObject(text) }.getOrNull() ?: return@launch
                when (event.optString("type")) {
                    "pong" -> missedPongs = 0
                    "devices.changed", "permissions.changed" -> listMacs()
                    else -> pushed(event)
                }
            }
        }

        override fun onClosing(webSocket: WebSocket, code: Int, reason: String) = lost(webSocket, code)
        override fun onClosed(webSocket: WebSocket, code: Int, reason: String) = lost(webSocket, code)
        override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) = lost(webSocket, null)

        private fun lost(webSocket: WebSocket, code: Int?) {
            scope.launch {
                if (webSocket !== socket || closed) return@launch
                disconnect()
                fail(when (code) {
                    4000 -> "replaced"
                    4001, 4003 -> "sign_in"
                    else -> "network"
                })
            }
        }
    }
}
