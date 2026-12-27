package dev.cmux.android

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

/** The vault is bound to the original sign-in. A send from a previous account
 * must never become visible or resume on another account or Mac. */
internal data class ChiefPending(
    val draft: ChiefDraft, val provider: String, val failed: Boolean,
    val sentAt: Long = System.currentTimeMillis(),
) {
    fun encode(): JSONObject = JSONObject().put("client", draft.client).put("body", draft.text)
        .put("retry_parts", draft.retryParts).put("sent_at", sentAt).put("uri", draft.uri)
        .put("uris", JSONArray(if (draft.uri == null) draft.localUris else draft.localUris.drop(1)))
        .put("reply", draft.reply)
        .put("provider", provider).put("failed", failed)

    companion object {
        fun read(record: JSONObject): ChiefPending? {
            val client = record.text("client") ?: return null
            val provider = record.text("provider") ?: return null
            val body = record.opt("body") as? String ?: return null
            val uri = record.text("uri")
            val uris = record.optJSONArray("uris")?.let { values ->
                (0 until values.length()).mapNotNull { values.opt(it) as? String }
            }.orEmpty()
            val parts = record.optJSONArray("retry_parts")
            if (record.has("retry_parts") && (parts == null || !chiefCanReplay(parts) || uri != null || uris.isNotEmpty())) return null
            if (body.isBlank() && uri == null && uris.isEmpty() && parts == null || record.has("uri") && uri == null) return null
            val timestamp = record.optLong("sent_at")
            return ChiefPending(ChiefDraft(body, uri, record.text("reply"), client, parts, uris), provider,
                record.optBoolean("failed") || timestamp <= 0, timestamp)
        }
    }
}

internal class ChiefPendingStore(
    private val identity: IdentityService,
    account: JSONObject,
    mac: String,
    conversation: String,
) {
    private val account = JSONObject().put("sessionId", account.getString("sessionId"))
    private val key = JSONArray().put(mac).put(conversation).toString()

    companion object {
        val gate = Mutex()
    }

    suspend fun load() = gate.withLock {
        identity.loadChief(account)?.optJSONArray(key).chiefObjects().mapNotNull(ChiefPending::read)
    }

    suspend fun save(item: ChiefPending) = edit { queue ->
        val index = queue.indexOfFirst { it.draft.client == item.draft.client }
        if (index >= 0) queue[index] = item else {
            check(queue.size < 100)
            queue += item
        }
    }

    suspend fun remove(ids: Set<String>) = edit { queue -> queue.removeAll { it.draft.client in ids } }

    // Acquire the gate in call order. Dispatching to IO first could let a
    // late save overtake its ACK and resurrect a delivered or dropped draft.
    private suspend fun edit(change: (MutableList<ChiefPending>) -> Unit) = withContext(NonCancellable) {
        gate.withLock { withContext(Dispatchers.IO) {
            val owner = identity.loadChief(account) ?: JSONObject()
            val entries = owner.optJSONArray(key).chiefObjects().mapNotNull(ChiefPending::read).toMutableList()
            change(entries)
            if (entries.isEmpty()) owner.remove(key)
            else owner.put(key, JSONArray(entries.map { it.encode() }))
            check(owner.toString().toByteArray().size <= 2 * 1024 * 1024)
            identity.storeChief(account, owner)
        } }
    }
}
