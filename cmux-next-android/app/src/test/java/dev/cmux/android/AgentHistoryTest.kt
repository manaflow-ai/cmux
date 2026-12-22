package dev.cmux.android

import java.io.IOException
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AgentHistoryTest {
    private fun prompt(seq: Long, id: String) = JSONObject()
        .put("dir", "mux").put("seq", seq).put("kind", "user_message").put("sessionId", "s")
        .put("msg", JSONObject().put("turnId", id).put("text", "Prompt $id"))

    private fun chunk(seq: Long, value: String) = JSONObject()
        .put("dir", "in").put("seq", seq).put("sessionId", "s")
        .put("msg", JSONObject().put("update", JSONObject().put("sessionUpdate", "agent_message_chunk")
            .put("content", JSONObject().put("text", value))))

    @Test
    fun attachAndOlderRequestsUseDifferentBounds() {
        val attach = agentPageRequest("s")
        assertTrue(attach.getBoolean("eventStream"))
        assertEquals(128 * 1024, attach.getInt("maxBytes"))
        val before = agentPageRequest("s", 6L)
        assertFalse(before.has("eventStream"))
        assertEquals(6L, before.getLong("beforeSeq"))
        assertEquals(256 * 1024, before.getInt("maxBytes"))
    }

    @Test
    fun pagingSkipsJoinedChunksAndRefusesAStuckCursor() {
        val row = chunk(50, "joined")
        row.getJSONObject("msg").put("_joinedFrom", 30L)
        val result = JSONObject().put("hasMore", true).put("events", JSONArray().put(row))
        assertEquals(30L, AgentPage.read(result, "s", 51).before)
        assertThrows(IOException::class.java) { AgentPage.read(result, "s", 30) }
        assertThrows(IOException::class.java) { AgentPage.read(result, "other", 51) }
    }

    @Test
    fun olderPageCompletesPartialTurnWithoutDuplicatingLiveMessages() = runBlocking {
        val history = AgentHistory("s", AgentPage(listOf(chunk(3, "world"), prompt(4, "B")), 3))
        assertTrue(history.append(chunk(5, "live")))
        assertFalse(history.append(chunk(5, "duplicate")))
        assertFalse(history.append(chunk(6, "wrong chat").put("sessionId", "other")))
        history.prepend(AgentPage(listOf(prompt(1, "A"), chunk(2, "hello ")), null))
        assertEquals(listOf("Prompt A", "hello world", "Prompt B", "live"), history.rows().map { it.text })
        assertFalse(history.hasEarlier)
    }

    @Test
    fun longTurnReassemblesAcrossThreePagesWhileNewMessagesArrive() = runBlocking {
        val history = AgentHistory("s", AgentPage(listOf(prompt(7, "B"), chunk(8, "new")), 7))
        history.prepend(AgentPage(listOf(chunk(5, "the "), chunk(6, "end")), 5))
        assertEquals(listOf("the end", "Prompt B", "new"), history.rows().map { it.text })
        assertTrue(history.append(chunk(9, " message")))
        history.prepend(AgentPage(listOf(chunk(3, "through "), chunk(4, "to ")), 3))
        assertTrue(history.hasEarlier)
        assertEquals(listOf("through to the end", "Prompt B", "new message"), history.rows().map { it.text })

        history.prepend(AgentPage(listOf(prompt(1, "A"), chunk(2, "Read ")), null))
        val rows = history.rows()
        assertEquals(listOf("Prompt A", "Read through to the end", "Prompt B", "new message"), rows.map { it.text })
        assertEquals(listOf("A", "A", "B", "B"), rows.map { it.turnId })
        assertEquals(9L, history.cursor)
        assertFalse(history.hasEarlier)
    }

    @Test
    fun attachStatusAndAnOlderPendingRequestAreAppliedBeforeItsDecision() {
        val history = AgentHistory("s", AgentPage(emptyList(), null))
        history.attached(JSONObject("""{"status":"idle","pending":[{"permissionId":"p",
            "request":{"toolCall":{"title":"Run tests"}}}]}"""))
        assertTrue(history.busy)
        history.append(JSONObject("""{"dir":"mux","seq":2,"kind":"permission_decision",
            "msg":{"permissionId":"p","outcome":{"outcome":"cancelled"}}}"""))
        assertFalse(history.busy)
        assertEquals("Cancelled", history.rows().single().resolved)
    }
}
