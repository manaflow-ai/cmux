package dev.cmux.android

import androidx.test.ext.junit.runners.AndroidJUnit4
import java.security.MessageDigest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.cmux_mobile_link_ffi.approvalDigest

@RunWith(AndroidJUnit4::class)
class IdentityApprovalDeviceTest {
    @Test fun swiftFixturesCrossThePackagedRustLibrary() {
        val answers = """{"codex":{"answers":["é"]},"a\"b":["x\ny","\u0001"],"Which?":"B"}"""
        assertEquals("44ba30ad88bf4d244b42c361e7ba2a97441780fce0cdfd2a175df95d6e2d6fc8", approvalDigest(answers))
        assertEquals("", approvalDigest("null"))
        assertNull(approvalDigest("{"))
        val payload = PairProof.phoneMessage("mac-1", "phone-1", "n0", "04aa", "04bb")
        assertEquals(
            "9b706236232d90e6548bf7de5c624845d5209a65bb08dba15e4561b85fd26ae2",
            PairProof.hex(MessageDigest.getInstance("SHA-256").digest(payload)),
        )
    }

    @Test fun signedQuestionFieldsMatchTheRustHost() {
        val answer = """{"selections":{"q1":["b","a"]},"note":"ok"}"""
        val proof = IdentityApproval.chief(
            "mac-1", "phone-1", "conv_A", "msg_B", 2, "n0n0n0n0n0n0n0n0",
            1_800_000_000L, requireNotNull(approvalDigest(answer)),
        )
        assertEquals(
            "efdb94cfaf0c3176d7286d56d9f43b3bc0320bfec0fa026689e51f3a3074b6fb",
            PairProof.hex(MessageDigest.getInstance("SHA-256").digest(proof.fields.encode())),
        )
    }
}
