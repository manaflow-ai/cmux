package dev.cmux.android

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

/** A bounded encrypted transcript cache for a Mac's Chief conversations.
 *
 * IdentityService stores this archive in the same encrypted vault as the
 * pending outbox. The Mac and conversation are part of the archive key, so a
 * reconnect or account switch cannot expose another target's messages.
 * Files, open questions, delivery errors and server diagnostics are omitted.
 */
internal data class ChiefHistoryPage(
    val id: String,
    val primary: Boolean,
    val updated: Long,
    val rows: List<ChiefBubble>,
    /** Message ids deleted for me. This is durable and never sent to the Mac. */
    val deleted: Set<String> = emptySet(),
    /** Monotonic writer token used to discard an older delayed save. */
    val revision: Long = 0L,
)

private const val CHIEF_HISTORY_MAX_BYTES = 1_200_000
private const val CHIEF_HISTORY_MAX_ROW_BYTES = 64 * 1024
private const val CHIEF_HISTORY_MAX_ROWS_PER_PAGE = 400
private const val CHIEF_HISTORY_MAX_DELETED_ID_LENGTH = 512

private fun chiefHistoryDeletedIDs(value: JSONArray?): Set<String> {
    if (value == null) return emptySet()
    val result = LinkedHashSet<String>()
    for (index in 0 until value.length()) {
        val id = value.opt(index) as? String ?: continue
        if (id.isNotBlank() && id.length <= CHIEF_HISTORY_MAX_DELETED_ID_LENGTH) result += id
    }
    return result
}

internal fun chiefHistoryKey(mac: String): String =
    JSONArray().put("history").put(mac).toString()

/** Equality is allowed so a retry of the same logical save remains idempotent. */
internal fun chiefHistoryAcceptsRevision(existingRevision: Long, incomingRevision: Long): Boolean =
    incomingRevision >= existingRevision

/** Project a transcript row into the fields safe to retain offline. */
internal fun chiefHistoryEncode(row: ChiefBubble): JSONObject? {
    // Sequence numbers identify rows committed by the Mac. Drafts and pending
    // optimistic bubbles remain solely in the outbox.
    if (row.id.isBlank() || row.seq == null) return null
    // Keep a bounded body. This is still useful for transcript search and
    // prevents one malformed model reply from consuming the entire vault.
    val body = if (row.retracted) "Message unsent" else safeChiefBody(row.body).take(CHIEF_HISTORY_MAX_ROW_BYTES)
    if (body.isBlank() && row.attachment != null || row.files.isNotEmpty()) return null
    return JSONObject().put("id", row.id).put("body", body).put("mine", row.mine)
        .put("retracted", row.retracted)
        .put("time", row.time.take(64)).put("stamp", row.stamp?.take(128))
        .put("seq", row.seq).put("client", row.clientId?.take(128))
        .put("reply", row.replyTo?.take(128)).put("tapback", row.tapback?.take(16))
}

internal fun chiefHistoryDecode(row: JSONObject): ChiefBubble? {
    val id = row.text("id") ?: return null
    val body = row.opt("body") as? String ?: return null
    if (id.length > 512 || body.length > CHIEF_HISTORY_MAX_ROW_BYTES) return null
    return ChiefBubble(
        id = id,
        body = if (row.optBoolean("retracted")) "Message unsent" else body,
        mine = row.optBoolean("mine"),
        retracted = row.optBoolean("retracted"),
        time = row.optString("time").take(64),
        stamp = row.text("stamp")?.take(128),
        seq = row.opt("seq").let { it as? Number }?.toLong(),
        clientId = row.text("client")?.take(128),
        replyTo = row.text("reply")?.take(128),
        tapback = row.text("tapback")?.take(16),
    )
}

internal fun chiefHistoryPageEncode(page: ChiefHistoryPage): JSONObject {
    val rows = page.rows.filterNot { it.id in page.deleted }.takeLast(CHIEF_HISTORY_MAX_ROWS_PER_PAGE).mapNotNull(::chiefHistoryEncode)
    val deleted = page.deleted.asSequence()
        .filter { it.isNotBlank() && it.length <= CHIEF_HISTORY_MAX_DELETED_ID_LENGTH }
        .sorted().toList()
    return JSONObject().put("id", page.id).put("primary", page.primary)
        .put("updated", page.updated).put("revision", page.revision)
        .put("deleted", JSONArray(deleted)).put("rows", JSONArray(rows))
}

internal fun chiefHistoryPageDecode(value: JSONObject): ChiefHistoryPage? {
    val id = value.text("id") ?: return null
    if (id.length > 512) return null
    val rows = value.optJSONArray("rows").chiefObjects().mapNotNull(::chiefHistoryDecode)
    val deleted = chiefHistoryDeletedIDs(value.optJSONArray("deleted"))
    return ChiefHistoryPage(id, value.optBoolean("primary"), value.optLong("updated"),
        rows.filterNot { it.id in deleted }, deleted, value.optLong("revision").coerceAtLeast(0L))
}

