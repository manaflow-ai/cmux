package dev.cmux.android

import android.content.Context
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.Headers
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.keepaliveBeatDelayMs

/** Signaling replaces an older socket for a device. The roster and Rust's
 * dialer must never use the same device ID, including after an app upgrade. */
internal data class IdentityPhoneIds(val link: String, val presence: String) {
    companion object {
        fun restore(stored: JSONObject?): IdentityPhoneIds {
            val link = stored?.text("link") ?: UUID.randomUUID().toString()
            val presence = stored?.text("presence")?.takeUnless { it.equals(link, true) }
                ?: UUID.randomUUID().toString()
            return IdentityPhoneIds(link, presence)
        }
    }
}

/** A single owner across activity recreation. Each socket owns its callback queue.
 * Stale callbacks can only enqueue to a closed queue, never to a replacement. */
internal object IdentityPresence {
    private var owner: Job? = null
    private val starts = MutableSharedFlow<Unit>(extraBufferCapacity = 1)

    @Synchronized fun attach(job: Job) {
        job.ensureActive()
        owner?.cancel()
        owner = job
    }

    @Synchronized fun stop() {
        owner?.cancel()
        owner = null
    }

    @Synchronized fun detach(job: Job) {
        if (owner === job) owner = null
    }

    // No replay: a dial wakes a pending retry only, never an open/opening socket.
    fun dialing() { starts.tryEmit(Unit) }
    suspend fun retryAfter(delayMs: Long) { withTimeoutOrNull(delayMs) { starts.first() } }

    fun backoff(failures: Int): Long = when (failures) {
        1 -> 2_000L
        2 -> 4_000L
        3 -> 8_000L
        else -> 20_000L
    }
}

/** A hello deadline remains active even when pings succeed. Only a pong
 * schedules a new ping. All deadlines use monotonic milliseconds. */
internal class IdentityPresenceWatch(start: Long) {
    private var helloBy = start + 10_000L
    private var pingAt = Long.MAX_VALUE
    private var pongBy = Long.MAX_VALUE

    val ready get() = helloBy == Long.MAX_VALUE
    fun opened(now: Long) { pingAt = now }
    fun hello() { helloBy = Long.MAX_VALUE }
    fun expired(now: Long) = now >= minOf(helloBy, pongBy)
    fun waitMs(now: Long) = (minOf(helloBy, pingAt, pongBy) - now).coerceAtLeast(1L)

    fun pingDue(now: Long): Boolean {
        if (now < pingAt || expired(now)) return false
        pingAt = Long.MAX_VALUE
        pongBy = now + 5_000L
        return true
    }

    fun pong(now: Long, alignedDelay: Long? = null) {
        if (pongBy == Long.MAX_VALUE || expired(now)) return
        pongBy = Long.MAX_VALUE
        pingAt = now + (alignedDelay?.coerceIn(1L, 10_000L) ?: 15_000L)
    }
}

private const val SUBPROTOCOL_HEADER = "Sec-WebSocket-Protocol"
private val presenceProtocols = listOf("cmux-mobile.v1")

// Presence requires a negotiated subprotocol. RFC 6455 §4.2.2 permits only one offered token.
// A last-value lookup would silently accept a second, conflicting header.
internal fun acceptsPresenceHandshake(headers: Headers): Boolean {
    val selected = headers.values(SUBPROTOCOL_HEADER).singleOrNull() ?: return false
    return selected in presenceProtocols
}

private const val MAX_FRAME = 1_048_576
private val client by lazy {
    OkHttpClient.Builder()
        .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
        .connectTimeout(10, TimeUnit.SECONDS).build()
}

internal fun presenceRequest(team: String, device: String, access: String, space: String?): Request {
    require(Regex("[a-zA-Z0-9_-]{1,128}").matches(team))
    require(UUID.fromString(device).toString() == device)
    // OkHttp upgrades this HTTPS request to WSS. Credentials stay out of the URL.
    return Request.Builder().url(IdentityServer.MOBILE.base + "/v1/teams/$team/signal?deviceId=$device")
        .header("Authorization", "Bearer $access")
        .header(SUBPROTOCOL_HEADER, presenceProtocols.joinToString(", "))
        .apply { space?.let { header("X-Cmux-Build-Space", it) } }.build()
}

private sealed interface PresenceEvent {
    data object Open : PresenceEvent
    data object Unauthorized : PresenceEvent
    class Frame(val value: String) : PresenceEvent
}

private class PresenceSocket : WebSocketListener() {
    val events = Channel<PresenceEvent>(32)

    private fun send(event: PresenceEvent) {
        // A dropped delta leaves the roster stale. Reconnect for a fresh snapshot.
        if (events.trySend(event).isFailure) events.close()
    }

    override fun onOpen(webSocket: WebSocket, response: Response) {
        if (acceptsPresenceHandshake(response.headers)) send(PresenceEvent.Open)
        else events.close()
    }

