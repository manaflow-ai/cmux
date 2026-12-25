package dev.cmux.android

import java.io.File
import java.math.BigInteger
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECPrivateKeySpec
import java.util.Base64
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** Consume the synthetic Mac-host fixture also exercised by iOS PushSealTests.swift. */
class PushSealTest {
    private val vector by lazy {
        val file = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
            .map { it.resolve("cmux-next-ios/rust/crates/cmux-mobile-host/tests/fixtures/seal-vectors.json") }
            .first { it.isFile }
        JSONObject(file.readText())
    }
    private val mac get() = vector.getString("mac")
    private val phone get() = vector.getString("phone")

    private fun fixturePair(name: String): KeyPair {
        val key = PushSeal.publicKey(vector.getString(name + "Key")) as ECPublicKey
        val scalar = BigInteger(vector.getString(name + "Scalar"), 16)
        return KeyPair(key, KeyFactory.getInstance("EC").generatePrivate(ECPrivateKeySpec(scalar, key.params)))
    }

    private fun pair() = KeyPairGenerator.getInstance("EC").run {
        initialize(ECGenParameterSpec("secp256r1"))
        generateKeyPair()
    }

    @Test fun authenticatedMacPushMatchesSharedVector() {
        val push = vector.getJSONObject("push")
        val event = push.getString("eventId")
        val box = push.getString("box")
        val context = PushSeal.pushContext(mac, phone, event, ::testApprovalBytes)
        assertEquals(push.getString("context"), PairProof.hex(context))
        val message = approvalFields("cmux-mobile-push-v1", mac, phone, event, box).encode(::testApprovalBytes)
        assertEquals(push.getString("signatureMessage"), PairProof.hex(message))
        val pinned = vector.getString("macIdentityKey")
        val signature = push.getString("signature")
        assertTrue(PushSeal.verify(pinned, signature, message))
        assertFalse(PushSeal.verify(pinned, signature, message + byteArrayOf(0)))
        assertFalse(PushSeal.verify(vector.getString("phoneIdentityKey"), signature, message))
        assertFalse(PushSeal.verify(pinned, "00".repeat(64), message))
        assertFalse(PushSeal.verify(pinned, signature.dropLast(1), message))
        assertArrayEquals(push.getString("plaintext").toByteArray(), PushSeal.open(box, fixturePair("phonePush"), context))
    }

    @Test fun replyOpensUnderTheMacBoxKeyAndChecksTheSignedPlaintextDigest() {
        val reply = vector.getJSONObject("reply")
        val context = PushSeal.replyContext(mac, phone, reply.getString("id"), ::testApprovalBytes)
        assertEquals(reply.getString("context"), PairProof.hex(context))
        val plaintext = PushSeal.open(reply.getString("box"), fixturePair("macBox"), context)
        assertArrayEquals(reply.getString("plaintext").toByteArray(), plaintext)
        val signature = JSONObject(plaintext.decodeToString()).getString("sig")
        val message = approvalFields("cmux-mobile-reply-v1", mac, phone, reply.getString("digest"))
            .encode(::testApprovalBytes)
        assertEquals(reply.getString("signatureMessage"), PairProof.hex(message))
        assertTrue(PushSeal.verify(vector.getString("phoneIdentityKey"), signature, message))
    }

    @Test fun freshSealsUseFreshNoncesAndRejectChangedContextsKeysAndTags() {
        val recipient = pair()
        val to = PairProof.point(recipient)
        val context = PushSeal.replyContext(mac, phone, "reply-1", ::testApprovalBytes)
        val text = "Reply on this device".toByteArray()
        val box = PushSeal.seal(text, to, context)
        val wire = Base64.getUrlDecoder().decode(box)
        assertTrue(box.none { it in "+/=" })
        assertEquals(94 + text.size, wire.size)
        assertEquals(1.toByte(), wire.first())
        assertArrayEquals(text, PushSeal.open(box, recipient, context))
        assertNotEquals(box, PushSeal.seal(text, to, context))
        assertThrows(Exception::class.java) { PushSeal.open(box, pair(), context) }
        val changed = PushSeal.replyContext(mac, phone, "reply-2", ::testApprovalBytes)
        assertThrows(Exception::class.java) { PushSeal.open(box, recipient, changed) }
        for (offset in listOf(0, 1, 66, 78, wire.lastIndex)) {
            val bad = wire.copyOf()
            bad[offset] = (bad[offset].toInt() xor 1).toByte()
            assertThrows(Exception::class.java) {
                PushSeal.open(Base64.getUrlEncoder().withoutPadding().encodeToString(bad), recipient, context)
            }
        }
    }

    @Test fun malformedPointsAndOversizedBoxesAreRejected() {
        val recipient = pair()
        val to = PairProof.point(recipient)
        val context = PushSeal.pushContext(mac, phone, "event", ::testApprovalBytes)
        for (key in listOf("04", "04" + "00".repeat(64), "04" + "ff".repeat(64), "02" + to.drop(2), "z".repeat(130))) {
            assertThrows(IllegalArgumentException::class.java) { PushSeal.publicKey(key) }
        }
        for (box in listOf("", "AQ", "not+base64", "A".repeat(16_385))) {
            assertThrows(IllegalArgumentException::class.java) { PushSeal.open(box, recipient, context) }
        }
        assertThrows(IllegalArgumentException::class.java) { PushSeal.seal(ByteArray(12_195), to, context) }
        assertEquals(16_384, PushSeal.seal(ByteArray(12_194), to, context).length)
        assertThrows(IllegalArgumentException::class.java) {
            PushSeal.replyContext(mac, phone, "part\u0000other", ::testApprovalBytes)
        }
    }
}
