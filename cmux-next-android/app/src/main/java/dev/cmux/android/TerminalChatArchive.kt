package dev.cmux.android

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

/** An offline face is tied to a durable terminal ID, or to the exact daemon generation.
 * Surface numbers alone can be reused after a restart. The vault supplies account isolation.
 */
internal fun TerminalPlace.chatKey(team: String): String? {
    val stable = terminal?.let { "terminal:$it" } ?: generation?.let { "surface:$surface:$it" } ?: return null
    return JSONArray(listOf(team, mac, stable)).toString()
}

internal data class KeptTerminalChat(
    val harness: String,
    val agent: String,
    val chat: String,
    val shown: Boolean,
    val rows: List<AgentRow>,
) {
    /** A cached permission request is never an authority to send keys or approve anything. */
    fun json(): JSONObject {
        val turns = JSONArray()
        var budget = 16_384
        for (row in rows.asReversed()) {
            if (row.kind != AgentRowKind.PROMPT && row.kind != AgentRowKind.RESPONSE) continue
            if (row.text.isBlank()) continue
            val text = row.text.take(budget).dropLastWhile { it.isHighSurrogate() }
            if (text.isEmpty()) break
            turns.put(JSONObject().put("prompt", row.kind == AgentRowKind.PROMPT).put("text", text))
            budget -= text.length
            if (budget == 0 || turns.length() == 32 || text.length < row.text.length) break
        }
        return JSONObject().put("harness", harness).put("agent", agent).put("chat", chat)
            .put("shown", shown).put("turns", turns).put("at", System.currentTimeMillis())
    }

    companion object {
        fun read(value: JSONObject): KeptTerminalChat? {
            val turns = value.optJSONArray("turns") ?: JSONArray()
            return KeptTerminalChat(
                value.text("harness") ?: return null,
                value.text("agent") ?: return null,
                value.text("chat") ?: return null,
                value.optBoolean("shown"),
                (turns.length() - 1 downTo 0).mapNotNull { i ->
                    val turn = turns.optJSONObject(i) ?: return@mapNotNull null
                    val kind = if (turn.optBoolean("prompt")) AgentRowKind.PROMPT else AgentRowKind.RESPONSE
                    AgentRow("kept-$i", kind, turn.text("text") ?: return@mapNotNull null)
                },
            )
        }
    }
}

internal class TerminalChatArchive(
    private val identity: IdentityService,
    private val key: String,
    private val account: JSONObject,
) {
    companion object {
        private val writer = Mutex()
    }

    suspend fun read(): KeptTerminalChat? =
        identity.loadTerminalChats(account)?.optJSONObject(key)?.let(KeptTerminalChat::read)

    suspend fun write(value: KeptTerminalChat?) = withContext(Dispatchers.IO) {
        writer.withLock {
            val archive = identity.loadTerminalChats(account) ?: JSONObject()
            if (value == null) archive.remove(key) else archive.put(key, value.json())
            if (archive.length() > 16) {
                val oldest = archive.keys().asSequence()
                    .sortedBy { archive.optJSONObject(it)?.optLong("at") ?: 0L }
                    .take(archive.length() - 16).toList()
                oldest.forEach { archive.remove(it) }
            }
            identity.storeTerminalChats(account, archive)
        }
    }
}
