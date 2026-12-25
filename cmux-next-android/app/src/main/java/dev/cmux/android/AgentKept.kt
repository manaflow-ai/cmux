package dev.cmux.android

import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject

/** Presentation-only copy of the newest part of an agent transcript. */
internal data class AgentHistoryKey(val macId: String, val sessionId: String, val workspace: String?) {
    init {
        require(macId.isNotBlank() && sessionId.isNotBlank())
        require(macId.length <= 256 && sessionId.length <= 256)
        require(workspace == null || workspace.length <= 1024)
    }
    fun archiveId() = sha256(listOf(macId, sessionId, workspace.orEmpty()).joinToString("\u0000"))
}

internal data class AgentKeptSnapshot(
    val key: AgentHistoryKey,
    val rows: List<AgentRow>,
    val hasEarlier: Boolean,
    val capturedAt: Long,
)

internal data class AgentFirstFrame(
    val rows: List<AgentRow>,
    val loading: Boolean,
    val offline: Boolean,
    val fromCache: Boolean,
)

internal object AgentKeptCodec {
    private const val VERSION = 1
    private const val MAX_ROWS = 80
    private const val MAX_ARCHIVE_BYTES = 512 * 1024
    private const val MAX_ID = 256
    private const val MAX_TEXT = 24 * 1024
    private const val MAX_DETAIL = 32 * 1024
    private const val MAX_ATTACHMENTS = 12
    private const val MAX_NAME = 512
    private val kinds = setOf(
        AgentRowKind.PROMPT, AgentRowKind.RESPONSE, AgentRowKind.TOOL,
        AgentRowKind.NOTICE, AgentRowKind.EDIT, AgentRowKind.FAILED, AgentRowKind.SUBAGENT,
    )

    /** Permission and question rows are omitted so an offline frame cannot perform an action. */
    fun encode(snapshot: AgentKeptSnapshot): JSONObject {
        val source = snapshot.rows.asReversed().asSequence().filter { it.kind in kinds }
        val payload = JSONObject()
            .put("version", VERSION).put("archiveId", snapshot.key.archiveId())
            .put("macId", snapshot.key.macId).put("sessionId", snapshot.key.sessionId)
            .put("workspace", snapshot.key.workspace ?: JSONObject.NULL)
            .put("capturedAt", snapshot.capturedAt.coerceAtLeast(0)).put("hasEarlier", snapshot.hasEarlier)
        // Bound the encoded UTF-8 stream, including commas, keys and JSON escaping.
        // Start with the most recent rows so trimming never drops the latest reply.
        val newest = ArrayList<JSONObject>(MAX_ROWS)
        var bytes = payload.put("rows", JSONArray()).toString().toByteArray(StandardCharsets.UTF_8).size
        for (row in source) {
            if (newest.size == MAX_ROWS) {
                payload.put("hasEarlier", true)
                break
            }
            val encoded = safeRow(row)
            bytes += encoded.toString().toByteArray(StandardCharsets.UTF_8).size + if (newest.isEmpty()) 0 else 1
            if (bytes > MAX_ARCHIVE_BYTES) {
                payload.put("hasEarlier", true)
                break
            }
            newest.add(encoded)
        }
        return payload.put("rows", JSONArray(newest.asReversed()))
    }

    fun decode(value: JSONObject, expected: AgentHistoryKey): AgentKeptSnapshot? {
        if (value.optInt("version", -1) != VERSION ||
            value.text("archiveId") != expected.archiveId() || value.text("macId") != expected.macId ||
            value.text("sessionId") != expected.sessionId || (if (value.isNull("workspace")) null else value.optString("workspace")) != expected.workspace
        ) return null
        val captured = value.optLong("capturedAt", -1L)
        if (captured < 0L) return null
        val array = value.optJSONArray("rows") ?: return null
        if (array.length() > MAX_ROWS) return null
        val rows = buildList {
            for (i in 0 until array.length()) decodeRow(array.optJSONObject(i) ?: return null)?.let(::add)
        }
        return AgentKeptSnapshot(expected, rows, value.optBoolean("hasEarlier"), captured)
    }

    fun firstFrame(cached: AgentKeptSnapshot?, online: Boolean, loading: Boolean) = AgentFirstFrame(
        rows = cached?.rows.orEmpty(), loading = loading && cached == null,
        offline = !online && cached == null, fromCache = cached != null,
    )

    private fun safeRow(row: AgentRow) = JSONObject()
        .put("id", row.id.take(MAX_ID)).put("kind", row.kind.name)
        .put("text", row.text.take(MAX_TEXT)).put("detail", row.detail.take(MAX_DETAIL))
        .put("duration", row.duration?.take(64) ?: JSONObject.NULL)
        .put("attachments", JSONArray(row.attachments.asSequence().take(MAX_ATTACHMENTS).map(::basename).toList()))
        .put("replyingTo", row.replyingTo?.take(MAX_ID) ?: JSONObject.NULL)
        .put("inserted", row.inserted.coerceAtLeast(0)).put("removed", row.removed.coerceAtLeast(0))
        .put("sender", row.sender?.take(128) ?: JSONObject.NULL)
        .put("senderHarness", row.senderHarness?.take(128) ?: JSONObject.NULL)

    private fun decodeRow(value: JSONObject): AgentRow? {
        val kind = value.text("kind")?.let { runCatching { AgentRowKind.valueOf(it) }.getOrNull() } ?: return null
        if (kind !in kinds) return null
        val id = value.text("id")?.takeIf { it.length <= MAX_ID } ?: return null
        val names = value.optJSONArray("attachments") ?: JSONArray()
        val attachments = (0 until minOf(names.length(), MAX_ATTACHMENTS)).mapNotNull {
            names.optString(it, "").takeIf { n -> n.isNotBlank() && n.length <= MAX_NAME && n == basename(n) }
        }
        return AgentRow(
            id = "kept:$id", kind = kind, text = value.optString("text", "").take(MAX_TEXT),
            detail = value.optString("detail", "").take(MAX_DETAIL), duration = value.text("duration")?.take(64),
            attachments = attachments, replyingTo = value.text("replyingTo")?.let { "kept:$it" },
            inserted = value.optInt("inserted").coerceAtLeast(0), removed = value.optInt("removed").coerceAtLeast(0),
            sender = value.text("sender")?.take(128),
            senderHarness = value.text("senderHarness")?.take(128),
        )
    }

    private fun basename(value: String): String = value.substringAfterLast('/').substringAfterLast('\\')
        .filter { !it.isISOControl() }.take(MAX_NAME).ifBlank { "Attachment" }
}

/** IdentityService keeps this payload encrypted and session-scoped. */
internal class AgentHistoryCache(private val identity: IdentityService) {
    suspend fun load(account: JSONObject, key: AgentHistoryKey): AgentKeptSnapshot? =
        identity.readAgentHistory(account)?.let { AgentKeptCodec.decode(it, key) }
    suspend fun save(account: JSONObject, snapshot: AgentKeptSnapshot) {
        identity.storeAgentHistory(account, AgentKeptCodec.encode(snapshot))
    }
}

private fun sha256(value: String): String = MessageDigest.getInstance("SHA-256")
    .digest(value.toByteArray(StandardCharsets.UTF_8)).joinToString("") { "%02x".format(it) }
