package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject

/** Encrypted, bounded replay state. Invalid signatures never reach this ledger. */
internal class FcmReplayLedger(private val vault: IdentityVault, private val record: String = "push.replay") {
    companion object {
        private const val MAX = 512
        private const val TTL = 15 * 60L
    }

    @Synchronized fun accept(user: String, mac: String, eventId: String, now: Long): Boolean {
        val previous = try { vault.get(record) } catch (_: Exception) { return false }
        if (previous != null && previous.text("user") != user) return false
        val entries = previous?.optJSONArray("entries") ?: JSONArray()
        val kept = (0 until entries.length()).mapNotNull { entries.optJSONObject(it) }
            .filter { it.optLong("expiresAt", 0) > now }
        if (kept.any { it.text("mac") == mac && it.text("eventId") == eventId }) return false
        val next = JSONArray()
        kept.takeLast(MAX - 1).forEach(next::put)
        next.put(JSONObject().put("mac", mac).put("eventId", eventId).put("expiresAt", now + TTL))
        vault.put(record, JSONObject().put("user", user).put("entries", next))
        return true
    }

    fun clear() { vault.put(record, null) }
}
