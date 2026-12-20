package dev.cmux.android

import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class IdentityProofTest {
    @Test fun onlyTaggedDebugPackagesCarryTheNativePairingIdentity() {
        assertEquals("dev.cmux.android.tfeature_one", androidPairingBundleId("dev.cmux.android.tfeature_one", debug = true))
        assertNull(androidPairingBundleId("dev.cmux.android", debug = true))
        assertNull(androidPairingBundleId("dev.cmux.android.tfeature_one", debug = false))
        for (invalid in listOf(
            "dev.cmux.android.tfeature-one", "dev.cmux.android.tfeature__one", "dev.cmux.android.tFeature_one",
            "dev.cmux.android.tdev", "dev.cmux.android.tandroid_parity", "dev.cmux.mobile.tfeature_one",
        )) {
            assertNull(androidPairingBundleId(invalid, debug = true))
        }
    }

    private fun key(): KeyPair = KeyPairGenerator.getInstance("EC").run {
        initialize(ECGenParameterSpec("secp256r1"))
        generateKeyPair()
    }

    private val macKey = key()
    private val identity = key()
    private val approval = key()
    private val mac = "mac-1"
    private val phone = "phone-1"
    private val challenge = "ab".repeat(32)

    @Test fun challengeMatchesHostAndSwiftVector() {
        // cmux-mobile-host/src/pairing.rs::the_challenge_is_fixed
        val bytes = PairProof.phoneMessage(mac, phone, "n0", "04aa", "04bb", bytes = ::testApprovalBytes)
        assertEquals(
            "9b706236232d90e6548bf7de5c624845d5209a65bb08dba15e4561b85fd26ae2",
            PairProof.hex(MessageDigest.getInstance("SHA-256").digest(bytes))
        )
        assertThrows(IllegalArgumentException::class.java) {
            PairProof.phoneMessage(mac, "a\u0000b", "n0", "04aa", "04bb", bytes = ::testApprovalBytes)
        }
    }

    private inner class Host(
        val tamper: (JSONObject) -> Unit = {},
        val action: String = "pair",
        val outcome: JSONObject = JSONObject().put("ok", true),
        val expectedBundleId: String? = null,
    ) : IdentityChannel {
        val frames = ArrayDeque<JSONObject>()
        var closed = false
        var answered = false

        fun open(args: Map<String, String>): IdentityChannel {
            assertEquals(action, args["action"])
            assertEquals("phone", args["kind"])
            if (expectedBundleId == null) assertFalse(args.containsKey("bundleId"))
            else assertEquals(expectedBundleId, args["bundleId"])
            assertEquals(PairProof.point(identity), args["identityKey"])
            assertEquals(PairProof.point(approval), args["approvalKey"])
            assertNotEquals(args["identityKey"], args["approvalKey"])
            val proof = listOf("cmux-mobile-mac-identity-v1", mac, phone, args.getValue("macNonce"), challenge)
                .joinToString("\u0000").toByteArray()
            val frame = JSONObject().put("mac", mac).put("challenge", challenge)
                .put("macKey", PairProof.point(macKey))
                .put("macSignature", PairProof.hex(PairProof.sign(macKey, proof)))
            tamper(frame)
            frames.add(frame)
            return this
        }

        override suspend fun send(data: ByteArray) {
            val sig = JSONObject(String(data)).getString("signature")
            assertEquals(128, sig.length)
            val raw = sig.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
            val bytes = listOf(
                "cmux-mobile-link-auth-v1", mac, phone, challenge,
                PairProof.point(identity), PairProof.point(approval), action
            ).joinToString("\u0000").toByteArray()
            fun verifies(key: KeyPair) = Signature.getInstance("SHA256withECDSA").run {
                initVerify(key.public)
                update(bytes)
                verify(PairProof.derSignature(raw))
            }
            assertTrue(verifies(identity))
            assertFalse(verifies(approval))
            answered = true
            if (action == "pair") for (asked in listOf(false, false, true, true)) {
                frames.add(JSONObject().put("pending", true).put("asked", asked))
            }
            frames.add(outcome)
        }

        override suspend fun receive() = frames.removeFirst().toString().toByteArray()
        override suspend fun close() { closed = true }
    }

    @Test fun verifiesBothDirectionsAndWaitsForApproval() {
        for (pin in listOf(null, PairProof.point(macKey))) {
            val host = Host()
            val events = mutableListOf<Boolean>()
            val attempt = PairProof(mac, phone, identity, approval, pin, bytes = ::testApprovalBytes)
            runBlocking { attempt.exchange("Android", { events.add(it) }) { host.open(it) } }
            assertEquals(listOf(false, true), events)
            assertEquals(PairProof.point(macKey), attempt.provenKey)
            assertTrue(host.answered && host.closed)
        }
    }

    @Test fun taggedDebugIdentityIsForwardedWithoutChangingTheSignedPayload() {
        val host = Host(expectedBundleId = "dev.cmux.android.tfeature_one")
        val attempt = PairProof(mac, phone, identity, approval, null, bytes = ::testApprovalBytes)
        runBlocking {
            attempt.exchange("Android", {}, "dev.cmux.android.tfeature_one") { host.open(it) }
        }
        assertEquals(PairProof.point(macKey), attempt.provenKey)
    }

    @Test fun unpairBindsTheRemovalActionToTheSignedChallenge() {
        val host = Host(action = "unpair")
        val attempt = PairProof(mac, phone, identity, approval, PairProof.point(macKey), removing = true, bytes = ::testApprovalBytes)
        runBlocking { attempt.exchange("", { fail("Unexpected pairing request") }) { host.open(it) } }
        assertTrue(host.answered && host.closed)
    }

    private fun rejected(host: Host, pin: String? = null) {
        val attempt = PairProof(mac, phone, identity, approval, pin, bytes = ::testApprovalBytes)
        assertThrows(IdentityError::class.java) {
            runBlocking { attempt.exchange("Android", {}) { host.open(it) } }
        }
        assertTrue(host.closed)
        assertNull(attempt.provenKey)
    }

    @Test fun neverSignsForAnotherMacOrAnUnverifiedChallenge() {
        val attacks = listOf(
            Host(tamper = { it.put("mac", "another") }),
            Host(tamper = { it.put("challenge", "dc".repeat(32)) }),
            Host(tamper = { it.remove("macSignature") }),
            Host(tamper = { it.put("macSignature", "00".repeat(64)) }),
            Host(tamper = { it.put("macKey", "04") }),
            Host(tamper = { it.put("ok", true) }),
            Host(tamper = { it.put("proofVersion", "2") }),
        )
        for (host in attacks) {
            rejected(host)
            assertFalse(host.answered)
        }
        val changed = Host()
        rejected(changed, PairProof.point(key()))
        assertFalse(changed.answered)
    }

    @Test fun declinedAndAmbiguousRepliesNeverEstablishTrust() {
        for (result in listOf(
            JSONObject().put("ok", false),
            JSONObject().put("ok", "true"),
            JSONObject().put("ok", true).put("error", "denied"),
            JSONObject().put("ok", true).put("pending", true),
        )) {
            val host = Host(outcome = result)
            rejected(host)
            assertTrue(host.answered)
        }
    }
}
