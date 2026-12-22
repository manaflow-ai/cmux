package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AgentElevationTest {
    private fun card() = JSONObject("""{"secretId":"card","personInstance":"daemon","decisionNonce":"nonce",
        "host":"Development Mac","argv":["tool","one argument","a'b"]}""")

    @Test fun onlySupportedChannelsCanRequestCards() {
        assertEquals(7, agentPageRequest("s").getJSONArray("kinds").length())
        val kinds = agentPageRequest("s", elevation = true).getJSONArray("kinds")
        assertEquals("elevation_request", kinds.getString(7))
        assertEquals("elevation_decision", kinds.getString(8))
    }

    @Test fun secretIsOneShotAndNeverPrinted() {
        val value = AgentPassword("fixture")
        assertFalse(value.toString().contains("fixture"))
        assertEquals("fixture", value.take())
        assertThrows(IllegalArgumentException::class.java) { value.take() }
    }

    @Test fun cardRequiresUnambiguousArgumentsAndADaemonBoundNonce() {
        val ask = requireNotNull(AgentElevation.from(card()))
        assertEquals("sudo tool 'one argument' 'a'\\''b'", ask.command)
        assertFalse(ask.toString().contains("nonce"))
        assertNull(AgentElevation.from(card().put("decisionNonce", "")))
        assertNull(AgentElevation.from(card().put("personInstance", "")))
        // argv is already decoded. A literal backslash is visible and quoted, a newline is not.
        val literal = card().put("argv", JSONArray().put("tool").put("test\\nother"))
        assertEquals("sudo tool 'test\\nother'", AgentElevation.from(literal)?.command)
        for (arg in listOf("test\nother", "test\rother", "test\tother", "test\u202Eother")) {
            assertNull(AgentElevation.from(card().put("argv", JSONArray().put("tool").put(arg))))
        }
    }

    @Test fun onlyAMatchingDecisionDismissesTheCurrentCard() {
        val records = AgentRecords()
        fun apply(kind: String, msg: JSONObject) {
            records.append(JSONObject().put("dir", "mux").put("kind", kind).put("msg", msg))
        }
        apply("elevation_request", card())
        assertNotNull(records.elevation)
        assertTrue(records.rows.isEmpty())
        apply("elevation_decision", JSONObject().put("secretId", "different"))
        assertNotNull(records.elevation)
        apply("elevation_decision", JSONObject().put("secretId", "card"))
        assertNull(records.elevation)
        assertFalse(records.busy)
    }
}