    override fun onMessage(webSocket: WebSocket, text: String) {
        if (text.length <= MAX_FRAME) send(PresenceEvent.Frame(text)) else events.close()
    }

    override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
        if (bytes.size > MAX_FRAME) events.close()
        else runCatching { bytes.toByteArray().decodeToString(throwOnInvalidSequence = true) }
            .getOrNull()?.let { onMessage(webSocket, it) }
    }

    override fun onClosing(webSocket: WebSocket, code: Int, reason: String) { events.close() }
    override fun onClosed(webSocket: WebSocket, code: Int, reason: String) { events.close() }
    override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
        if (response?.code == 401) send(PresenceEvent.Unauthorized)
        events.close()
    }
}

private fun elapsed() = System.nanoTime() / 1_000_000L

private suspend fun IdentityService.listenPresence(
    account: JSONObject, team: String, device: String, onUpdate: (IdentityPresenceUpdate) -> Unit,
): Boolean {
    val request = presenceRequest(team, device, account.getString("access"), IdentityHttp.buildSpace)
    val settings = app.getSharedPreferences("cmux", Context.MODE_PRIVATE)
    val listener = PresenceSocket()
    val watch = IdentityPresenceWatch(elapsed())
    currentCoroutineContext().ensureActive()
    val socket = client.newWebSocket(request, listener)
    try {
        while (true) {
            currentCoroutineContext().ensureActive()
            val now = elapsed()
            if (watch.expired(now)) return false
            // The signaling hub auto-responds to literal "ping" with "pong".
            // OkHttp's periodic control ping cannot express the iOS 5s deadline.
            if (watch.pingDue(now) && !socket.send("ping")) return false
            val event = withTimeoutOrNull(watch.waitMs(now)) { listener.events.receiveCatching() } ?: continue
            currentCoroutineContext().ensureActive()
            when (val next = event.getOrNull() ?: return false) {
                PresenceEvent.Open -> watch.opened(elapsed())
                PresenceEvent.Unauthorized -> return true
                is PresenceEvent.Frame -> {
                    if (next.value == "pong") {
                        val delay = if (settings.getBoolean("alignKeepalives", false)) keepaliveBeatDelayMs(10_000uL).toLong() else null
                        watch.pong(elapsed(), delay)
                        continue
                    }
                    val update = IdentityPresenceWire.parse(next.value, team, account.getString("id"), device) ?: continue
                    if (watch.expired(elapsed())) return false
                    if (update.snapshot) watch.hello()
                    if (watch.ready) onUpdate(update)
                }
            }
        }
    } finally {
        listener.events.cancel()
        socket.cancel()
    }
}

/** LiveSession owns this call with collectLatest over foreground, team and network.
 * Each reconnect uses a fresh credential. A slow fallback read never delays a retry. */
internal suspend fun IdentityService.followPresence(
    teamId: String, onUpdate: (IdentityPresenceUpdate) -> Unit,
): Unit = withContext(Dispatchers.IO) {
    if (!Regex("[a-zA-Z0-9_-]{1,128}").matches(teamId)) return@withContext
    coroutineScope {
        val job = currentCoroutineContext()[Job]!!
        IdentityPresence.attach(job)
        var poll: Job? = null
        var failures = 0
        var registered: String? = null
        var expected: String? = null
        try {
            while (isActive) {
                try {
                    val account = session()
                    val id = account.getString("sessionId")
                    if (expected != null && expected != id) break
                    expected = id
                    val device = phoneIds(account).presence
                    if (registered != device) {
                        registerPhone(account, teamId, device, presence = true)
                        registered = device
                    }
                    val unauthorized = listenPresence(account, teamId, device) { update ->
                        if (update.snapshot) {
                            failures = 0
                            poll?.cancel()
                        }
                        job.ensureActive()
                        onUpdate(update)
                    }
                    if (unauthorized) refreshed(account)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: IdentityError) {
                    if (e.issue == IdentityIssue.SIGNED_OUT) break
                } catch (_: Exception) {
                    // The peer and provider may include private data in their exceptions.
                }
                job.ensureActive()
                poll?.cancel()
                poll = launch {
                    try {
                        val account = session()
                        if (account.text("sessionId") != expected) return@launch
                        val macs = request(account, IdentityServer.MOBILE, "/v1/teams/$teamId/macs", timeout = 5_000)
                            .value("Couldn’t load your Macs.").getJSONArray("macs")
                        val update = IdentityPresenceWire.snapshot(macs, teamId, account.getString("id")) ?: return@launch
                        currentCoroutineContext().ensureActive()
                        onUpdate(update)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        // A later snapshot replaces the list. Keep the last good data meanwhile.
                    }
                }
                IdentityPresence.retryAfter(IdentityPresence.backoff(++failures))
                poll?.cancel()
            }
        } finally {
            poll?.cancel()
            IdentityPresence.detach(job)
        }
    }
}
