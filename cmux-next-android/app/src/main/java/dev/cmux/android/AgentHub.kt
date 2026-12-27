package dev.cmux.android

import java.io.IOException
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.cancel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONException
import org.json.JSONObject

/** A bounded view of notifications for one long-lived transcript/list reader. */
internal class AgentViewState(val queue: Channel<JSONObject>) {
    @Volatile var sessionFilter: String? = null

    fun accepts(packet: JSONObject): Boolean {
        val session = sessionFilter ?: return true
        val id = packet.optJSONObject("params")?.text("sessionId")
        return when (packet.optString("method")) {
            "_acpmux/event" -> id == session
            // Loss of the chat lane is reported once for the entire link.
            "_acpmux/lagged" -> id == null || id == session
            // Harness availability is a link-wide catalog change. Directory and handoff
            // pickers refresh it even while a filtered transcript view is open.
            "_acpmux/harnesses_changed" -> true
            else -> false
        }
    }
}

internal class AgentNotificationView internal constructor(
    private val state: AgentViewState,
    private val onClose: () -> Unit,
) : AutoCloseable {
    internal fun filterSession(sessionId: String?) { state.sessionFilter = sessionId }

    suspend fun receive(): JSONObject {
        val result = state.queue.receiveCatching()
        result.exceptionOrNull()?.let { throw it }
        return result.getOrNull() ?: throw IOException("Agent connection closed.")
    }

    override fun close() {
        state.queue.cancel()
        onClose()
    }
}

private class AgentNotificationOverflow : IOException("Chat needs to reconnect.")
private class AgentHubClosed : IOException("Agent connection closed.")

/**
 * One authenticated acpmux channel per Mac.  The Rust split handle owns the
 * shared/chat/body connections.  This hub owns the one reader pump and routes
 * every reply by JSON-RPC id, which keeps concurrent Android requests from
 * stealing each other's packets.
 *
 * The owner predicate is evaluated immediately before every wire operation. It
 * is supplied by LiveSession and rejects a stale team, Mac, account or link.
 */
