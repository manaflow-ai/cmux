package dev.cmux.android

import android.content.Context
import org.json.JSONObject

/** FCM rotates tokens out of process. It is encrypted at rest and contains no account data. */
internal object FcmTokenStore {
    private const val RECORD = "push.fcm.token"
    fun save(context: Context, token: String) {
        if (token.length !in 1..4096 || token.any(Char::isISOControl)) return
        IdentityVault(context.applicationContext).put(RECORD, JSONObject().put("token", token))
    }
    fun get(context: Context): String? = runCatching {
        IdentityVault(context.applicationContext).get(RECORD)?.text("token")
    }.getOrNull()
}
