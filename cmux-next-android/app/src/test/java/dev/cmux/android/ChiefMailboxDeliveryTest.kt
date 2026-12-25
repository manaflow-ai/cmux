package dev.cmux.android

import java.io.IOException
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.spec.ECGenParameterSpec
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ChiefMailboxDeliveryTest {
    private fun pair() = KeyPairGenerator.getInstance("EC").run {
        initialize(ECGenParameterSpec("secp256r1"))
        generateKeyPair()
    }

    private val mac = UUID.randomUUID().toString()
    private val phone = UUID.randomUUID().toString()
    private val signer = pair()
    private val start = 1_800_000_000L
    private val reply = NotificationMailbox(
        mac, phone, "chief", "private text", conversationId = "thread", createdAt = start,
        encoder = ::testApprovalBytes,
    )
    private val ciphertext = PushSeal.seal(
        reply.text.toByteArray(), PairProof.point(pair()), PushSeal.replyContext(mac, phone, reply.id, ::testApprovalBytes),
    )
    private val endpoint = "/v1/devices/$mac/mailbox"
    private var now = start
    private var valid = true
    private var posts = 0
    private var gets = 0
    private val pauses = mutableListOf<Long>()

    private fun delivery(afterDelay: () -> Unit = {}) =
        ChiefMailboxDelivery(reply, PairProof.point(signer), ciphertext, { now }) {
            pauses += it
            now += it / 1000
            afterDelay()
        }

    private fun ack(
        applied: Boolean = true,
        reason: String = "",
        key: KeyPair = signer,
        id: String = reply.id,
    ): JSONObject {
        val message = testApprovalBytes("cmux-mobile-mailbox-ack-v1", listOf(mac, id, if (applied) "1" else "0", reason))
        return JSONObject().put("state", if (applied) "applied" else "rejected")
            .put("reason", reason).put("sig", PairProof.hex(PairProof.sign(key, message)))
    }

    private suspend fun send(
        delivery: ChiefMailboxDelivery,
        post: () -> IdentityReply = { IdentityReply(200, JSONObject().put("delivered", true), null) },
        get: () -> JSONObject = { ack() },
    ): ChiefMailboxStatus = delivery.submit({ valid }) { path, body ->
        if (body != null) {
            posts++
            assertEquals(endpoint, path)
            assertEquals(setOf("id", "from", "sealed"), body.keys().asSequence().toSet())
            assertEquals(reply.id, body.getString("id"))
            assertEquals(phone, body.getString("from"))
            assertEquals(ciphertext, body.getString("sealed"))
            post()
        } else {
            gets++
            assertEquals("$endpoint/${reply.id}", path)
            IdentityReply(200, get(), null)
        }
    }

    @Test fun aServerReceiptDoesNotConfirmAnUnsignedReply() = runBlocking {
        val delivery = delivery()
        val result = send(delivery) {
            when (gets) {
                1 -> JSONObject().put("state", "applied")
                2 -> ack(key = pair())
                3 -> ack(id = UUID.randomUUID().toString())
                else -> ack(false, "expired").put("reason", "declined")
            }
        }
        assertEquals(ChiefMailboxStatus.UNCONFIRMED, result)
        assertEquals(listOf(1000L, 2000L, 4000L, 8000L), pauses)
        assertEquals(4, gets)
        assertEquals(1, posts)
        // A later check may confirm the original id. It must not submit again.
        assertEquals(ChiefMailboxStatus.APPLIED, send(delivery))
        assertEquals(5, gets)
        assertEquals(1, posts)
    }

    @Test fun aVerifiedRejectionStopsPolling() = runBlocking {
        val result = send(delivery()) { ack(false, "expired") }
        assertEquals(ChiefMailboxStatus.REJECTED, result)
        assertEquals(1, posts)
        assertEquals(1, gets)
        assertEquals(listOf(1000L), pauses)
    }

    @Test fun ambiguousPostsOnlyCheckTheOriginalReply() = runBlocking {
        for (status in listOf(409, 503, null)) {
            val delivery = delivery()
            val submitted = posts
            val fetched = gets
            val result = send(delivery, post = {
                if (status == null) throw IOException("Simulated response loss")
                IdentityReply(status, JSONObject(), null)
            }) { JSONObject().put("state", "queued") }
            assertEquals(ChiefMailboxStatus.UNCONFIRMED, result)
            assertEquals(fetched + 4, gets)
            assertEquals(ChiefMailboxStatus.APPLIED, send(delivery))
            assertEquals(submitted + 1, posts)
            assertEquals(fetched + 5, gets)
        }
    }

    @Test fun fewerThanFiveSecondsRemainingPreventsTheInitialWrite() = runBlocking {
        now = start + 536
        assertEquals(ChiefMailboxStatus.EXPIRED, send(delivery()))
        assertEquals(0, posts)
        assertEquals(0, gets)
        assertTrue(pauses.isEmpty())
    }

    @Test fun cancellationAfterWritingNeverRepeatsTheWrite() = runBlocking {
        val delivery = delivery()
        try {
            send(delivery, post = { throw CancellationException("Interrupted after submission") })
            fail("Cancellation must reach the caller")
        } catch (_: CancellationException) {
            assertEquals(1, posts)
            assertEquals(0, gets)
        }
        assertEquals(ChiefMailboxStatus.APPLIED, send(delivery))
        assertEquals(1, posts)
        assertEquals(1, gets)
    }

    @Test fun revokedAuthorityWhileReadingDiscardsEvenAValidSignature() = runBlocking {
        val result = send(delivery()) {
            valid = false
            ack()
        }
        assertEquals(ChiefMailboxStatus.INVALID, result)
        assertEquals(1, gets)
    }

    @Test fun unsupportedTargetsCannotBeSubmitted() {
        val invalid = listOf(
            NotificationMailbox(mac, phone, "completed", "hello", sessionId = "session"),
            NotificationMailbox(mac, phone, "chief", "hello", sessionId = "s", conversationId = "thread"),
            NotificationMailbox("a/b", phone, "chief", "hello", conversationId = "thread"),
            NotificationMailbox(mac, "AAAAAAAA-0000-4000-8000-000000000000", "chief", "hello", conversationId = "thread"),
        )
        for (item in invalid) {
            assertThrows(IllegalArgumentException::class.java) {
                ChiefMailboxDelivery(item, PairProof.point(signer), ciphertext)
            }
        }
    }

    @Test fun invalidAuthorityPreventsTheInitialWrite() = runBlocking {
        valid = false
        assertEquals(ChiefMailboxStatus.INVALID, send(delivery()))
        assertEquals(0, posts)
        assertEquals(0, gets)
    }

    @Test fun revokedAuthorityAfterPostingSuppressesPolling() = runBlocking {
        val result = send(delivery(), post = {
            valid = false
            IdentityReply(200, JSONObject().put("queued", true), null)
        })
        assertEquals(ChiefMailboxStatus.INVALID, result)
        assertEquals(1, posts)
        assertEquals(0, gets)
    }

    @Test fun revokedAuthorityWhileWaitingSuppressesTheNextRead() = runBlocking {
        val result = send(delivery { valid = false })
        assertEquals(ChiefMailboxStatus.INVALID, result)
        assertEquals(1, posts)
        assertEquals(0, gets)
        assertEquals(listOf(1000L), pauses)
    }

    @Test fun offlineRequiresTheSamePreviouslyConnectedChiefAndAnOfflineDevice() {
        val allowed = mutableListOf<List<Any?>>()
        val links: List<LiveStatus?> = listOf(null, *LiveStatus.values())
        for (online in listOf(false, true, null)) {
            for (link in links) {
                for (state in ChiefState.values()) {
                    for (queue in listOf(false, true)) {
                        if (canOfferChiefMailbox(online, link, state, queue)) {
                            allowed.add(listOf(online, link, state, queue))
                        }
                    }
                }
            }
        }
        assertEquals(listOf(listOf(false, LiveStatus.OFFLINE, ChiefState.OFFLINE, true)), allowed)
    }

    @Test fun thePairingSnapshotIncludesEveryIdentityAndTheLogin() {
        fun capture(
            login: String = "login", recipient: String = mac, sender: String = phone,
            identity: String = "identity", box: String = "box", signer: String = "signer",
        ) = ChiefMailboxBinding(login, recipient, sender, identity, box, signer)
        val original = capture()
        assertTrue(original.unchanged(capture()))
        for (changed in listOf(null, capture(login = "renewed"), capture(recipient = phone),
            capture(sender = mac), capture(identity = "new"), capture(box = "new"), capture(signer = "new"))) {
            assertFalse(original.unchanged(changed))
        }
    }

    @Test fun noMoreRequestsWhenAuthorityIsLostDuringTokenRefresh() = runBlocking {
        val item = delivery()
        assertEquals(ChiefMailboxStatus.INVALID, send(item, post = { throw MailboxAuthorityLost() }))
        assertEquals(ChiefMailboxStatus.INVALID, send(item))
        assertEquals(1, posts)
        assertEquals(0, gets)
    }

    @Test fun earlyUnsignedExpiryIsNotEvidenceOfFailure() = runBlocking {
        val item = delivery()
        fun expired() = JSONObject().put("state", "expired")
        assertEquals(ChiefMailboxStatus.UNCONFIRMED, send(item) { expired() })
        now = start + 540
        assertEquals(ChiefMailboxStatus.EXPIRED, send(item) { expired() })
        assertEquals(1, posts)
    }
}
