package dev.cmux.android

import java.security.KeyPair
import kotlinx.coroutines.CancellationException
import org.json.JSONObject

/** A verified event, with no authority to execute an action. Only the encrypted
 * inner object chooses a destination, and a tap still passes the Rust link parser. */
internal class VerifiedNotice(
    val mac: String,
    val event: String,
    val kind: NoticeKind,
    val body: String,
    val previews: Boolean,
    val postedAt: Long?,
    val workspace: String?,
    val target: Pair<String, String>?,
    val terminalAgent: Boolean,
) {
    fun fresh(now: Long): Boolean = fcmNoticeFresh(postedAt, now)
}

/** Signed v3 wrapper over a v2 notification. Never treat an undecipherable box
 * as plain text or accept a caller's copy of the decrypted contents. */
internal class NotificationTrust(
    private val mac: String,
    val phone: String,
    val identity: String,
    val box: NotificationBox,
    private val recipient: KeyPair,
) {
    fun open(userInfo: JSONObject, encoder: ApprovalEncoder = ::rustApprovalBytes): VerifiedNotice? = try {
        decode(userInfo, encoder)
    } catch (_: Exception) {
        null
    }

    private fun decode(userInfo: JSONObject, encoder: ApprovalEncoder): VerifiedNotice? {
        val outer = userInfo.optJSONObject("cmuxMobile") ?: return null
        if (outer.opt("v") != 3 || outer.text("mac") != mac) return null
        val id = outer.text("eventId")?.takeIf { it.length <= 512 } ?: return null
        val sealed = outer.text("box")?.takeIf { it.length in 1..3072 } ?: return null
        val signature = outer.text("sig") ?: return null
        val statement = approvalFields("cmux-mobile-push-v1", mac, phone, id, sealed).encode(encoder)
        if (!PushSeal.verify(identity, signature, statement)) return null
        val context = PushSeal.pushContext(mac, phone, id, encoder)
        val data = PushSeal.open(sealed, recipient, context)
        val inner = try {
            JSONObject(data.decodeToString(throwOnInvalidSequence = true))
        } finally {
            data.fill(0)
        }
        if (inner.opt("v") != 2 || inner.text("mac") != mac || inner.text("eventId") != id ||
            inner.text("kind") != outer.text("kind")) return null
        val kind = when (inner.text("kind")) {
            "question" -> NoticeKind.QUESTION
            "permission" -> NoticeKind.PERMISSION
            "completed" -> NoticeKind.FINISHED
            "failed" -> NoticeKind.FAILED
            "chief" -> NoticeKind.CHIEF
            "terminal" -> NoticeKind.TERMINAL
            else -> return null
        }
        val terminalAgent = kind != NoticeKind.CHIEF && kind != NoticeKind.TERMINAL &&
            inner.text("sessionId") == null && inner.text("notificationId") != null
        val target = when {
            kind == NoticeKind.CHIEF -> inner.text("conversationId")?.let { "conversation" to it }
            kind == NoticeKind.TERMINAL || terminalAgent -> inner.text("tabId")?.let { "tab" to it }
            else -> inner.text("sessionId")?.let { "session" to it }
        }?.takeIf { (_, token) -> token.length <= 512 && token.none { it.isISOControl() } }
        val last = inner.optJSONArray("tail")?.let { it.opt(it.length() - 1) as? String }
        val title = inner.text("title")
        val body = inner.text("body")
        val preview = when (kind) {
            NoticeKind.TERMINAL -> listOfNotNull(title, body).joinToString(": ")
            NoticeKind.QUESTION -> inner.optJSONArray("questions")?.optJSONObject(0)?.text("question") ?: title
            NoticeKind.PERMISSION -> title ?: body
            NoticeKind.FINISHED -> last ?: body
            else -> body ?: last
        }
        val posted = when (val value = inner.opt("postedAt")) {
            is Long -> value
            is Int -> value.toLong()
            null, JSONObject.NULL -> null
            else -> return null
        }
        // The Worker-selected outer policy can narrow the Mac's sealed policy, while
        // neither side can widen a false value. Missing fields retain iOS's true default.
        val previews = fcmPreviewsAllowed(
            outer.has("previews"), outer.opt("previews") == true,
            inner.has("previews"), inner.opt("previews") == true,
        )
        return VerifiedNotice(mac, id, kind, preview.orEmpty(), previews, posted,
            inner.text("workspaceId"), target, terminalAgent)
    }
}

/** Read only the current non-demo account, with the same authenticated Mac before
 * and after opening. A sign-out, account change or unpair during ECDH wins. */
internal suspend fun IdentityService.openNotification(mac: String, event: JSONObject): VerifiedNotice? = try {
    identityIO {
        val account = cachedSession() ?: return@identityIO null
        val user = account.getString("id")
        val session = account.getString("sessionId")
        if (!isPairedSession(mac, session)) return@identityIO null
        val proof = IdentityProof(app, user, phoneId(account), mac)
        val trust = proof.notificationTrust() ?: return@identityIO null
        val notice = trust.open(event) ?: return@identityIO null
        notice.takeIf {
            cachedSession()?.text("sessionId") == session && isPairedSession(mac, session) && proof.wasPaired()
        }
    }
} catch (e: CancellationException) {
    throw e
} catch (_: IdentityError) {
    null
}