/** Encrypted per-account, per-Mac archive. The archive shares the vault lock
 * with ChiefPendingStore so ACK cleanup cannot race a history save. */
internal class ChiefHistory(
    private val identity: IdentityService,
    account: JSONObject,
    private val mac: String,
) {
    private val account = JSONObject().put("sessionId", account.getString("sessionId"))
    private val key = chiefHistoryKey(mac)

    suspend fun load(conversation: String?): ChiefHistoryPage? = ChiefPendingStore.gate.withLock {
        withContext(Dispatchers.IO) {
            val owner = identity.loadChief(account) ?: return@withContext null
            val pages = owner.optJSONArray(key).chiefObjects().mapNotNull(::chiefHistoryPageDecode)
            if (conversation != null) pages.firstOrNull { it.id == conversation }
            else pages.filter { it.primary }.maxByOrNull { it.updated }
        }
    }

    suspend fun save(
        id: String, primary: Boolean, rows: List<ChiefBubble>,
        deleted: Set<String>, revision: Long,
    ) = withContext(NonCancellable) {
            require(id.isNotBlank() && id.length <= 512)
            // Acquire the gate in arrival order, then move all decoding,
            // compaction and serialization off the composition thread.
            ChiefPendingStore.gate.withLock { withContext(Dispatchers.IO) write@{
                val owner = identity.loadChief(account) ?: JSONObject()
                val pages = owner.optJSONArray(key).chiefObjects().mapNotNull(::chiefHistoryPageDecode)
                    .toMutableList()
                val previousPage = pages.firstOrNull { it.id == id }
                // A delayed merge save can finish after a delete save. Its older
                // token must never restore rows or erase tombstones.
                if (previousPage != null && !chiefHistoryAcceptsRevision(previousPage.revision, revision)) {
                    return@write
                }
                // Preserve earlier pages without resurrecting a changed row
                // that now has an attachment, question or retraction.
                val previous = previousPage?.rows.orEmpty()
                val allDeleted = (previousPage?.deleted.orEmpty() + deleted)
                    .filter { it.isNotBlank() && it.length <= CHIEF_HISTORY_MAX_DELETED_ID_LENGTH }
                    .toSet()
                val committed = rows.filter { it.seq != null }
                val first = committed.firstOrNull()?.seq
                val prefix = if (first == null) emptyList() else previous.filter { (it.seq ?: first) < first }
                pages.removeAll { it.id == id }
                pages += ChiefHistoryPage(
                    id = id,
                    primary = primary,
                    updated = System.currentTimeMillis(),
                    rows = (prefix + committed).filterNot { it.id in allDeleted }.takeLast(CHIEF_HISTORY_MAX_ROWS_PER_PAGE),
                    deleted = allDeleted,
                    revision = maxOf(revision, previousPage?.revision ?: 0L),
                )
                val compacted = chiefHistoryCompact(owner, key, pages)
                if (compacted.isEmpty()) owner.remove(key)
                else owner.put(key, JSONArray(compacted.map(::chiefHistoryPageEncode)))
                identity.storeChief(account, owner)
            } }
        }
}

/** Keep the transcript archive below its budget while leaving room for the
 * pending outbox and other identity records. Newest pages and rows win. */
internal fun chiefHistoryCompact(
    owner: JSONObject,
    key: String,
    source: List<ChiefHistoryPage>,
): List<ChiefHistoryPage> {
    // Measure the empty array once. Count each encoded page header and row
    // exactly once, including UTF-8 escaping and the commas between entries.
    // Never materialize all 400 potentially large rows in one temporary JSON.
    fun JSONObject.bytes() = toString().toByteArray(Charsets.UTF_8).size
    val base = JSONObject(owner.toString()).put(key, JSONArray())
    var remaining = CHIEF_HISTORY_MAX_BYTES - base.bytes()
    val pages = mutableListOf<ChiefHistoryPage>()
    for (page in source.sortedBy { it.updated }.asReversed()) {
        remaining -= chiefHistoryPageEncode(page.copy(rows = emptyList())).bytes()
        if (pages.isNotEmpty()) remaining--
        if (remaining < 0) break
        val rows = mutableListOf<ChiefBubble>()
        for (row in page.rows.takeLast(CHIEF_HISTORY_MAX_ROWS_PER_PAGE).asReversed()) {
            val encoded = chiefHistoryEncode(row) ?: continue
            remaining -= encoded.bytes()
            if (rows.isNotEmpty()) remaining--
            if (remaining < 0) break
            rows += row
        }
        // Keep a partial page only for the newest conversation.
        if (remaining < 0 && pages.isNotEmpty()) break
        if (rows.isNotEmpty() || page.deleted.isNotEmpty()) pages += page.copy(rows = rows.asReversed())
        if (remaining < 0) break
    }
    return pages.asReversed()
}
