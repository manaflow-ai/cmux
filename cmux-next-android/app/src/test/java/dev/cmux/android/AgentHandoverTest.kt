package dev.cmux.android

import java.io.IOException
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AgentHandoverTest {
    private fun reply(vararg ids: Long, more: Boolean = false, session: String = "chat"): JSONObject {
        val records = JSONArray()
        ids.forEach { records.put(JSONObject().put("sessionId", session).put("seq", it)) }
        return JSONObject().put("events", records).put("hasMore", more)
    }

    @Test fun handoverFillsAllForwardPagesBeforeReadingNewEvents() = runBlocking {
        val cursors = mutableListOf<Long>()
        val history = AgentHistory("chat", AgentPage(emptyList(), null), canMarkSeen = false)
        history.append(JSONObject().put("sessionId", "chat").put("seq", 41L))
        assertEquals(-1L, history.through)
        refillAgentHistory("chat", history.cursor, true, request = { method, request ->
            assertEquals(if (cursors.isEmpty()) "_acpmux/attach" else "_acpmux/events", method)
            assertEquals(cursors.isEmpty(), request.optBoolean("eventStream"))
            assertFalse(request.has("beforeSeq"))
            assertFalse(request.has("joinChunks"))
            assertTrue(request.getInt("maxBytes") > 0)
            assertEquals("chat", request.getString("sessionId"))
            cursors.add(request.getLong("afterSeq"))
            if (cursors.size == 1) reply(42, 44, more = true) else reply(46)
        }, accept = { page -> page.forEach { assertTrue(history.append(it)) } })
        assertEquals(listOf(41L, 44L), cursors)
        assertEquals(46L, history.cursor)
        assertFalse(history.append(JSONObject().put("sessionId", "chat").put("seq", 46L)))
    }

    @Test fun handoverRejectsOtherChatsRewindsAndStalledPages() {
        for (bad in listOf(reply(2, session = "other"), reply(1), reply(3, 2), reply(more = true), JSONObject())) {
            assertThrows(IOException::class.java) {
                runBlocking { refillAgentHistory("chat", 1, false, { _, _ -> bad }, { fail("Invalid batch reached UI") }) }
            }
        }
    }

    @Test fun noGapRequiresJustOneRequest() = runBlocking {
        var calls = 0
        refillAgentHistory("chat", 12L, false, { _, _ -> calls++; reply() }, { fail("Unexpected event") })
        assertEquals(1, calls)
    }
}
