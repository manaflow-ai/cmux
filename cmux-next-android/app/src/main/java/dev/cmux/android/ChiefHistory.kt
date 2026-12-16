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
)

private const val CHIEF_HISTORY_MAX_BYTES = 1_200_000
private const val CHIEF_HISTORY_MAX_ROW_BYTES = 64 * 1024
private const val CHIEF_HISTORY_MAX_ROWS_PER_PAGE = 400

internal fun chiefHistoryKey(mac: String): String =
    JSONArray().put("history").put(mac).toString()

/** Project a transcript row into the fields safe to retain offline. */
internal fun chiefHistoryEncode(row: ChiefBubble): JSONObject? {
    // Sequence numbers identify rows committed by the Mac. Drafts and pending
    // optimistic bubbles remain solely in the outbox.
    if (row.id.isBlank() || row.seq == null || row.pendingQuestions.isNotEmpty() || row.questions.isNotEmpty()) return null
    // Keep a bounded body. This is still useful for transcript search and
    // prevents one malformed model reply from consuming the entire vault.
    val body = safeChiefBody(row.body).take(CHIEF_HISTORY_MAX_ROW_BYTES)
    if (body.isBlank() && row.attachment != null || row.files.isNotEmpty()) return null
    return JSONObject().put("id", row.id).put("body", body).put("mine", row.mine)
        .put("retracted", body == "Message unsent")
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
        time = row.optString("time").take(64),
        stamp = row.text("stamp")?.take(128),
        seq = row.opt("seq").let { it as? Number }?.toLong(),
        clientId = row.text("client")?.take(128),
        replyTo = row.text("reply")?.take(128),
        tapback = row.text("tapback")?.take(16),
    )
}

internal fun chiefHistoryPageEncode(page: ChiefHistoryPage): JSONObject {
    val rows = page.rows.takeLast(CHIEF_HISTORY_MAX_ROWS_PER_PAGE).mapNotNull(::chiefHistoryEncode)
    return JSONObject().put("id", page.id).put("primary", page.primary)
        .put("updated", page.updated).put("rows", JSONArray(rows))
}

internal fun chiefHistoryPageDecode(value: JSONObject): ChiefHistoryPage? {
    val id = value.text("id") ?: return null
    if (id.length > 512) return null
    val rows = value.optJSONArray("rows").chiefObjects().mapNotNull(::chiefHistoryDecode)
    return ChiefHistoryPage(id, value.optBoolean("primary"), value.optLong("updated"), rows)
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
        val owner = identity.loadChief(account) ?: return@withLock null
        val pages = owner.optJSONArray(key).chiefObjects().mapNotNull(::chiefHistoryPageDecode)
        if (conversation != null) pages.firstOrNull { it.id == conversation }
        else pages.filter { it.primary }.maxByOrNull { it.updated }
    }

    suspend fun save(id: String, primary: Boolean, rows: List<ChiefBubble>) =
        withContext(NonCancellable) {
            require(id.isNotBlank() && id.length <= 512)
            ChiefPendingStore.gate.withLock {
                val owner = identity.loadChief(account) ?: JSONObject()
                val pages = owner.optJSONArray(key).chiefObjects().mapNotNull(::chiefHistoryPageDecode)
                    .toMutableList()
                pages.removeAll { it.id == id }
                pages += ChiefHistoryPage(
                    id = id,
                    primary = primary,
                    updated = System.currentTimeMillis(),
                    rows = rows.takeLast(CHIEF_HISTORY_MAX_ROWS_PER_PAGE),
                )
                val compacted = chiefHistoryCompact(owner, key, pages)
                if (compacted.isEmpty()) owner.remove(key)
                else owner.put(key, JSONArray(compacted.map(::chiefHistoryPageEncode)))
                // IdentityService's archive is encrypted before it reaches the
                // platform keystore. Keep I/O off the composition thread.
                withContext(Dispatchers.IO) { identity.storeChief(account, owner) }
            }
        }
}

/** Keep the transcript archive below its budget while leaving room for the
 * pending outbox and other identity records. Newest pages and rows win. */
internal fun chiefHistoryCompact(
    owner: JSONObject,
    key: String,
    source: List<ChiefHistoryPage>,
): List<ChiefHistoryPage> {
    val pages = source.sortedBy { it.updated }.map { page ->
        page.copy(rows = page.rows.takeLast(CHIEF_HISTORY_MAX_ROWS_PER_PAGE))
    }.toMutableList()
    fun bytes(): Int {
        val probe = JSONObject(owner.toString())
        if (pages.isEmpty()) probe.remove(key)
        else probe.put(key, JSONArray(pages.map(::chiefHistoryPageEncode)))
        return probe.toString().toByteArray(Charsets.UTF_8).size
    }
    // Drop whole old conversations first. Then trim rows from the oldest
    // remaining page. A row with a huge body has already been bounded above.
    while (pages.size > 1 && bytes() > CHIEF_HISTORY_MAX_BYTES) pages.removeAt(0)
    while (pages.isNotEmpty() && bytes() > CHIEF_HISTORY_MAX_BYTES) {
        val index = pages.indexOfFirst { it.rows.isNotEmpty() }
        if (index < 0) break
        val page = pages[index]
        // Find the smallest prefix to discard with a binary search. This keeps
        // compaction bounded even when a large account has many old rows.
        var low = 1
        var high = page.rows.size
        while (low < high) {
            val discard = (low + high) ushr 1
            pages[index] = page.copy(rows = page.rows.drop(discard))
            if (bytes() > CHIEF_HISTORY_MAX_BYTES) low = discard + 1 else high = discard
        }
        pages[index] = page.copy(rows = page.rows.drop(low.coerceAtMost(page.rows.size)))
    }
    return pages
}
