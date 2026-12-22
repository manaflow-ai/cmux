package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject

/**
 * Extracts the last agent message for a completed turn from an _acpmux/events page.
 *
 * The Mac transcript reader returns records in either direction depending on the relay, so
 * records are ordered by sequence before applying the same boundary rules as the iOS Feed.
 * A page that begins in the middle of an agent message is intentionally inconclusive until a
 * message boundary is observed. `hasMore == false` proves that the page starts at the first
 * record and therefore makes an initial chunk's start known.
 */
internal fun feedFullReply(page: JSONObject, session: String, turn: String): String? {
    if (session.isBlank() || turn.isBlank()) return null
    val events = page.optJSONArray("events") ?: return null
    val records = (0 until events.length()).mapNotNull { events.optJSONObject(it) }
        .filter { record ->
            val owner = record.optString("sessionId", "")
            owner.isEmpty() || owner == session
        }
        .sortedBy { it.optLong("seq", Long.MIN_VALUE) }

    // A missing hasMore is treated as an incomplete page. This is conservative for an older
    // relay that does not advertise pagination metadata.
    val complete = page.optBoolean("hasMore", true).not()
    val text = StringBuilder()
    var messageId: String? = null
    var startKnown = false
    var boundary = complete
    var broken = true
    var ended = false

    scan@ for (record in records) {
        when (record.eventKind()) {
            "user_message" -> {
                text.clear()
                messageId = null
                startKnown = false
                boundary = true
                broken = true
            }
            "turn_result" -> {
                if (record.eventTurnId() == turn) {
                    ended = true
                    break@scan
                }
            }
            "agent_message_chunk" -> {
                val chunk = record.messageChunk() ?: continue
                val id = chunk.first
                val piece = chunk.second
                if (broken || (id != null && id != messageId)) {
                    startKnown = boundary || text.isNotEmpty()
                    text.clear()
                }
                text.append(piece)
                messageId = id
                broken = false
            }
            "tool_call", "tool_call_update", "agent_thought_chunk", "agent_thought", "plan" -> {
                broken = true
                boundary = true
            }
        }
    }
    if (!ended || !startKnown) return null
    val result = text.toString().trim()
    if (result.isEmpty()) return null
    return if (result.length > FEED_REPLY_LIMIT) result.take(FEED_REPLY_LIMIT) + "…" else result
}

private const val FEED_REPLY_LIMIT = 16_000

private fun JSONObject.eventKind(): String {
    val direct = optString("kind", "").lowercase()
    if (direct != "session/update") {
        if (direct.isNotEmpty()) return direct
        val nested = optJSONObject("msg")?.optString("kind", "")?.lowercase().orEmpty()
        if (nested.isNotEmpty()) return nested
    }
    // ACP transcript chunks arrive as kind=session/update. Their actual event kind is
    // params.update.sessionUpdate, inside msg.method/session/update.
    val msg = optJSONObject("msg") ?: this
    val update = msg.optJSONObject("params")?.optJSONObject("update")
        ?: msg.optJSONObject("update")
    return update?.optString("sessionUpdate", "")?.lowercase().orEmpty()
}

private fun JSONObject.eventTurnId(): String? {
    val msg = optJSONObject("msg")
    return msg?.stringOrNull("turnId") ?: stringOrNull("turnId")
}

/** Returns message id and text for an ACP `agent_message_chunk`, when its content is text. */
private fun JSONObject.messageChunk(): Pair<String?, String>? {
    val msg = optJSONObject("msg") ?: this
    val params = msg.optJSONObject("params")
    val update = params?.optJSONObject("update")
        ?: msg.optJSONObject("update")
        ?: msg
    val sessionUpdate = update.optString("sessionUpdate", "").lowercase()
    if (sessionUpdate.isNotEmpty() && sessionUpdate != "agent_message_chunk") return null
    val content = update.optJSONObject("content")
    val text = if (content != null) {
        if (content.optString("type", "") != "text") return null
        content.optString("text", "")
    } else {
        update.optString("text", "")
    }
    val id = update.stringOrNull("messageId") ?: msg.stringOrNull("messageId")
    return id to text
}

private fun JSONObject.stringOrNull(key: String): String? =
    opt(key).let { value -> (value as? String)?.takeIf { it.isNotBlank() } }
