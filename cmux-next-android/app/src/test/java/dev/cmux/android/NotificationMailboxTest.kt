package dev.cmux.android

import java.io.File
import java.math.BigInteger
import java.security.KeyFactory
import java.security.KeyPair
import java.security.MessageDigest
import java.security.interfaces.ECPublicKey
import java.security.spec.ECPrivateKeySpec
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class NotificationMailboxTest {
    // The same synthetic vector the iOS package and cmux-mobile-host use.
    private val vector by lazy {
        val source = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
            .map { it.resolve("cmux-next-ios/rust/crates/cmux-mobile-host/tests/fixtures/seal-vectors.json") }
            .first { it.isFile }
        JSONObject(source.readText())
    }
    private val mac get() = vector.getString("mac")
    private val phone get() = vector.getString("phone")
    private val identity get() = vector.getString("macIdentityKey")
    private val box get() = NotificationBox(vector.getString("macBoxKey"), vector.getString("macBoxSignature"))
    private val reply get() = vector.getJSONObject("reply")
    private val fixture get() = JSONObject(reply.getString("canonical"))

    private fun pair(name: String): KeyPair {
        val key = PushSeal.publicKey(vector.getString(name + "Key")) as ECPublicKey
        val scalar = BigInteger(vector.getString(name + "Scalar"), 16)
        return KeyPair(key, KeyFactory.getInstance("EC").generatePrivate(ECPrivateKeySpec(scalar, key.params)))
    }

    private fun mailbox() = NotificationMailbox(
        mac, phone, "completed", fixture.getJSONObject("action").getString("text"),
        sessionId = fixture.getJSONObject("target").getString("sessionId"), id = reply.getString("id"),
        createdAt = fixture.getLong("issuedAt"), nonce = fixture.getString("nonce"),
        lifetime = fixture.getLong("expiresAt") - fixture.getLong("issuedAt"),
        encoder = ::testApprovalBytes,
        digest = { json ->
            // Host-side JVM tests cannot load the Android native library. Confirm the exact
            // object passed to Rust, then hash the canonical bytes from its own fixture.
            assertTrue(JSONObject(json).similar(fixture))
            PairProof.hex(MessageDigest.getInstance("SHA-256").digest(reply.getString("canonical").toByteArray()))
        },
    )

    @Test fun sealsTheSharedTextReplyAndRetriesWithinItsOriginalLifetime() {
        val message = mailbox()
        val sender = pair("phoneIdentity")
        val recipient = pair("macBox")
        val deadline = fixture.getLong("expiresAt")
        for (now in listOf(message.createdAt, deadline - 5)) {
            val wire = message.sealed(box, identity, { bytes ->
                assertEquals(reply.getString("signatureMessage"), PairProof.hex(bytes))
                PairProof.sign(sender, bytes)
            }, now)
            val context = PushSeal.replyContext(mac, phone, message.id, ::testApprovalBytes)
            val opened = JSONObject(PushSeal.open(wire, recipient, context).decodeToString())
            val signature = opened.remove("sig") as String
            assertTrue(fixture.similar(opened))
            val bytes = testApprovalBytes("cmux-mobile-reply-v1", listOf(mac, phone, reply.getString("digest")))
            assertTrue(PushSeal.verify(PairProof.point(sender), signature, bytes))
        }
        assertThrows(IllegalArgumentException::class.java) {
            message.sealed(box, identity, { error("Expired reply was signed") }, deadline - 4)
        }
    }

    @Test fun rejectsRedirectedBoxesBeforeSigning() {
        val message = mailbox()
        val replacement = NotificationBox(vector.getString("phonePushKey"), box.signature)
        assertThrows(IllegalArgumentException::class.java) {
            message.sealed(replacement, identity, { error("Wrong recipient") }, message.createdAt)
        }
        assertThrows(IllegalArgumentException::class.java) {
            message.sealed(box, vector.getString("phoneIdentityKey"), { error("Wrong pin") }, message.createdAt)
        }
    }

    @Test fun validatesTextByteLengthAndTheTargetForEverySupportedKind() {
        NotificationMailbox(mac, phone, "chief", "é".repeat(2048), conversationId = "thread")
        NotificationMailbox(mac, phone, "terminal", "reply", tabId = "s14", notificationId = "18")
        NotificationMailbox(mac, phone, "failed", "reply", sessionId = "session")
        for (kind in listOf("permission", "question", "unknown", "chief", "terminal", "completed", "failed")) {
            assertThrows(IllegalArgumentException::class.java) { NotificationMailbox(mac, phone, kind, "reply") }
        }
        for (text in listOf("", "  ", "é".repeat(2049))) {
            assertThrows(IllegalArgumentException::class.java) {
                NotificationMailbox(mac, phone, "chief", text, conversationId = "thread")
            }
        }
        for (session in listOf("\u0000", "á".repeat(65), "")) {
            assertThrows(IllegalArgumentException::class.java) {
                NotificationMailbox(mac, phone, "completed", "reply", sessionId = session)
            }
        }
        assertThrows(IllegalArgumentException::class.java) {
            NotificationMailbox(mac, phone, "terminal", "reply", tabId = "14", notificationId = "18")
        }
        assertThrows(IllegalArgumentException::class.java) {
            NotificationMailbox(mac, phone, "terminal", "reply", tabId = "s14", notificationId = "-1")
        }
    }

    @Test fun onlyThePinnedMacCanConfirmAnOutcomeForThisReply() {
        val message = mailbox()
        fun ack(id: String, state: String, reason: String) = PairProof.hex(PairProof.sign(
            pair("macIdentity"), testApprovalBytes("cmux-mobile-mailbox-ack-v1", listOf(mac, id, state, reason)),
        ))
        val success = ack(message.id, "1", "")
        val rejected = ack(message.id, "0", "expired")
        assertEquals(true, message.verifiedOutcome("applied", null, success, identity))
        assertEquals(false, message.verifiedOutcome("rejected", "expired", rejected, identity))
        assertNull(message.verifiedOutcome("queued", null, success, identity))
        assertNull(message.verifiedOutcome("applied", null, rejected, identity))
        assertNull(message.verifiedOutcome("rejected", "refused", rejected, identity))
        assertNull(message.verifiedOutcome("applied", null, success, vector.getString("phoneIdentityKey")))
        assertNull(message.verifiedOutcome("applied", null, ack("other", "1", ""), identity))
        assertNull(message.verifiedOutcome("applied", null, null, identity))
    }
}
