package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ChiefCallWebRtcTransportTest {
    @Test fun apiFailuresAreBodyFreeAndStable() {
        assertEquals("invalid_api_key", chiefCallHttpErrorCode(401))
        assertEquals("model_not_found", chiefCallHttpErrorCode(403))
        assertEquals("model_not_found", chiefCallHttpErrorCode(404))
        assertEquals("rate_limit_exceeded", chiefCallHttpErrorCode(429))
        assertEquals("server", chiefCallHttpErrorCode(503))
        assertEquals("refused", chiefCallHttpErrorCode(400))
    }

    @Test fun answerRequiresAnSdpVLine() {
        assertEquals("v=0\r\n", chiefCallAnswerOrNull("v=0\r\n"))
        assertNull(chiefCallAnswerOrNull("{\"error\":\"bad\"}"))
        assertNull(chiefCallAnswerOrNull(" v=0"))
    }

    @Test fun sessionConfigAddsModelWithoutMutatingCallerOrWrappingEvent() {
        val original = JSONObject().put("type", "realtime")
            .put("audio", JSONObject().put("output", JSONObject().put("voice", "marin")))
        val config = chiefCallSessionConfig(original, "gpt-realtime-2.1")
        assertEquals("realtime", config.getString("type"))
        assertEquals("gpt-realtime-2.1", config.getString("model"))
        assertNull(original.optString("model").takeIf { it.isNotEmpty() })
        assertNull(config.optJSONObject("session"))
        assertEquals("marin", config.getJSONObject("audio").getJSONObject("output").getString("voice"))
    }

    @Test fun transportErrorDoesNotCarryRemoteResponseText() {
        val error = ChiefCallTransportError("invalid_api_key")
        assertEquals("invalid_api_key", error.code)
        assertEquals("invalid_api_key", error.message)
    }
}