internal class AgentHub(
    private val channel: AcpmuxSplitChannel,
    private val ownerStillCurrent: () -> Boolean,
) {
    private data class Pending(
        val method: String,
        val reply: CompletableDeferred<JSONObject>,
    )

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val closed = AtomicBoolean(false)
    private val nextId = AtomicInteger(0)
    private val pending = ConcurrentHashMap<Int, Pending>()
    private val views = ConcurrentHashMap<UUID, AgentViewState>()
    private val sendOrder = Mutex()
    private val stateOrder = Mutex()
    private val initOrder = Mutex()
    private val deltas = AcpmuxDeltas()
    private val rowResyncs = ConcurrentHashMap.newKeySet<String>()
    private var initialized = false
    private var openSessions: Set<String> = emptySet()
    private val sessionReaders = mutableMapOf<String, Int>()

    @Volatile var personInstance: String? = null
        private set
    @Volatile var capabilities: Set<String> = emptySet()
        private set

    private val finished = CompletableDeferred<Unit>()
    private val pump: Job = scope.launch { pump() }

    val id: UInt get() = channel.id
    val isClosed: Boolean get() = closed.get()
    val hasSecondConnection: Boolean get() = channel.hasSecondConnection
    val secondOnChatLane: Boolean get() = channel.secondOnChatLane
    val hasBodyConnection: Boolean get() = channel.hasBodyConnection
    val bodyOnBodyLane: Boolean get() = channel.bodyOnBodyLane

    suspend fun initialize() = initOrder.withLock {
        if (initialized) return@withLock
        val response = requestInternal(
            "initialize",
            JSONObject().put("protocolVersion", 1)
                .put("clientInfo", JSONObject().put("name", "cmux-android").put("version", "1"))
                .put("clientCapabilities", JSONObject())
                .put("_meta", JSONObject().put("acpmux", AcpmuxDeltas.initializeMeta)),
        )
        val metadata = response.optJSONObject("_meta")?.optJSONObject("acpmux")
        personInstance = metadata?.text("personInstance")
        val advertised = metadata?.optJSONArray("capabilities")
        capabilities = if (advertised == null) emptySet() else
            (0 until advertised.length()).mapNotNull { advertised.opt(it) as? String }.toSet()
        initialized = true
    }

    fun view(): AgentNotificationView {
        if (closed.get()) throw AgentHubClosed()
        val token = UUID.randomUUID()
        val state = AgentViewState(Channel(
            capacity = 256,
            onBufferOverflow = BufferOverflow.SUSPEND,
        ))
        views[token] = state
        if (closed.get()) {
            views.remove(token, state)
            throw AgentHubClosed()
        }
        return AgentNotificationView(state) {
            views.remove(token, state)
            state.queue.cancel()
        }
    }

    suspend fun request(method: String, params: JSONObject): JSONObject {
        initialize()
        return requestInternal(method, params)
    }

    private suspend fun requestInternal(method: String, params: JSONObject): JSONObject {
        checkOwner()
        val timeout = when (method) {
            "session/prompt" -> 24L * 60 * 60 * 1000
            "session/new" -> 90_000L
            "session/fork", "acp.session.fork" -> 60_000L
            else -> 30_000L
        }
        val id = nextId.updateAndGet { current -> if (current == Int.MAX_VALUE) 1 else current + 1 }
        val deferred = CompletableDeferred<JSONObject>()
        val bytes = JSONObject().put("jsonrpc", "2.0").put("id", id)
            .put("method", method).put("params", params).toString().toByteArray()
        pending[id] = Pending(method, deferred)
        try {
            return withTimeoutOrNull(timeout) {
                try {
                    send(bytes)
                } finally {
                    if (method == "_acpmux/secret_submit") {
                        bytes.fill(0)
                        params.remove("value")
                    }
                }
                val result = deferred.await()
                checkOwner()
                result
            } ?: throw IOException("The Mac didn't respond.")
        } finally {
            pending.remove(id)
        }
    }

    suspend fun notify(method: String, params: JSONObject) {
        initialize()
        checkOwner()
        val bytes = JSONObject().put("jsonrpc", "2.0").put("method", method)
            .put("params", params).toString().toByteArray()
        send(bytes)
    }

    private suspend fun send(bytes: ByteArray) = sendOrder.withLock {
        checkOwner()
        try {
            channel.send(bytes)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            throw AgentHubClosed()
        }
    }

    suspend fun openSession(sessionId: String): List<String> = stateOrder.withLock {
        val clean = sessionId.takeIf(String::isNotBlank) ?: return@withLock emptyList()
        val count = sessionReaders[clean] ?: 0
        sessionReaders[clean] = count + 1
        if (count > 0) return@withLock emptyList()
        try {
            setOpenSessionsLocked(openSessions + clean)
        } catch (failure: Throwable) {
            sessionReaders.remove(clean)
            throw failure
        }
    }

    suspend fun closeSession(sessionId: String): List<String> = stateOrder.withLock {
        val count = sessionReaders[sessionId] ?: return@withLock emptyList()
        if (count > 1) {
            sessionReaders[sessionId] = count - 1
            return@withLock emptyList()
        }
        sessionReaders.remove(sessionId)
        try {
            setOpenSessionsLocked(openSessions - sessionId)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            emptyList()
        }
    }

    private suspend fun setOpenSessionsLocked(sessions: Set<String>): List<String> {
        checkOwner()
        val next = sessions.filter(String::isNotBlank).toSet()
        if (next == openSessions) return emptyList()
        try {
            requestInternal(
                "_cmux/open_chats",
                JSONObject().put("sessionIds", org.json.JSONArray(next.sorted())),
            )
        } catch (_: AgentRefusal) {
            // Older Macs treat any attached chat as open.
        }
        channel.setOnScreen(next.toList())
        openSessions = next
        val moved = channel.chatsToMove().distinct()
        // The split handle decides which sessions changed lanes. A refill is
        // queued with that view's records, so its cursor can never race a live row.
        for (view in views.values) {
            val id = view.sessionFilter ?: continue
            if (id in moved) deliver(view, JSONObject().put("method", "_acpmux/lagged")
                .put("params", JSONObject().put("reason", "handover").put("sessionId", id)))
        }
        return moved
    }

    private fun deliver(view: AgentViewState, packet: JSONObject) {
        if (!view.queue.trySend(packet).isSuccess) view.queue.close(AgentNotificationOverflow())
    }

    fun isCurrent(): Boolean = !closed.get() && ownerStillCurrent()

    suspend fun read(view: AgentNotificationView): JSONObject {
        val packet = view.receive()
        checkOwner()
        return packet
    }

    private suspend fun checkOwner() {
        currentCoroutineContext().ensureActive()
        if (closed.get()) throw AgentHubClosed()
        if (!ownerStillCurrent()) throw LinkFailure("unauthorized")
    }

    private suspend fun pump() {
        try {
            while (true) {
                currentCoroutineContext().ensureActive()
                if (!ownerStillCurrent()) throw LinkFailure("unauthorized")
                val bytes = channel.receive() ?: throw AgentHubClosed()
                checkOwner()
                val packet = parse(bytes)
                val id = packet.optInt("id", -1)
                if (id >= 0 && !packet.has("method")) {
                    val request = pending[id] ?: continue
                    if (request.method == "_acpmux/attachment" && bytes.size > agentPhotoPacketLimit) {
                        request.reply.completeExceptionally(IOException("Invalid agent message size."))
                        continue
                    }
                    if (packet.has("error") || !packet.has("result")) {
                        if (request.method == "session/new" && packet.optJSONObject("error")
                                ?.optJSONObject("data")?.text("reason") == "remote.adopt_refused") {
                            request.reply.completeExceptionally(AgentAdoptRefused())
                        } else {
                            val error = packet.optJSONObject("error")
                            val data = error?.optJSONObject("data")
                            request.reply.completeExceptionally(AgentRefusal(
                                reason = data?.text("reason") ?: error?.text("reason"),
                                detail = error?.text("message"),
                            ))
                        }
                    } else {
                        request.reply.complete(packet.optJSONObject("result") ?: JSONObject())
                    }
                } else if (packet.has("method")) {
                    // Rebuild compact records and rows before fan-out. Each transcript queues
                    // notifications from before and after its attach reply, so only its own
                    // consumer applies the resulting events.
                    normalizedNotification(packet)?.let { notification ->
                        for (view in views.values) {
                            if (view.accepts(notification)) deliver(view, notification)
                        }
                    }
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            shutdown(if (error is IOException) error else AgentHubClosed())
        } finally {
            shutdown(AgentHubClosed())
        }
    }

    private fun parse(bytes: ByteArray): JSONObject {
        if (bytes.isEmpty() || bytes.size > 64 * 1024 * 1024) throw IOException("Invalid agent message size.")
        return try {
            JSONObject(bytes.toString(Charsets.UTF_8))
        } catch (_: JSONException) {
            throw IOException("Invalid agent message.")
        }
    }

    /** Convert compact acpmux notifications and trigger a bounded row resync on a gap. */
    private fun normalizedNotification(packet: JSONObject): JSONObject? {
        val method = packet.optString("method")
        val params = packet.optJSONObject("params") ?: JSONObject()
        return when (method) {
            "_acpmux/event" -> packetWithParams(packet, deltas.event(params))
            "_acpmux/chunk" -> when (val result = deltas.chunk(params)) {
                is AcpmuxDeltas.ChunkResult.Event -> packetWithParams(packet, result.params, "_acpmux/event")
                AcpmuxDeltas.ChunkResult.UnknownRef -> {
                    // A compact chunk has no session id. Refill every open transcript, as iOS
                    // does, so the next attach establishes a fresh template before more chunks.
                    deliverLagged(null, "chunk_unknown_ref")
                    null
                }
            }
            "_acpmux/session_changed" -> {
                AcpmuxDeltas.key(params)?.let(rowResyncs::remove)
                packetWithParams(packet, deltas.changed(params))
            }
            "_acpmux/session_patch" -> when (val result = deltas.patch(params)) {
                is AcpmuxDeltas.RowResult.Changed -> packetWithParams(
                    packet, result.params, "_acpmux/session_changed",
                )
                is AcpmuxDeltas.RowResult.Gap -> {
                    scheduleRowResync(result.sessionId)
                    null
                }
            }
            else -> packet
        }
    }

    private fun packetWithParams(packet: JSONObject, params: JSONObject, method: String? = null): JSONObject {
        val result = JSONObject(packet.toString()).put("params", params)
        if (method != null) result.put("method", method)
        return result
    }

    private fun deliverLagged(sessionId: String?, reason: String) {
        val params = JSONObject().put("dropped", 1).put("reason", reason)
        if (!sessionId.isNullOrBlank()) params.put("sessionId", sessionId)
        val packet = JSONObject().put("jsonrpc", "2.0").put("method", "_acpmux/lagged").put("params", params)
        for (view in views.values) if (view.accepts(packet)) deliver(view, packet)
    }

    private fun scheduleRowResync(sessionId: String) {
        if (sessionId.isBlank() || !rowResyncs.add(sessionId)) return
        scope.launch {
            val sent = try {
                requestInternal("_acpmux/session_resync", JSONObject().put("sessionId", sessionId))
                    .optBoolean("sent", false)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                false
            }
            if (!sent) {
                rowResyncs.remove(sessionId)
                deliverLagged(sessionId, "row_patch_gap")
            }
        }
    }

    private fun failPending(failure: Throwable) {
        for ((_, request) in pending) request.reply.completeExceptionally(failure)
        pending.clear()
    }

    private suspend fun shutdown(failure: IOException) {
        if (!closed.compareAndSet(false, true)) return
        failPending(failure)
        for (view in views.values) view.queue.close(failure)
        views.clear()
        scope.cancel()
        try {
            withContext(NonCancellable) { channel.close("closed", "") }
        } finally {
            finished.complete(Unit)
        }
    }

    suspend fun close() = withContext(NonCancellable) {
        shutdown(AgentHubClosed())
        finished.await()
        pump.join()
    }
}
