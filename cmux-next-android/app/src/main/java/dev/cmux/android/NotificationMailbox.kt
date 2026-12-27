package dev.cmux.android

import java.util.UUID
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.approvalDigest

/** A single explicit text response. A retry keeps the original id, nonce and expiry.
 * The caller supplies the currently pinned Mac identity and a phone identity signer.
 * This type cannot grant permissions, execute an action or contact a service. */
internal class NotificationMailbox(
    val mac: String,
    val phone: String,
    val kind: String,
    val text: String,
    val sessionId: String? = null,
    val conversationId: String? = null,
    val tabId: String? = null,
    val notificationId: String? = null,
    val id: String = UUID.randomUUID().toString(),
    val createdAt: Long = System.currentTimeMillis() / 1000,
    private val nonce: String = UUID.randomUUID().toString().replace("-", ""),
    private val lifetime: Long = 540,
    private val encoder: ApprovalEncoder = ::rustApprovalBytes,
    private val digest: (String) -> String? = ::approvalDigest,
) {
    init {
        require(UUID.fromString(id).toString() == id)
        require(nonce.matches(Regex("[a-zA-Z0-9]{16,128}")))
        require(createdAt in 0..(Long.MAX_VALUE - 540) && lifetime in 5L..540L)
        require(text.isNotBlank() && text.length <= 4096 && text.encodeToByteArray(throwOnInvalidSequence = true).size <= 4096)
        for (value in listOfNotNull(mac, phone, sessionId, conversationId, tabId, notificationId)) {
            require(value.isNotBlank() && value.length <= 128 && value.none { it.isISOControl() } &&
                value.encodeToByteArray(throwOnInvalidSequence = true).size <= 128)
        }
        require(when (kind) {
            "chief" -> conversationId != null
            "completed", "failed" -> sessionId != null
            "terminal" -> tabId?.startsWith("s") == true && tabId.drop(1).toULongOrNull() != null &&
                notificationId?.toULongOrNull() != null
            else -> false
        })
    }

    fun sealed(
        box: NotificationBox,
        identity: String,
        sign: (ByteArray) -> ByteArray,
        now: Long = System.currentTimeMillis() / 1000,
    ): String {
        require(now in 0..(createdAt + lifetime - 5))
        require(box.verify(mac, identity, encoder))
        val issued = minOf(createdAt, now)
        val target = JSONObject()
            .put("sessionId", sessionId).put("conversationId", conversationId)
            .put("tabId", tabId).put("notificationId", notificationId)
        // The shared Rust canonicalizer hashes the object before sig is added. The Mac
        // removes sig and canonicalizes again, independently of JSON field order.
        val payload = JSONObject()
            .put("v", 1).put("mac", mac).put("phone", phone).put("id", id)
            .put("kind", kind).put("target", target).put("nonce", nonce)
            .put("action", JSONObject().put("type", "text").put("text", text))
            .put("issuedAt", issued).put("expiresAt", issued + lifetime)
        val hash = requireNotNull(digest(payload.toString()))
        require(hash.matches(Regex("[0-9a-f]{64}")))
        val message = approvalFields("cmux-mobile-reply-v1", mac, phone, hash).encode(encoder)
        val signature = sign(message)
        require(signature.size == 64)
        val bytes = payload.put("sig", PairProof.hex(signature)).toString().encodeToByteArray()
        return try {
            PushSeal.seal(bytes, box.key, PushSeal.replyContext(mac, phone, id, encoder))
        } finally {
            bytes.fill(0)
        }
    }

    /** Only the pinned Mac can confirm an outcome. A queue receipt means neither success nor rejection. */
    fun verifiedOutcome(state: String, reason: String?, sig: String?, identity: String): Boolean? {
        if (sig == null || state != "applied" && state != "rejected") return null
        val applied = state == "applied"
        val why = if (applied) "" else reason.orEmpty()
        if ('\u0000' in why) return null
        val message = approvalFields("cmux-mobile-mailbox-ack-v1", mac, id, if (applied) "1" else "0", why)
            .encode(encoder)
        return applied.takeIf { PushSeal.verify(identity, sig, message) }
    }
}
