package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class StreamRtcSignalingTest {
    private val push = JSONObject().put("role", "viewer").put("scope", "view")
        .put("sessionId", "s1").put("signalURL", "wss://hub.example/v1/sessions/s1/ws")
        .put("peer", JSONObject().put("signingKey", "peer-key")).put("ticket", "header.payload.sig")

    private val claims = JSONObject().put("sessionID", "s1").put("role", "viewer")
        .put("scope", "view").put("peerKey", "peer-key").put("expires", 20)
    private val socketUrl = "wss://hub.example/v1/sessions/s1/ws?ticket=header.payload.sig"

    private fun fixture() = StreamRtcSignaling(push) { op, payload ->
        assertEquals("screen_ticket_open", op)
        val request = JSONObject(payload)
        assertEquals("peer-key", request.getString("expectedPeerKey"))
        assertEquals(push.getString("ticket"), request.getString("jws"))
        assertEquals(push.getString("signalURL"), request.getString("signalUrl"))
        JSONObject().put("ticket", claims).put("socketUrl", socketUrl).put("helloPeerPresent", true).toString()
    }

    @Test fun ticketBoundToApprovedSessionAndPeer() {
        assertEquals(socketUrl, fixture().socket(19000))
        assertThrows(StreamHubError::class.java) { fixture().socket(20000) }
        for ((field, invalid) in listOf("scope" to "full", "role" to "host",
            "peerKey" to "different", "sessionID" to "s2")) {
            val original = claims.getString(field)
            claims.put(field, invalid)
            assertThrows(StreamHubError::class.java) { fixture().socket(19000) }
            claims.put(field, original)
        }
    }

    @Test fun rejectWrongSocketBeforeSigning() {
        for (endpoint in listOf("ws://hub.example/v1/sessions/s1/ws",
            "wss://hub.example/v1/sessions/s2/ws", "wss://hub.example/v1/sessions/s1/ws?ticket=extra",
            "wss://id@hub.example/v1/sessions/s1/ws")) {
            push.put("signalURL", endpoint)
            assertThrows(StreamHubError::class.java) { fixture().socket(19000) }
        }
    }

    @Test fun unsignedOrForgedAnswerIsNeverPassedToTheDecoder() {
        val rule = StreamRtcSignaling(push) { op, payload ->
            assertEquals("screen_ticket_receive", op)
            assertEquals("forged", JSONObject(payload).getString("text"))
            """{"error":"fingerprint mismatch","inbound":{"type":"answer","sdp":"forged"}}"""
        }
        assertThrows(StreamHubError::class.java) { rule.receive("forged") }
    }

    @Test fun signOnlyRustFingerprintAndForwardRustFrame() {
        val rule = StreamRtcSignaling(push) { op, payload ->
            val body = JSONObject(payload)
            when (op) {
                "screen_ticket_signing_message" -> {
                    assertEquals("test-sdp", body.getString("sdp"))
                    """{"message":"canonical-fingerprint"}"""
                }
                "screen_ticket_outbound" -> {
                    assertEquals("test-signature", body.getString("fpSig"))
                    assertEquals("offer", body.getJSONObject("signal").getString("type"))
                    assertEquals("test-sdp", body.getJSONObject("signal").getString("sdp"))
                    """{"text":"offer-frame"}"""
                }
                else -> error("Unexpected operation")
            }
        }
        assertEquals("offer-frame", rule.offer("test-sdp") {
            assertArrayEquals("canonical-fingerprint".toByteArray(), it)
            "test-signature"
        })
    }
}
