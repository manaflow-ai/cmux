package dev.cmux.android

import java.security.KeyPairGenerator
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WorkspaceMacStartWireTest {
    // Use the same fixture as MacWakeTests.swift. The private part is generated in memory for this test.
    private val mac = "11111111-2222-3333-4444-555555555555"
    private val phone = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"

    @Test fun wakeMatchesThePairedIdentityProofAndIosVector() {
        val wake = MacWake(mac, phone, 1_733_300_000_123L, "ab".repeat(16))
        val expected = "cmux-mobile wake v1\n11111111-2222-3333-4444-555555555555\n" +
            "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\n1733300000123\n" + "ab".repeat(16)
        assertArrayEquals(expected.encodeToByteArray(), wake.message)
        assertTrue(PairProof.isWake(wake.message, mac, phone))
        assertFalse(PairProof.isWake(wake.message, "different", phone))
        assertFalse(PairProof.isWake(wake.message, mac, "another"))
        val keys = KeyPairGenerator.getInstance("EC").run {
            initialize(ECGenParameterSpec("secp256r1"))
            generateKeyPair()
        }
        val signature = PairProof.sign(keys, wake.message)
        val body = wake.body(signature)
        assertEquals(4, body.length())
        assertEquals(phone.lowercase(), body.getString("phoneDeviceId"))
        assertEquals(1_733_300_000_123L, body.getLong("issuedAtMs"))
        assertEquals("ab".repeat(16), body.getString("nonce"))
        val hex = body.getString("signature")
        assertTrue(hex.matches(Regex("[0-9a-f]{128}")))
        val raw = hex.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        val verified = Signature.getInstance("SHA256withECDSA").run {
            initVerify(keys.public)
            update(expected.encodeToByteArray())
            verify(PairProof.derSignature(raw))
        }
        assertTrue(verified)
    }

    @Test fun newNonceForEachSendAndNoAmbiguousTarget() {
        val first = MacWake(mac, phone, 30L)
        val second = MacWake(mac, phone, 30L)
        assertFalse(first.message.contentEquals(second.message))
        assertThrows(IllegalArgumentException::class.java) { MacWake("invalid/target", phone) }
        assertThrows(IllegalArgumentException::class.java) { MacWake(mac, "$phone\n") }
        assertThrows(IllegalArgumentException::class.java) { first.body(ByteArray(63)) }
    }

    @Test fun acknowledgementsDontConfirmPresenceAndRefusalsDistinguishMissingHelper() {
        for (status in listOf("starting", "sent", "running")) {
            assertNull(macWakeResult(200, JSONObject().put("result", status)))
        }
        val refused = JSONObject().put("result", "refused")
        assertEquals(MacWakeFailure.NOT_PAIRED, macWakeResult(200, refused.put("reason", "not_paired")))
        assertEquals(MacWakeFailure.REFUSED, macWakeResult(200, refused.put("reason", "stale")))
        assertEquals(MacWakeFailure.REFUSED, macWakeResult(404, JSONObject()))
        assertEquals(MacWakeFailure.RATE_LIMITED, macWakeResult(429, JSONObject()))
        assertEquals(MacWakeFailure.UNAVAILABLE, macWakeResult(409, JSONObject()))
        assertEquals(MacWakeFailure.UNREACHABLE, macWakeResult(503, JSONObject()))
    }

    @Test fun offlineStatusAndLastSeenAreComposedOnce() {
        val at = "2026-12-04T23:00:00Z"
        val now = java.time.Instant.parse(at).toEpochMilli()
        assertEquals("Asleep · Last seen 5m ago", workspaceMacPresence("Studio", "sleep", at, now + 300_000))
        assertEquals("Last seen just now", workspaceMacPresence("Studio", null, at, now))
        assertEquals("Signed out", workspaceMacPresence("Studio", "signed_out", null, now))
        assertEquals("Offline", workspaceMacPresence("Studio", null, "malformed", now))
    }
}
