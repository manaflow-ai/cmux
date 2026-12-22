package dev.cmux.android

import java.io.IOException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject

internal const val MAC_RETRY_NOTICE =
    "Can't reach your Mac right now. Make sure it's awake and cmux is open, then try again."

/** Do not surface Mac error strings. They can contain arguments, paths or secrets. */
internal class LiveError(val code: String) : IOException(when (code) {
    "unpaired" -> "Pair with this Mac first."
    "offline" -> "This Mac is offline."
    "reply_timeout" -> MAC_RETRY_NOTICE
    "closed" -> "The connection to this Mac ended."
    "invalid_reply" -> "The Mac sent an unreadable response."
    else -> "The Mac couldn’t complete the request."
})

/** Mirrors the two envelopes served on the same daemon channel. Never mutate caller-owned params. */
internal object LiveRpc {
    fun command(id: String, method: String, params: JSONObject): JSONObject =
        JSONObject(params.toString()).put("cmd", method).put("id", id)

    fun resource(id: String, operation: String, params: JSONObject, key: String?): JSONObject {
        val fields = JSONObject(params.toString())
        if (!fields.has("machine")) fields.put("machine", "current")
        if (!fields.has("session")) fields.put("session", "current")
        return JSONObject().put("protocol", "cmux.protocol/2").put("type", "request")
            .put("id", id).put("operation", operation).put("params", fields)
            .apply { if (key != null) put("idempotency_key", key) }
    }

    fun info(
        device: String,
        name: String,
        workspaceCapabilities: List<String> = WorkspaceListCapabilities.forSettings(null, null),
    ) = JSONObject()
        .put("name", name).put("kind", "android").put("device_kind", "android")
        .put("device_name", name).put("device_id", device)
        .put("capabilities", JSONArray(listOf(
            "conversation-tabs-v1", "agent-session-tabs-v1", "page-tabs-v1",
        ) + workspaceCapabilities + listOf(
            "sidebar-doc-deltas-v1", "personal-deltas-v1",
        )))

    fun reply(line: JSONObject, field: String): JSONObject {
        if (line.opt("ok") != true) {
            val code = line.optJSONObject("error")?.text("code") ?: line.text("error_code")
                // Older hosts format the missing-terminal error as a message with a path.
                ?: (line.opt("error") as? String)?.takeIf { it.contains("terminal_not_found") }
                    ?.let { "terminal_not_found" }
            throw LiveError(code?.takeIf { it.matches(Regex("[a-z0-9_-]{1,64}")) } ?: "refused")
        }
        if (line.isNull(field)) return JSONObject()
        return line.optJSONObject(field) ?: throw LiveError("invalid_reply")
    }
}

/** A Mac restoring a large session reports progress every five seconds. Only actual host
 * progress extends setup, to the same 120-second stall bound plus margin used by iOS. */
internal class LiveStartup {
    @Volatile private var extendedUntil = Long.MIN_VALUE

    fun observe(event: JSONObject, now: Long) {
        if (event.text("event") == "mac-starting") extendedUntil = now + 135_000L
    }

    fun deadline(method: String?, initial: Long): Long = when (method) {
        "set-client-info", "identify" -> maxOf(initial, extendedUntil)
        else -> initial
    }

    fun ready() { extendedUntil = Long.MIN_VALUE }
}

/** One approved link channel. Events are never interpreted as replies, even when a ledger
 * event carries its own id. A timed out write is never automatically retried. */
internal class LiveDaemon(private val lines: LiveLines) {
    private val startup = LiveStartup()
    private fun now() = System.nanoTime() / 1_000_000L
    private val ids = AtomicLong()
    private val pending = ConcurrentHashMap<String, CompletableDeferred<JSONObject>>()
    /** Capabilities returned by identify on this daemon generation. */
    @Volatile var capabilities: Set<String> = emptySet()
        private set
    private val writing = Mutex()
    @Volatile private var ended = false

    suspend fun listen(event: (JSONObject) -> Unit) {
        try {
            while (true) {
                currentCoroutineContext().ensureActive()
                val line = lines.recv() ?: throw LiveError("closed")
                if (line.has("event")) {
                    startup.observe(line, now())
                    event(line)
                } else line.text("id")?.let { pending[it]?.complete(line) }
            }
        } finally {
            ended = true
            pending.values.forEach { it.completeExceptionally(LiveError("closed")) }
        }
    }

    suspend fun request(method: String, params: JSONObject = JSONObject()): JSONObject {
        val packet = LiveRpc.command("m${ids.incrementAndGet()}", method, params)
        val timeout = if (method == "list-workspaces") 180_000L else 15_000L
        val data = LiveRpc.reply(exchange(packet, timeout), "data")
        if (method == "identify") {
            capabilities = buildSet {
                data.optJSONArray("capabilities")?.let { values ->
                    for (i in 0 until values.length()) values.optString(i).takeIf { it.isNotBlank() }?.let(::add)
                }
            }
            startup.ready()
        }
        return data
    }

    /** A refusal may require the user to confirm folder trust. Keep its structured
     * result for the agent flow without passing raw daemon error text to the UI. */
    suspend fun agentStart(params: JSONObject): AppTabStartResult {
        val packet = LiveRpc.command("m${ids.incrementAndGet()}", "agent-session-start", params)
        return appTabStartResult(exchange(packet, 90_000L), params.text("cwd"))
    }

    suspend fun resource(operation: String, params: JSONObject = JSONObject(), idempotencyKey: String? = null): JSONObject {
        val packet = LiveRpc.resource("r${ids.incrementAndGet()}", operation, params, idempotencyKey)
        return LiveRpc.reply(exchange(packet, 15_000), "result")
    }

    private suspend fun exchange(packet: JSONObject, timeoutMs: Long): JSONObject {
        val id = packet.getString("id")
        val result = CompletableDeferred<JSONObject>()
        pending[id] = result
        try {
            val method = packet.text("cmd")
            val initial = now() + timeoutMs
            withTimeoutOrNull(timeoutMs) {
                writing.withLock {
                    if (ended) throw LiveError("closed")
                    lines.send(packet)
                    true
                }
            } ?: throw LiveError("reply_timeout")
            // A progress update can move the read deadline, never cause a second write.
            while (true) {
                val remaining = startup.deadline(method, initial) - now()
                if (remaining <= 0L) throw LiveError("reply_timeout")
                withTimeoutOrNull(remaining) { result.await() }?.let { return it }
            }
        } finally {
            pending.remove(id)
            result.cancel()
        }
    }
}
