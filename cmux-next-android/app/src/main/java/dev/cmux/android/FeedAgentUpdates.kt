package dev.cmux.android

import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.channelFlow
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.isActive
import org.json.JSONArray
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.retryDelayMs

/** Ask for every waiting chat, including those beyond the screen's history window. The
 * newest page is newer than the pending snapshot and can retire a request just answered. */
internal suspend fun feedSessions(
    supportsPending: Boolean,
    read: suspend (JSONObject) -> JSONObject,
): List<JSONObject> {
    val rows = linkedMapOf<String, JSONObject>()
    suspend fun readPages(pending: Boolean) {
        var cursor: String? = null
        val seen = mutableSetOf<String>()
        do {
            val params = JSONObject().put("limit", 600)
            if (pending) params.put("pendingOnly", true)
            if (cursor != null) params.put("cursor", cursor)
            val page = read(params)
            val sessions = page.getJSONArray("sessions")
            for (i in 0 until sessions.length()) {
                val row = sessions.optJSONObject(i) ?: continue
                val id = row.text("sessionId") ?: continue
                if (rows.size < 500 || id in rows || row.optInt("pendingPermissions") > 0 || supportsPending) {
                    rows[id] = row
                }
            }
            if (supportsPending && !pending) return
            cursor = if (page.isNull("nextCursor")) null else page.getString("nextCursor")
            if (cursor != null && !seen.add(cursor)) throw IOException("Repeated session cursor.")
        } while (cursor != null)
    }
    if (supportsPending) readPages(true)
    readPages(false)
    return rows.values.toList()
}

internal suspend fun LiveSession.readFeedChats(mac: String, places: FeedPlaces): List<FeedPost> = withAgent(mac) { rpc ->
    val summaries = feedSessions("session-list-pending-v1" in rpc.capabilities) { rpc.request("_acpmux/sessions", it) }
    val list = mutableListOf<FeedPost>()
    for (item in summaries) {
        val session = item.text("sessionId") ?: continue
        val records = if (item.optInt("pendingPermissions") > 0) {
            rpc.request("_acpmux/events", JSONObject().put("sessionId", session)
                .put("beforeSeq", item.optLong("lastSeq") + 1).put("limit", 200)
                .put("kinds", JSONArray(listOf("permission_request", "permission_decision")))).getJSONArray("events")
        } else null
        list += feedSessionPosts(mac, places, item, records)
    }
    list
}

/** Only an event that can change a card needs another snapshot. Typing and tool output
 * can produce hundreds of session updates per turn. */
internal fun feedNeedsRead(packet: JSONObject): Boolean {
    val params = packet.optJSONObject("params") ?: return false
    return when (packet.text("method")) {
        "_acpmux/permission_pending", "_acpmux/permission_resolved" -> true
        "_acpmux/lagged" -> params.text("reason") != "list_changed" || params.optInt("dropped") > 0
        "_acpmux/session_changed" -> params.text("kind") in setOf("permission_resolved", "purged") ||
            (params.text("recordKind") ?: params.text("kind")) in setOf("turn_result", "permission_request", "permission_decision")
        else -> false
    }
}

/** The upstream watch receives invalidations only. Rebuild authority from a fresh read.
 * Conflate bursts of requests, but never lose a refresh that arrived during a read. */
internal fun LiveSession.feedUpdates(mac: String): Flow<Unit> = channelFlow {
    var failures = 0u
    while (isActive && macId.value == mac) {
        try {
            withAgent(mac) { rpc ->
                rpc.request("_acpmux/watch", JSONObject().put("enabled", true).put("limit", 1))
                failures = 0u
                trySend(Unit)
                while (currentCoroutineContext().isActive && macId.value == mac) {
                    if (feedNeedsRead(rpc.read())) trySend(Unit)
                }
            }
        } catch (e: CancellationException) {
            currentCoroutineContext().ensureActive()
        } catch (e: Exception) {
            currentCoroutineContext().ensureActive()
            // A credential or pairing issue requires a deliberate retry from the app.
            if (e is IdentityError || e is LinkFailure && e.unauthorized) return@channelFlow
        }
        delay(retryDelayMs(++failures).toLong())
    }
}.conflate()

/** The list preview strips formatting after the first line. A separate bounded channel
 * hydrates the newest forty turns without holding up the timeline or its pending approvals. */
internal suspend fun LiveSession.completeFeedReplies(
    mac: String,
    posts: List<FeedPost>,
): Map<String, String> = withAgent(mac) { rpc ->
    val results = mutableMapOf<String, String>()
    for (post in posts.take(40)) {
        val turn = post.turn ?: continue
        val page = rpc.request("_acpmux/events", JSONObject()
            .put("sessionId", post.tabId).put("beforeSeq", post.lastSeq + 1)
            .put("limit", 400).put("maxBytes", 1 shl 20)
            .put("kinds", JSONArray(listOf("transcript"))))
        results[post.id] = feedFullReply(page, post.tabId, turn).orEmpty()
    }
    results
}
