package dev.cmux.android

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONObject

internal fun canOfferChiefMailbox(
    online: Boolean?, status: LiveStatus?, state: ChiefState, canQueue: Boolean,
) = online == false && status == LiveStatus.OFFLINE && state == ChiefState.OFFLINE && canQueue

/** Bound at pairing. No token, private key, text or Android intent is retained here. */
internal class ChiefMailboxBinding(
    val login: String, val mac: String, val phone: String, private val identity: String,
    private val box: String, private val signer: String,
) {
    fun matches(mac: String, phone: String, identity: String, box: String, signer: String): Boolean =
        this.mac == mac && this.phone == phone && this.identity == identity && this.box == box && this.signer == signer

    fun unchanged(other: ChiefMailboxBinding?) = other != null && login == other.login &&
        matches(other.mac, other.phone, other.identity, other.box, other.signer)
}

/** No worker, reconnect, registration, or plaintext fallback. The review's caller must
 * still authorize the same recipient before signing, sending or checking an outcome. */
internal class ChiefMailboxAttempt(
    private val binding: ChiefMailboxBinding, private val thread: String, private val text: String,
    private val createdAt: Long,
) {
    @Volatile private var delivery: ChiefMailboxDelivery? = null
    val attempted get() = delivery?.attempted == true

    suspend fun submit(service: IdentityService, authorized: (write: Boolean) -> Boolean): ChiefMailboxStatus = identityIO {
        val account = service.cachedSession() ?: return@identityIO ChiefMailboxStatus.INVALID
        if (account.text("sessionId") != binding.login || service.phoneId(account) != binding.phone) {
            return@identityIO ChiefMailboxStatus.INVALID
        }
        val proof = IdentityProof(service.app, account.getString("id"), binding.phone, binding.mac)
        suspend fun current(write: Boolean): Boolean {
            if (write && System.currentTimeMillis() / 1000 !in createdAt..(createdAt + 535)) return false
            if (service.sessionExpired.value || !binding.unchanged(proof.chiefMailboxBinding(binding.login))) return false
            val active = service.cachedSession() ?: return false
            if (active.text("sessionId") != binding.login || active.text("id") != account.text("id") ||
                service.phoneId(active) != binding.phone) return false
            return withContext(Dispatchers.Main.immediate) { authorized(write) }
        }
        if (!current(write = !attempted)) return@identityIO ChiefMailboxStatus.INVALID
        val item = synchronized(this@ChiefMailboxAttempt) {
            delivery ?: proof.sealChiefMailbox(binding, thread, text, createdAt).also { delivery = it }
        }
        item.submit({ current(write = !item.attempted) }) { path, body ->
            val method = if (body == null) "GET" else "POST"
            // Recheck after refresh too. A suspended authentication request must never
            // resume a write after logout, a key reset or dismissal of the review.
            suspend fun call(session: JSONObject): IdentityReply {
                if (session.text("sessionId") != binding.login || !current(write = body != null)) {
                    throw MailboxAuthorityLost()
                }
                currentCoroutineContext().ensureActive()
                return IdentityHttp.call(IdentityServer.MOBILE, path, method, session, body, timeout = 5_000)
            }
            val session = service.session()
            val first = call(session)
            if (first.status == 401 && current(write = body != null)) call(service.refreshed(session)) else first
        }
    }
}
