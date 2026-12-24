package dev.cmux.android

import java.security.MessageDigest
import java.util.UUID
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import org.json.JSONArray
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.approvalBytes
import uniffi.cmux_mobile_link_ffi.approvalDigest

internal typealias ApprovalEncoder = (String, List<String>) -> ByteArray

internal fun rustApprovalBytes(domain: String, fields: List<String>): ByteArray = approvalBytes(domain, fields)

internal class ApprovalFields(private val domain: String, private val parts: List<String>) {
    fun encode(encoder: ApprovalEncoder = ::rustApprovalBytes): ByteArray {
        require(parts.none { '\u0000' in it })
        return encoder(domain, parts)
    }
}

internal fun approvalFields(domain: String, vararg parts: String) = ApprovalFields(domain, parts.toList())

/** A null field is the absence of answers, never a substitute for a failed digest. */
private fun digest(answer: Any?): String {
    if (answer == null || answer === JSONObject.NULL) return ""
    val json = when (answer) {
        is JSONObject, is JSONArray, is Boolean -> answer.toString()
        is String -> JSONObject.quote(answer)
        is Number -> JSONObject.numberToString(answer)
        else -> throw IdentityError("This answer isn’t supported.")
    }
    val hash: String = approvalDigest(json) ?: throw IdentityError("Couldn’t verify this answer.")
    if (hash.length != 64) throw IdentityError("Couldn’t verify this answer.")
    return hash
}

private fun JSONArray?.unique(key: String, id: String): JSONObject {
    if (this != null) {
        (0 until length()).asSequence().mapNotNull { optJSONObject(it) }
            .singleOrNull { it.text(key) == id }?.let { return it }
    }
    throw IdentityError("This request changed. Check the latest message.")
}

internal class IdentityApproval(
    val approver: String,
    val nonce: String,
    val expiry: Long,
    val fields: ApprovalFields,
) {
    private fun decision(signature: ByteArray) = JSONObject()
        .put("approver", approver).put("expiresAt", expiry).put("signature", PairProof.hex(signature))

    fun chiefProof(signature: ByteArray): JSONObject = decision(signature).put("nonce", nonce)

    fun meta(signature: ByteArray): JSONObject = JSONObject().put(
        "acpmux", JSONObject().put("decisionNonce", nonce).put("approverDecision", decision(signature))
    )

    companion object {
        private const val PEER = "acpmux-mac-approver-decision-v1"
        private const val AGENT = "acpmux-approver-decision-v1"
        private const val CHIEF = "cmux-mobile-chief-answer-v1"

        fun peerId(macId: String, phone: String): String {
            val hash = MessageDigest.getInstance("SHA-256").digest(macId.toByteArray())
            return "phone:" + PairProof.hex(hash).take(12) + ":" + phone
        }

        fun agent(
            macId: String, phone: String, info: JSONObject, permissionId: String, optionId: String,
            personInstance: String?, answersDigest: String, expiry: Long,
        ): IdentityApproval? {
            val session = info.text("sessionId") ?: throw IdentityError("This session is unavailable.")
            val pending = info.optJSONArray("pending").unique("permissionId", permissionId)
            val request = pending.getJSONObject("request")
            val kind = request.optJSONArray("options").unique("optionId", optionId).text("kind")
            if (kind?.startsWith("reject") == true) return null
            if (kind != "allow_once" && kind != "allow_always") throw IdentityError("Check the option on the Mac.")
            val nonce = pending.text("decisionNonce") ?: throw IdentityError("Update cmux on your Mac to approve here.")
            val instance = pending.text("personInstance") ?: personInstance?.takeIf { it.isNotBlank() }
                ?: throw IdentityError("Reconnect to the Mac to continue.")
            if (personInstance != null && instance != personInstance) {
                val tool = request.optJSONObject("toolCall")
                if (kind != "allow_once" || tool?.text("kind") == "switch_mode" ||
                    tool?.optJSONObject("_meta")?.optJSONObject("claude")?.text("tool") == "ExitPlanMode"
                ) throw IdentityError("Only one-time approvals are available for a remote session.")
                val approver = peerId(macId, phone)
                val fields = approvalFields(
                    PEER, instance, approver, session, permissionId, tool?.text("toolCallId").orEmpty(),
                    optionId, nonce, expiry.toString(), answersDigest,
                )
                return IdentityApproval(approver, nonce, expiry, fields)
            }
            return local(macId, phone, session, permissionId, optionId, instance, nonce, expiry, answersDigest)
        }

        private fun local(
            macId: String, phone: String, sessionId: String, permissionId: String, optionId: String,
            instance: String, nonce: String, expiry: Long, answersDigest: String,
        ): IdentityApproval {
            require(listOf(macId, phone, sessionId, permissionId, optionId, instance, nonce).none { it.isBlank() })
            val fields = approvalFields(
                AGENT, instance, macId, phone, sessionId, permissionId, optionId, nonce, expiry.toString(), answersDigest,
            )
            return IdentityApproval(phone, nonce, expiry, fields)
        }

        fun elevation(
            macId: String, phone: String, sessionId: String, secretId: String, instance: String, nonce: String, expiry: Long,
        ) = local(macId, phone, sessionId, secretId, "card_provide", instance, nonce, expiry, "")

        fun chief(
            macId: String, phone: String, conversation: String, messageId: String, partIndex: Int,
            nonce: String, expiry: Long, answerDigest: String,
        ): IdentityApproval {
            require(conversation.isNotBlank() && messageId.isNotBlank() && partIndex >= 0 && answerDigest.isNotEmpty())
            val fields = approvalFields(
                CHIEF, macId, phone, conversation, messageId, partIndex.toString(), nonce, expiry.toString(), answerDigest,
            )
            return IdentityApproval(phone, nonce, expiry, fields)
        }
    }
}

