package dev.cmux.android

import java.security.SecureRandom
import org.json.JSONObject

internal class MacWake(
    private val mac: String,
    phone: String,
    private val at: Long = System.currentTimeMillis(),
    private val nonce: String = PairProof.hex(ByteArray(16).also { SecureRandom().nextBytes(it) }),
) {
    private val phoneId = phone.lowercase()
    init {
        require(Regex("[a-zA-Z0-9_-]{1,128}").matches(mac))
        require(Regex("[a-z0-9_-]{1,128}").matches(phoneId))
        require(at >= 0L && Regex("[0-9a-f]{32}").matches(nonce))
    }
    val message: ByteArray get() = "cmux-mobile wake v1\n$mac\n$phoneId\n$at\n$nonce".encodeToByteArray()

    fun body(signature: ByteArray): JSONObject {
        require(signature.size == 64)
        return JSONObject().put("phoneDeviceId", phoneId).put("issuedAtMs", at)
            .put("nonce", nonce).put("signature", PairProof.hex(signature))
    }
}

internal fun macWakeResult(status: Int, reply: JSONObject): MacWakeFailure? = when {
    status == 409 -> MacWakeFailure.UNAVAILABLE
    status == 429 -> MacWakeFailure.RATE_LIMITED
    status >= 500 -> MacWakeFailure.UNREACHABLE
    status in 200..299 && reply.text("result") in setOf("sent", "starting", "running") -> null
    else -> when (reply.text("reason") ?: reply.text("code")) {
        "not_paired" -> MacWakeFailure.NOT_PAIRED
        "app_missing" -> MacWakeFailure.APP_MISSING
        "launch_failed" -> MacWakeFailure.LAUNCH_FAILED
        "rate_limited" -> MacWakeFailure.RATE_LIMITED
        else -> MacWakeFailure.REFUSED
    }
}

internal suspend fun IdentityService.wakeWorkspaceMac(macId: String, teamId: String): MacWakeFailure? = try {
    identityIO {
        val account = session()
        if (account.text("selected")?.let { it != teamId } == true) return@identityIO MacWakeFailure.REFUSED
        val phone = phoneId(account)
        val proof = IdentityProof(app, account.getString("id"), phone, macId)
        if (!proof.wasPaired()) return@identityIO MacWakeFailure.NOT_PAIRED
        val wake = MacWake(macId, phone)
        val body = wake.body(proof.signWake(wake.message))
        val reply = request(account, IdentityServer.MOBILE, "/v1/devices/$macId/wake", "POST", body)
        macWakeResult(reply.status, reply.json)
    }
} catch (error: IdentityError) {
    if (error.issue == IdentityIssue.OFFLINE) MacWakeFailure.UNREACHABLE else MacWakeFailure.REFUSED
}
