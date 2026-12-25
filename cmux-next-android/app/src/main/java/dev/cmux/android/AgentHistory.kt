package dev.cmux.android

import java.io.IOException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

internal fun agentPageRequest(session: String, before: Long? = null, elevation: Boolean = false): JSONObject {
    val params = JSONObject().put("sessionId", session).put("limit", 400)
        .put("kinds", JSONArray(listOf(
            "transcript", "queue_updated", "queue_order", "queue_paused", "queue_resumed",
            "claude.system.api_retry", "bookmarks",
        )))
        .put("joinChunks", true).put("toolOutputMaxBytes", 64 * 1024)
        .put("maxBytes", if (before == null) 128 * 1024 else 256 * 1024)
    if (elevation) params.getJSONArray("kinds").put("elevation_request").put("elevation_decision")
    if (before == null) params.put("eventStream", true)
    else params.put("beforeSeq", before)
    return params
}

internal data class AgentPage(val events: List<JSONObject>, val before: Long?) {
    companion object {
        fun read(result: JSONObject, session: String, cursor: Long? = null): AgentPage {
            val array = result.optJSONArray("events") ?: JSONArray()
            val events = (0 until array.length()).mapNotNull { array.optJSONObject(it) }
                .filter { it.optString("sessionId", session) == session }
            val first = events.firstOrNull()
            val oldest = first?.optJSONObject("msg")?.optLong("_joinedFrom", -1)?.takeIf { it >= 0 }
                ?: first?.optLong("seq", -1)
            if (!result.optBoolean("hasMore")) return AgentPage(events, null)
            if (oldest == null || oldest < 0 || (cursor != null && oldest >= cursor)) {
                throw IOException("History did not advance.")
            }
            return AgentPage(events, oldest)
        }
    }
}

/**
 * The first page can begin mid-turn. Keep just that unfinished prefix so its joined
 * text can be reconstructed with the next page, then discard the source records.
 */
internal class AgentHistory(
    private val session: String,
    initial: AgentPage,
    private val canMarkSeen: Boolean = true,
) {
    private var prefix: List<JSONObject> = emptyList()
    private var previous: List<AgentRow> = emptyList()
    private var before = initial.before
    private var ready: AgentPage? = null
    private var preview = emptyList<AgentRow>()
    private val current = AgentRecords()
    private var lastSequence = -1L

    val cursor get() = lastSequence
    val through get() = if (canMarkSeen) lastSequence else -1L
    val busy get() = current.busy
    val commands get() = current.commands
    val elevation get() = current.elevation
    val title get() = current.title
    val contextUsage get() = current.contextUsage
    val hasEarlier get() = before != null

    init {
        val index = if (before == null) 0 else initial.events.indexOfFirst { it.isPrompt() }.let {
            if (it < 0) 0 else it
        }
        prefix = initial.events.take(index)
        preview = renderPast(prefix)
        initial.events.drop(index).forEach { append(it) }
    }

    private fun JSONObject.isPrompt() = text("dir") == "mux" && text("kind") == "user_message"

    private fun renderPast(events: List<JSONObject>): List<AgentRow> {
        val projection = AgentRecords()
        events.forEach { projection.append(it) }
        return projection.rows.filterNot { it.id.startsWith("queue:") }.map {
            if (it.permissionId != null && it.resolved == null) it.copy(resolved = "Closed") else it
        }
    }

    fun rows(): List<AgentRow> {
        val tail = current.rows.filterNot { it.id.startsWith("queue:") }
        if (previous.isEmpty() && preview.isEmpty()) return tail
        // Keep the newest copy, including a still-pending ask supplied by the attach reply.
        val seen = mutableSetOf<String>()
        return (preview + previous + tail).asReversed().filter { seen.add(it.id) }.asReversed()
    }

    fun attached(detail: JSONObject) {
        if (detail.optString("sessionId", session) != session) throw IOException()
        detail.text("status")?.let(current::setStatus)
        val pending = detail.optJSONArray("pending") ?: return
        for (index in 0 until pending.length()) {
            val entry = pending.optJSONObject(index) ?: continue
            val id = entry.text("permissionId") ?: continue
            val body = entry.optJSONObject("request") ?: continue
            if (body.optString("sessionId", session) != session) continue
            current.append(JSONObject().put("dir", "mux").put("kind", "permission_request")
                .put("msg", JSONObject().put("permissionId", id).put("request", body)))
        }
    }

    fun append(event: JSONObject): Boolean {
        if (event.optString("sessionId", session) != session) return false
        val seq = event.optLong("seq", -1)
        if (seq <= lastSequence) return false
        current.append(event)
        lastSequence = seq
        return true
    }

    /** Lookahead never inserts rows. A jump uses only already visited pages. */
    suspend fun prefetch(live: LiveSession, mac: String) {
        if (ready != null) return
        val cursor = before ?: return
        val batch = live.agentRequest("_acpmux/events", agentPageRequest(session, cursor), mac)
        ready = withContext(Dispatchers.Default) { AgentPage.read(batch, session, cursor) }
    }

    suspend fun earlier(live: LiveSession, mac: String, controls: AgentControls) {
        prefetch(live, mac)
        val page = ready ?: return
        prepend(page)
        ready = null
        for (record in page.events) {
            if (record.text("kind") in setOf("user_message", "turn_result")) controls.accept(record)
        }
    }

    internal suspend fun prepend(page: AgentPage) {
        val batch = page.events + prefix
        val cut = if (page.before == null) 0 else batch.indexOfFirst { it.isPrompt() }.let {
            if (it < 0) batch.size else it
        }
        val partial = batch.take(cut)
        val (newPreview, stable) = withContext(Dispatchers.Default) {
            renderPast(partial) to renderPast(batch.drop(cut))
        }
        previous = stable + previous
        preview = newPreview
        prefix = partial
        before = page.before
    }
}
