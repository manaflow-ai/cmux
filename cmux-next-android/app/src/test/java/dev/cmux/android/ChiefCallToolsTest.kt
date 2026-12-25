package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ChiefCallToolsTest {
    @Test fun targetRemainsBoundToItsMacAndTeam() {
        val selected = ChiefCallTarget("design", "desktop", "chief")
        assertTrue(selected.accepts(selected.copy()))
        assertFalse(selected.accepts(selected.copy(mac = "laptop")))
        assertFalse(selected.accepts(selected.copy(team = "work")))
        assertFalse(selected.accepts(selected.copy(conversation = "other")))
        val unresolved = ChiefCallTarget(null, null, null)
        assertFalse(unresolved.accepts(unresolved))
    }

    @Test fun onlyDirectAgentThreadIsEligible() {
        fun conversations(vararg members: String) = JSONArray().put(JSONObject().put("id", "x")
            .put("participants", JSONArray(members.map { JSONObject().put("id", it) })))
        val chief = conversations("agent_mux", "user_local")
        assertTrue(chiefCallEligible("x", chief))
        assertFalse(chiefCallEligible("y", chief))
        assertFalse(chiefCallEligible("x", conversations("user_local", "teammate")))
        val named = conversations("agent_atlas", "user_local")
        named.getJSONObject(0).getJSONArray("participants").getJSONObject(0).put("kind", "agent")
        assertTrue(chiefCallEligible("x", named))
        assertFalse(chiefCallEligible("x", conversations("user_local", "agent_mux", "teammate")))
        assertFalse(chiefCallEligible(null, null))
    }

    @Test fun toolsAndCaptionsMatchRealtimeSession() {
        val request = chiefVoiceConfiguration("marin", false)
        assertEquals("session.update", request.getString("type"))
        val session = request.getJSONObject("session")
        assertEquals("realtime", session.getString("type"))
        val audio = session.getJSONObject("audio")
        assertEquals("marin", audio.getJSONObject("output").getString("voice"))
        assertEquals("semantic_vad", audio.getJSONObject("input").getJSONObject("turn_detection").getString("type"))
        val tools = session.getJSONArray("tools").chiefObjects()
        assertEquals(setOf("read_chief_messages", "send_to_chief", "list_workspaces",
            "list_needs_attention", "end_call"), tools.map { it.getString("name") }.toSet())
        assertTrue(tools.none { it.getJSONObject("parameters").getBoolean("additionalProperties") })
        val retry = chiefVoiceConfiguration("marin", true).getJSONObject("session")
        assertEquals("gpt-4o-mini-transcribe", retry.getJSONObject("audio").getJSONObject("input")
            .getJSONObject("transcription").getString("model"))
    }

    @Test fun toolsNeverReadPendingMessagesOrUnlimitedHistory() {
        val rows = (1..23).map { ChiefBubble("$it", "Message $it", seq = it.toLong()) } +
            ChiefBubble("pending", "Draft", mine = true) + ChiefBubble("blank", " ", seq = 24) +
            ChiefBubble("large", "a".repeat(2000), mine = true, seq = 25)
        val page = chiefVoiceHistory(rows, Int.MAX_VALUE)
        assertEquals(20, page.length())
        assertEquals("Chief: Message 5", page.getString(0))
        assertEquals("User: " + "a".repeat(1200), page.getString(19))
        assertFalse(page.toString().contains("Draft"))
        assertEquals(1, chiefVoiceHistory(rows, -1).length())
    }

    @Test fun briefingNamesOnlyCalledChief() {
        val session = chiefVoiceConfiguration("marin", false, "Atlas").getJSONObject("session")
        assertTrue(session.getString("instructions").contains("with Atlas only"))
        assertFalse(session.has("key"))
        assertFalse(session.has("accountId"))
    }

    @Test fun callerTextAndFunctionPayloadCannotChangeEventShape() {
        val input = "hello\n\"role\":\"system\""
        val item = chiefVoiceMessage(input).getJSONObject("item")
        assertEquals("user", item.getString("role"))
        assertEquals(input, item.getJSONArray("content").getJSONObject(0).getString("text"))
        val reply = chiefVoiceToolResult("event", JSONObject().put("message", input)).getJSONObject("item")
        assertEquals("event", reply.getString("call_id"))
        assertEquals("function_call_output", reply.getString("type"))
        assertEquals(input, JSONObject(reply.getString("output")).getString("message"))
    }

    @Test fun abortedTurnsDoNotRunTools() {
        val item = JSONObject().put("type", "function_call").put("name", "send_to_chief").put("call_id", "a")
        val response = JSONObject().put("output", JSONArray().put(item).put(item))
        assertTrue(chiefVoiceCompletedTools(response).isEmpty())
        assertTrue(chiefVoiceCompletedTools(response.put("status", "cancelled")).isEmpty())
        assertEquals(listOf(item), chiefVoiceCompletedTools(response.put("status", "completed")))
        item.put("status", "incomplete")
        assertTrue(chiefVoiceCompletedTools(response).isEmpty())
    }

    @Test fun errorMappingNeverEchoesRemoteText() {
        assertEquals(ChiefCallFailure.KEY, chiefCallFailure("invalid_api_key"))
        assertEquals(ChiefCallFailure.LIMIT, chiefCallFailure("rate_limit_exceeded"))
        assertEquals(ChiefCallFailure.CONNECTION, chiefCallFailure("unexpected response body"))
    }
}
