package dev.cmux.android

import org.json.JSONObject

/** Encrypted marker with the same lifetime as the signed-in account, separate from pairing keys. */
internal class FcmActiveAccount(private val vault: IdentityVault, private val record: String = "push.active") {

    fun permits(session: JSONObject): Boolean {
        val marker = runCatching { vault.get(record) }.getOrNull() ?: return false
        return marker.text("user") == session.text("id") && marker.text("sessionId") == session.text("sessionId")
    }

    fun set(session: JSONObject) {
        vault.put(record, JSONObject().put("user", session.getString("id")).put("sessionId", session.getString("sessionId")))
    }

    fun clear() { vault.put(record, null) }
}
