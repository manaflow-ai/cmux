package dev.cmux.android

import org.json.JSONObject

internal suspend fun IdentityService.registerFcm(account: JSONObject, deviceId: String, body: JSONObject) {
    val reply = request(account, IdentityServer.MOBILE, "/v1/devices/$deviceId/fcm", "PUT", body, timeout = 5_000)
    if (reply.status !in 200..299) throw IdentityError("Couldn’t register Android notifications.")
}

internal suspend fun IdentityService.deleteFcm(account: JSONObject, deviceId: String) {
    // Sign-out can call this while the identity gate is held. A refresh retry would
    // re-enter that gate and deadlock. Deletion is best effort, and the server drops
    // stale tokens on provider rejection, so use the old bearer once and clear local
    // state regardless of its expiry.
    val reply = IdentityHttp.call(IdentityServer.MOBILE, "/v1/devices/$deviceId/fcm", "DELETE", account, timeout = 3_000)
    if (reply.status !in 200..299 && reply.status != 404) throw IdentityError("Couldn’t remove Android notifications.")
}

/** Sign-out hook. Runs with the old encrypted session before it is cleared. */
internal suspend fun IdentityService.unregisterFcmFor(account: JSONObject) {
    val state = runCatching { vault.get("push.fcm") }.getOrNull()
    // A late registration for a replacement account must never be deleted with the
    // old bearer, and its local state must remain available to the new owner.
    if (state != null && (state.text("user") != account.text("id") ||
            state.text("sessionId") != account.text("sessionId"))) return
    val device = state?.text("deviceId") ?: return
    runCatching { deleteFcm(account, device) }
    vault.put("push.fcm", null)
}
