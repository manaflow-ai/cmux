package dev.cmux.android

import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

/** JUnit runs on the host without the Android shared library. The Rust binding's own
 * both_clients_hash_the_wire_form test covers the encoder and the JSON digest. */
internal fun testApprovalBytes(domain: String, fields: List<String>) =
    (listOf(domain) + fields).joinToString("\u0000").toByteArray()

class IdentityApprovalTest {
    private val mac = "9f1c2d3e-0000-4000-8000-000000000001"
    private val phone = "6a7b8c9d-0000-4000-8000-000000000002"
    private val nonce = "ab".repeat(32)
    private val choices = JSONArray()
        .put(JSONObject().put("optionId", "allow_once").put("kind", "allow_once"))
        .put(JSONObject().put("optionId", "always").put("kind", "allow_always"))
        .put(JSONObject().put("optionId", "no").put("kind", "reject_once"))
    private val tool = JSONObject().put("toolCallId", "toolu_01")
    private val pending = JSONObject().put("permissionId", "perm-7")
        .put("request", JSONObject().put("options", choices).put("toolCall", tool))
        .put("personInstance", "0123abcd").put("decisionNonce", nonce)
    private val info = JSONObject().put("sessionId", "sess-1").put("pending", JSONArray().put(pending))

    private fun agent(kind: String = "allow_once", local: String? = "0123abcd", digest: String = "") =
        IdentityApproval.agent(mac, phone, info, "perm-7", kind, local, digest, 1_760_000_000L)

    private fun sha256(approval: IdentityApproval) = PairProof.hex(
        MessageDigest.getInstance("SHA-256").digest(approval.fields.encode(::testApprovalBytes))
    )

    @Test fun matchesSwiftAgentDecisionAndAnswerVectors() {
        val approval = agent()!!
        assertEquals("3093d49d440c85bb9f357d0940a5bbd0e822c944fdfe650e9faae0b58afb6c2c", sha256(approval))
        val digest = "44ba30ad88bf4d244b42c361e7ba2a97441780fce0cdfd2a175df95d6e2d6fc8"
        assertEquals("764300d7c596ec827c3d7ffb2b8b5819816151589c5edce1feecd0937b125fe8", sha256(agent(digest = digest)!!))
        val meta = approval.meta(byteArrayOf(12, 11)).getJSONObject("acpmux")
        assertEquals(nonce, meta.getString("decisionNonce"))
        val decision = meta.getJSONObject("approverDecision")
        assertEquals(phone, decision.getString("approver"))
        assertEquals("0c0b", decision.getString("signature"))
        assertEquals(1_760_000_000L, decision.getLong("expiresAt"))
    }

    @Test fun neverSignsARejectedOrStaleOption() {
        assertNull(agent("no"))
        assertThrows(IdentityError::class.java) { agent("missing") }
        choices.put(choices.getJSONObject(0))
        assertThrows(IdentityError::class.java) { agent() }
        pending.remove("decisionNonce")
        assertThrows(IdentityError::class.java) { agent("always") }
    }

    @Test fun onlyOneTimePeerDecisionsAndNoModeChanges() {
        assertEquals("phone:db7667e21fe9:iphone-1", IdentityApproval.peerId("mac-device-1", "iphone-1"))
        val decision = agent(local = "another")!!
        val expected = listOf("0123abcd", decision.approver, "sess-1", "perm-7", "toolu_01", "allow_once", nonce, "1760000000", "")
        assertEquals(
            String(testApprovalBytes("acpmux-mac-approver-decision-v1", expected)),
            String(decision.fields.encode(::testApprovalBytes)),
        )
        assertThrows(IdentityError::class.java) { agent("always", "another") }
        tool.put("kind", "switch_mode")
        assertThrows(IdentityError::class.java) { agent(local = "another") }
        tool.remove("kind")
        tool.put("_meta", JSONObject().put("claude", JSONObject().put("tool", "ExitPlanMode")))
        assertThrows(IdentityError::class.java) { agent(local = "another") }
    }

    @Test fun matchesSwiftAndHostChiefVector() {
        val approval = IdentityApproval.chief(
            "mac-1", "phone-1", "conv_A", "msg_B", 2, "n0n0n0n0n0n0n0n0", 1_800_000_000L,
            "cb8e07eaf77edb7c15c3ceb327ec738655893099180928f4d3ce7d8958716d3e",
        )
        assertEquals("efdb94cfaf0c3176d7286d56d9f43b3bc0320bfec0fa026689e51f3a3074b6fb", sha256(approval))
        val proof = approval.chiefProof(byteArrayOf(0xab.toByte(), 1))
        assertEquals("phone-1", proof.getString("approver"))
        assertEquals("n0n0n0n0n0n0n0n0", proof.getString("nonce"))
        assertEquals("ab01", proof.getString("signature"))
        assertEquals(1_800_000_000L, proof.getLong("expiresAt"))
    }

    @Test fun cardProofBindsOneNonceAndIncludesNoEnteredText() {
        val decision = IdentityApproval.elevation(mac, phone, "s", "card", "inst", nonce, 123L)
        val expected = listOf("inst", mac, phone, "s", "card", "card_provide", nonce, "123", "")
        assertEquals(
            String(testApprovalBytes("acpmux-approver-decision-v1", expected)),
            String(decision.fields.encode(::testApprovalBytes)),
        )
        assertThrows(IllegalArgumentException::class.java) {
            IdentityApproval.elevation(mac, phone, "s", "card", "inst", "", 123L)
        }
    }
}
