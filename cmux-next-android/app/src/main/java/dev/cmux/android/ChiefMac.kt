package dev.cmux.android

import androidx.compose.runtime.snapshotFlow
import java.io.IOException
import java.util.UUID
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.collectLatest
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.chiefHoldLimitMs

internal class ChiefRefusal : Exception()

/** Keep the main subscription for as long as the Mac is connected. While
 * the thread is visible, hand interactive requests to its higher-ranked lane.
 * A single consumer orders both streams, including gap timeout events. */
internal class ChiefMac {
    private var daemon: LiveDaemon? = null
    private var shown: LiveDaemon? = null
    private var scheduleCheck: (() -> Unit)? = null

    private sealed interface Arrival {
        data class Line(val body: JSONObject, val visibleLane: Boolean) : Arrival
        data object HeldCheck : Arrival
    }

    fun checkHeldLater() { scheduleCheck?.invoke() }

    suspend fun run(
        live: LiveSession, mac: String,
        ready: suspend () -> Unit, event: suspend (JSONObject) -> Unit,
        visible: (() -> Boolean)? = null,
        onShown: suspend (JSONObject) -> Unit = event,
        onHeldCheck: suspend () -> Unit = {},
    ) = coroutineScope {
        // A directory has no extra subscription. A conversation keeps paging
        // on the main stream, like ChiefDaemonBackend's call/say split.
        val connection = live.channel("chief", lane = if (visible == null) "chat" else "bulk", macId = mac)
        val current = LiveDaemon(LiveLines(connection))
        daemon = current
        val changes = Channel<Arrival>(capacity = 256)
        val receiver = launch(Dispatchers.Default) {
            current.listen { line ->
                if (!changes.trySend(Arrival.Line(line, false)).isSuccess) throw IOException("Chief must resync")
            }
        }
        var check: Job? = null
        scheduleCheck = {
            check?.cancel()
            check = launch {
                delay(chiefHoldLimitMs().toLong() + 50L)
                changes.send(Arrival.HeldCheck)
            }
        }
        var observer: Job? = null
        try {
            ready()
            if (visible != null) observer = launch {
                snapshotFlow(visible).collectLatest { active ->
                    if (!active) return@collectLatest
                    try {
                        if (!live.link(mac).hasChatLane) return@collectLatest
                        listenShown(live, mac, changes)
                    } catch (cancel: CancellationException) {
                        throw cancel
                    } catch (_: Exception) {
                        // The main subscription remains authoritative when a
                        // particular peer cannot open or sustain its chat lane.
                    }
                }
            }
            for (arrival in changes) when (arrival) {
                Arrival.HeldCheck -> onHeldCheck()
                is Arrival.Line -> if (arrival.visibleLane) onShown(arrival.body) else event(arrival.body)
            }
        } finally {
            daemon = null
            shown = null
            scheduleCheck = null
            check?.cancel()
            observer?.cancel()
            receiver.cancel()
            changes.close()
            withContext(NonCancellable) { runCatching { connection.close() } }
        }
    }

    private suspend fun listenShown(live: LiveSession, mac: String, changes: Channel<Arrival>) = coroutineScope {
        val connection = live.channel("chief", lane = "chat", macId = mac)
        val current = LiveDaemon(LiveLines(connection))
        val receiver = launch(Dispatchers.Default) {
            current.listen { line ->
                // Non-revisioned status is read once, from the main stream.
                if (line.text("event") == "conversation-changed" &&
                    !changes.trySend(Arrival.Line(line, true)).isSuccess) throw IOException("Chief chat lane ended")
            }
        }
        try {
            current.request("subscribe")
            currentCoroutineContext().ensureActive()
            shown = current
            receiver.join()
        } finally {
            if (shown === current) shown = null
            receiver.cancel()
            withContext(NonCancellable) { runCatching { connection.close() } }
        }
    }

    private suspend fun invoke(interactive: Boolean = false, request: suspend (LiveDaemon) -> JSONObject): JSONObject {
        try {
            val target = if (interactive) shown ?: daemon else daemon
            return request(target ?: throw IOException())
        } catch (error: LiveError) {
            if (error.code in setOf("closed", "offline", "reply_timeout", "write_timeout")) throw error
            throw ChiefRefusal()
        }
    }

    suspend fun request(method: String, params: JSONObject = JSONObject()) =
        invoke(method == "conversation-op" || method == "conversation-typing") { it.request(method, params) }

    suspend fun control(method: String, params: JSONObject = JSONObject(), changes: Boolean = false) =
        invoke {
            val result = it.resource(method, params, if (changes) UUID.randomUUID().toString() else null)
            if (changes) result.getJSONObject("value") else result
        }
}
