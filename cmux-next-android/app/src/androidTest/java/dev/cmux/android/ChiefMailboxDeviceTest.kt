package dev.cmux.android

import android.os.Build
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.security.KeyPairGenerator
import java.security.spec.ECGenParameterSpec
import java.util.UUID
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.cmux_mobile_link_ffi.approvalDigest

/** Synthetic account, in-memory Mac and transport. Tests the real Keystore signer,
 * Rust canonical digest and pinned recipient without dialing or enrolling a device. */
@RunWith(AndroidJUnit4::class)
class ChiefMailboxDeviceTest {
    @Test fun onlyThePairedIdentityCanSignAnEncryptedChiefReply() = runBlocking {
        if (Build.VERSION.SDK_INT < 31) return@runBlocking
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        fun id() = UUID.randomUUID().toString()
        val mac = id()
        val phone = id()
        val proof = IdentityProof(app, "test-mailbox-" + id(), phone, mac)
        val generator = KeyPairGenerator.getInstance("EC").apply {
            initialize(ECGenParameterSpec("secp256r1"))
        }
        val macIdentity = generator.generateKeyPair()
        val box = generator.generateKeyPair()
        fun sign(bytes: ByteArray) = PairProof.hex(PairProof.sign(macIdentity, bytes))
        var phoneIdentity = ""
        var approval = ""
        try {
            proof.authenticate { args ->
                phoneIdentity = args.getValue("identityKey")
                approval = args.getValue("approvalKey")
                val challenge = "ab".repeat(32)
                val key = PairProof.point(box)
                val challengeBytes = approvalFields("cmux-mobile-mac-identity-v1",
                    mac, phone, args.getValue("macNonce"), challenge).encode()
                val boxBytes = approvalFields("cmux-mobile-mac-box-v1", mac, key).encode()
                val frame = JSONObject().put("mac", mac).put("challenge", challenge)
                    .put("macKey", PairProof.point(macIdentity)).put("macSignature", sign(challengeBytes))
                    .put("macBoxKey", key).put("macBoxSignature", sign(boxBytes))
                object : IdentityChannel {
                    var accepted = false
                    override suspend fun receive() = (if (accepted) JSONObject().put("ok", true) else frame)
                        .toString().toByteArray()
                    override suspend fun send(data: ByteArray) {
                        val response = JSONObject(data.decodeToString()).getString("signature")
                        val bytes = PairProof.phoneMessage(mac, phone, challenge, phoneIdentity, approval)
                        assertTrue(PushSeal.verify(phoneIdentity, response, bytes))
                        accepted = true
                    }
                    override suspend fun close() = Unit
                }
            }
            val login = id()
            val binding = checkNotNull(proof.chiefMailboxBinding(login))
            assertFalse(binding.unchanged(proof.chiefMailboxBinding(id())))
            val created = System.currentTimeMillis() / 1000
            val delivery = proof.sealChiefMailbox(binding, "thread", "Checking the tests", created)
            var item = ""
            val result = delivery.submit({ true }) { path, body ->
                if (body != null) {
                    item = body.getString("id")
                    assertEquals("/v1/devices/$mac/mailbox", path)
                    assertEquals(phone, body.getString("from"))
                    val bytes = PushSeal.open(body.getString("sealed"), box, PushSeal.replyContext(mac, phone, item))
                    val content = JSONObject(bytes.decodeToString())
                    val signature = content.remove("sig") as String
                    assertEquals("chief", content.getString("kind"))
                    assertEquals(item, content.getString("id"))
                    assertEquals("thread", content.getJSONObject("target").getString("conversationId"))
                    assertEquals("Checking the tests", content.getJSONObject("action").getString("text"))
                    val digest = checkNotNull(approvalDigest(content.toString()))
                    val signed = approvalFields("cmux-mobile-reply-v1", mac, phone, digest).encode()
                    assertTrue(PushSeal.verify(phoneIdentity, signature, signed))
                    assertFalse(PushSeal.verify(approval, signature, signed))
                    IdentityReply(200, JSONObject().put("queued", true), null)
                } else {
                    assertEquals("/v1/devices/$mac/mailbox/$item", path)
                    val ack = approvalFields("cmux-mobile-mailbox-ack-v1", mac, item, "1", "").encode()
                    IdentityReply(200, JSONObject().put("state", "applied").put("sig", sign(ack)), null)
                }
            }
            assertEquals(ChiefMailboxStatus.APPLIED, result)
            proof.resetKeys()
            assertNull(proof.chiefMailboxBinding(login))
            assertTrue(runCatching { proof.sealChiefMailbox(binding, "thread", "Expired", created) }.isFailure)
            assertFalse(proof.wasPaired())
        } finally {
            proof.forgetKeys()
        }
    }
}
