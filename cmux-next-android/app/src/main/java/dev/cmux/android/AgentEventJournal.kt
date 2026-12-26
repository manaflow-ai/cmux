package dev.cmux.android

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject

/** Immutable after capture. The body is intentionally absent from toString and saved state. */
internal class AgentInspectorEvent(
    val sequence: Long,
    val at: Long,
    val direction: String,
    val kind: String,
    val title: String,
    val line: String,
    val bytes: Int,
) {
    fun matches(query: String): Boolean = query.isEmpty() || title.contains(query, true) ||
        direction.contains(query, true) || kind.contains(query, true) || line.contains(query, true)

    fun detail(): Pair<String, Int?> {
        val text = JSONObject(line).toString(2)
        val length = text.codePointCount(0, text.length)
        return if (length <= 20_000) text to null
            else text.substring(0, text.offsetByCodePoints(0, 20_000)) to length
    }
}

/** One in-memory chat. The stream reader does the encoding on IO, never on the UI thread.
 * Keep the high-water mark on Clear so reconnecting cannot replay the cleared history. */
internal class AgentEventJournal(private val session: String) {
    private val events = ArrayDeque<AgentInspectorEvent>()
    private var last = -1L
    private var bytes = 0
    private var dropped = 0
    private val revision = MutableStateFlow(0L)
    val changes = revision.asStateFlow()

    class Snapshot(val events: List<AgentInspectorEvent>, val dropped: Int) {
        fun matching(query: String): List<AgentInspectorEvent> {
            val text = query.trim()
            return if (text.isEmpty()) events else events.filter { it.matches(text) }
        }

        fun jsonLines(query: String): String = matching(query).joinToString("\n") { it.line }
    }

    @Synchronized fun snapshot() = Snapshot(events.toList(), dropped)

    @Synchronized fun clear() {
        events.clear()
        dropped = 0
        bytes = 0
        revision.value++
    }

    fun record(record: JSONObject) {
        if (record.optString("sessionId", session) != session) return
        val seq = record.optLong("seq", -1)
        if (synchronized(this) { seq <= last }) return
        val event = inspectorEvent(record, seq)
        synchronized(this) {
            if (seq <= last) return
            events.addLast(event)
            last = seq
            bytes += event.bytes
            while (events.size > 500 || bytes > 4 * 1024 * 1024) {
                bytes -= events.removeFirst().bytes
                dropped++
            }
            revision.value++
        }
    }
}

private const val maxInspectorBytes = 256 * 1024

// Never keep signing material, interactive requests, attached images or credentials in diagnostics.
private val inspectorPrivateField = Regex(
    "permission|elevation|signature|nonce|secret|password|token$|credential|authorization|cookie|proof|grant|question|answer|images|api[_-]?key|private[_-]?key",
    RegexOption.IGNORE_CASE,
)

private fun inspectorOmission(value: Any?, depth: Int = 0): String? {
    val sensitive = "Private event data omitted"
    val oversized = "Record exceeds 256 KiB"
    if (depth > 32) return "Record is too deeply nested"
    when (value) {
        is JSONObject -> {
            for (key in value.keys()) {
                if (inspectorPrivateField.containsMatchIn(key)) return sensitive
                val child = value.opt(key)
                if (child is String && (key == "method" || key == "kind" || key == "type" || key == "tool")) {
                    if (child == "image" || inspectorPrivateField.containsMatchIn(child)) return sensitive
                }
                inspectorOmission(child, depth + 1)?.let { return it }
            }
        }
        is JSONArray -> for (index in 0 until value.length()) {
            inspectorOmission(value.opt(index), depth + 1)?.let { return it }
        }
        is String -> if (value.length > maxInspectorBytes) return oversized
    }
    return null
}

private fun inspectorEvent(record: JSONObject, seq: Long): AgentInspectorEvent {
    val at = record.optLong("at", System.currentTimeMillis())
    val dir = (record.opt("dir") as? String).orEmpty().take(16)
    val kind = (record.opt("kind") as? String).orEmpty().take(128)
    var omitted = inspectorOmission(record)
    var line = if (omitted == null) record.toString() else ""
    var size = line.toByteArray().size
    if (size > maxInspectorBytes) omitted = "Record exceeds 256 KiB"
    if (omitted != null) {
        val kept = JSONObject().put("seq", seq).put("at", at).put("dir", dir).put("kind", kind).put("cut", omitted)
        (record.opt("sessionId") as? String)?.let { kept.put("sessionId", it.take(256)) }
        line = kept.toString()
        size = line.toByteArray().size
    }
    val msg = if (omitted == null) record.optJSONObject("msg") else null
    val update = msg?.optJSONObject("params")?.optJSONObject("update") ?: msg?.optJSONObject("update")
    val title = buildString {
        append(msg?.text("method") ?: kind.ifBlank { "Event" })
        update?.text("sessionUpdate")?.let { append(" $it") }
        if (seq > 0) append(" · seq $seq")
    }
    return AgentInspectorEvent(seq, at, dir, kind, title, line, size)
}

/** Offline examples never enter a live journal. */
internal fun demoAgentJournal(): AgentEventJournal = AgentEventJournal("demo").apply {
    val updates = listOf("user_message_chunk", "agent_message_chunk", "tool_call", "tool_call_update", "agent_message_chunk")
    updates.forEachIndexed { index, name ->
        val update = JSONObject().put("sessionUpdate", name).put("text", "Demo transport refactor")
        record(JSONObject().put("sessionId", "demo").put("seq", index + 1).put("at", 1_790_000_000_000L + index * 1000)
            .put("dir", if (index == 0) "out" else "in").put("kind", "notification")
            .put("msg", JSONObject().put("method", "session/update").put("params", JSONObject().put("update", update))))
    }
}