private suspend fun IdentityService.sign(
    macId: String, account: JSONObject, phone: String, approval: IdentityApproval,
): ByteArray {
    val expected = account.getString("sessionId")
    fun checkPair() {
        if (!isPairedSession(macId, expected)) throw IdentityError("Reconnect to the Mac to approve this request.")
    }
    currentCoroutineContext().ensureActive()
    checkPair()
    val keys = IdentityProof(app, account.getString("id"), phone, macId)
    val signature = keys.signApproval(approval.fields.encode())
    currentCoroutineContext().ensureActive()
    checkPair()
    return signature
}

/** Called from the user's explicit response with fresh _acpmux/info from this link. */
internal suspend fun IdentityService.signedMeta(
    macId: String, info: JSONObject, permissionId: String, optionId: String,
    answers: Any? = null, personInstance: String? = null,
): JSONObject? = identityIO {
    val account = session()
    val phone = phoneId(account)
    val approval = IdentityApproval.agent(
        macId, phone, info, permissionId, optionId, personInstance, digest(answers), System.currentTimeMillis() / 1000 + 120,
    ) ?: return@identityIO null
    approval.meta(sign(macId, account, phone, approval))
}

internal suspend fun IdentityService.chiefApproval(
    macId: String, conversation: String, messageId: String, partIndex: Int, answer: Any,
): JSONObject = identityIO {
    val account = session()
    val phone = phoneId(account)
    val approval = IdentityApproval.chief(
        macId, phone, conversation, messageId, partIndex, UUID.randomUUID().toString().replace("-", ""),
        System.currentTimeMillis() / 1000 + 120, digest(answer),
    )
    approval.chiefProof(sign(macId, account, phone, approval))
}

/** A confirmed card binds to the local daemon, session and one-time nonce.
 * The identity layer receives no secret text. */
internal suspend fun IdentityService.signedElevationMeta(
    macId: String, sessionId: String, secretId: String, instance: String, nonce: String,
): JSONObject = identityIO {
    val account = session()
    val phone = phoneId(account)
    val approval = IdentityApproval.elevation(
        macId, phone, sessionId, secretId, instance, nonce, System.currentTimeMillis() / 1000 + 120,
    )
    approval.meta(sign(macId, account, phone, approval))
}
