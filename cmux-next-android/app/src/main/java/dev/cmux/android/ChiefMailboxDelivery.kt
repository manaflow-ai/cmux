package dev.cmux.android

import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject

internal class MailboxAuthorityLost : Exception()

internal enum class ChiefMailboxStatus { APPLIED, REJECTED, UNCONFIRMED, EXPIRED, UNAVAILABLE, INVALID }

/** A single confirmed text reply. Once a POST could have reached the service the only
 * permitted action is checking the same UUID. Closing this review destroys the draft. */
internal class ChiefMailboxDelivery(
    private val reply: NotificationMailbox,
    private val identity: String,
    private val sealed: String,
    private val now: () -> Long = { System.currentTimeMillis() / 1000 },
    private val pause: suspend (Long) -> Unit = { delay(it) },
) {
    private val gate = Mutex()
    private var settled: ChiefMailboxStatus? = null
    @Volatile var attempted = false
        private set

    init {
        require(reply.kind == "chief" && reply.conversationId != null && reply.sessionId == null &&
            reply.tabId == null && reply.notificationId == null)
        for (id in listOf(reply.mac, reply.phone, reply.id)) require(UUID.fromString(id).toString() == id)
        require(sealed.length in 1..16_384 && sealed.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it == '-' || it == '_' })
    }

    private fun verdict(json: JSONObject): ChiefMailboxStatus? {
        val state = json.text("state") ?: return null
        if (state == "expired") return ChiefMailboxStatus.EXPIRED.takeIf { now() >= reply.createdAt + 540 }
        val reason = json.opt("reason") as? String
        if (reason != null && reason.length > 512) return null
        return when (reply.verifiedOutcome(state, reason, json.text("sig"), identity)) {
            true -> ChiefMailboxStatus.APPLIED
            false -> ChiefMailboxStatus.REJECTED
            null -> null
        }
    }

    suspend fun submit(
        valid: suspend () -> Boolean,
        request: suspend (path: String, body: JSONObject?) -> IdentityReply,
    ): ChiefMailboxStatus = gate.withLock {
        fun finish(value: ChiefMailboxStatus): ChiefMailboxStatus = value.also { settled = it }
        suspend fun exchange(path: String, body: JSONObject?): IdentityReply? = try {
            request(path, body)
        } catch (_: MailboxAuthorityLost) {
            finish(ChiefMailboxStatus.INVALID)
            null
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Exception) {
            // Delivery is ambiguous after a lost response, including a timeout.
            null
        }
        if (!valid()) return@withLock finish(ChiefMailboxStatus.INVALID)
        settled?.let { return@withLock it }
        val path = "/v1/devices/" + reply.mac + "/mailbox"
        if (!attempted) {
            if (now() !in reply.createdAt..(reply.createdAt + 535)) return@withLock finish(ChiefMailboxStatus.EXPIRED)
            val body = JSONObject().put("id", reply.id).put("from", reply.phone).put("sealed", sealed)
            attempted = true
            val response = exchange(path, body)
            if (settled == ChiefMailboxStatus.INVALID || !valid()) return@withLock finish(ChiefMailboxStatus.INVALID)
            // A conflict may be a previous copy. Neither that nor a socket receipt proves delivery.
            if (response != null && response.status in 400..499 && response.status != 409) {
                return@withLock finish(ChiefMailboxStatus.UNAVAILABLE)
            }
        }
        for (ms in listOf(1_000L, 2_000L, 4_000L, 8_000L)) {
            pause(ms)
            if (settled == ChiefMailboxStatus.INVALID || !valid()) return@withLock finish(ChiefMailboxStatus.INVALID)
            val result = exchange(path + "/" + reply.id, null)
            if (settled == ChiefMailboxStatus.INVALID || !valid()) return@withLock finish(ChiefMailboxStatus.INVALID)
            if (result == null || result.status != 200) continue
            verdict(result.json)?.let { return@withLock finish(it) }
        }
        ChiefMailboxStatus.UNCONFIRMED
    }
}
