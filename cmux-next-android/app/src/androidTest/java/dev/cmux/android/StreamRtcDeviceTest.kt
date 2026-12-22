package dev.cmux.android

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.security.KeyPairGenerator
import java.security.spec.ECGenParameterSpec
import java.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.webrtc.MediaStreamTrack

@RunWith(AndroidJUnit4::class)
class StreamRtcDeviceTest {
    @Test fun bundledWebRtcOpensAndReleasesTheDecoderOnReconnect() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        runBlocking(Dispatchers.Main.immediate) {
            repeat(2) {
                RtcAdapter(instrumentation.targetContext).use { adapter ->
                    val kind = MediaStreamTrack.MediaType.MEDIA_TYPE_VIDEO
                    val codecs = adapter.factory.getRtpReceiverCapabilities(kind).codecs
                    assertTrue(codecs.any { it.name in setOf("VP8", "VP9", "H264", "AV1") })
                }
            }
        }
    }

    /** Synthetic peers only. Nothing is registered, saved, or sent to any endpoint. */
    @Test fun rustValidatesTheRemoteFingerprintBeforeMedia() {
        LinkTransport.init(InstrumentationRegistry.getInstrumentation().targetContext)
        val host = KeyPairGenerator.getInstance("EC").apply {
            initialize(ECGenParameterSpec("secp256r1"))
        }.generateKeyPair()
        val key = StreamHubIdentityWire.publicKey(host.public)
        val payload = JSONObject().put("sid", "s1").put("role", "viewer")
            .put("peerKey", key).put("scope", "view").put("exp", 60)
        val encoded = Base64.getUrlEncoder().withoutPadding().encodeToString(payload.toString().toByteArray())
        val push = JSONObject().put("ticket", "h.$encoded.s").put("role", "viewer")
            .put("scope", "view").put("sessionId", "s1").put("signalURL", "wss://hub.example/v1/sessions/s1/ws")
            .put("peer", JSONObject().put("signingKey", key))
        val signaling = StreamRtcSignaling(push)
        assertTrue(signaling.socket(1000).startsWith("wss://hub.example/v1/sessions/s1/ws?ticket="))
        val sdp = "v=0\r\na=fingerprint:sha-256 AB:CD\r\n"
        val offer = JSONObject(signaling.offer(sdp) { bytes ->
            assertEquals("s1|viewer|sha-256 AB:CD", String(bytes))
            "test-signature"
        })
        assertEquals("test-signature", offer.getString("fpSig"))
        val raw = PairProof.sign(host, "s1|host|sha-256 AB:CD".toByteArray())
        val answer = JSONObject().put("type", "answer").put("sdp", sdp)
            .put("fpSig", Base64.getEncoder().encodeToString(raw))
        assertEquals(sdp, signaling.receive(answer.toString())?.getString("sdp"))
        answer.put("sdp", sdp.replace("AB:CD", "CD:EF"))
        val problem = runCatching { signaling.receive(answer.toString()) }.exceptionOrNull()
        assertTrue(problem is StreamHubError && problem.code == "invalid_signal")
    }
}
