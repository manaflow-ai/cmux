package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AgentControlsTest {
    private fun event(kind: String, seq: Long, vararg fields: Pair<String, Any>) = JSONObject()
        .put("dir", "mux").put("kind", kind).put("seq", seq).put("msg", JSONObject(mapOf(*fields)))

    @Test
    fun onlyUserQueueRecordsAreVisible() {
        var state = AgentControlState()
        for (kind in listOf("auto_resume", "inbox_notice")) {
            val meta = JSONObject().put("provenance", JSONObject().put("kind", kind))
            state = state.accept(event("queued", 1, "promptId" to kind, "_meta" to meta))
        }
        state = state.accept(event("queued", 2, "promptId" to "bg-done-task"))
        state = state.accept(event("queued", 3, "promptId" to "p").put("dir", "in"))
        assertTrue(state.queue.isEmpty())
        val queued = event("queued", 4, "promptId" to "p", "text" to "Review")
        state = state.accept(queued).accept(queued)
        assertEquals(listOf(AgentQueuedPrompt("p", "Review")), state.queue)
        assertEquals("Revised", state.accept(event("queue_updated", 5, "promptId" to "p", "text" to "Revised")).queue.single().text)
        for (kind in listOf("queue_removed", "queue_declined", "dequeued")) {
            assertTrue(state.accept(event(kind, 6, "promptId" to "p")).queue.isEmpty())
        }
    }

    @Test
    fun movePreservesUnknownRowsAndPauseIgnoresAutoretries() {
        var state = AgentControlState()
        for (id in listOf("first", "second", "third")) state = state.accept(event("queued", 1, "promptId" to id))
        state = state.accept(event("queue_order", 2, "order" to JSONArray(listOf("third", "first", "third"))))
        assertEquals(listOf("third", "first", "second"), state.queue.map { it.id })
        val retry = JSONArray(listOf("notice"))
        state = state.accept(event("queue_paused", 3, "held" to retry, "retrying" to retry))
        assertFalse(state.paused)
        state = state.accept(event("queue_paused", 4, "reason" to "stop"))
        assertTrue(state.paused)
        assertFalse(state.accept(event("queue_resumed", 5)).paused)
    }

    @Test
    fun bookmarkUsesOriginalPromptAndPinUsesTurnResult() {
        var state = AgentControlState().accept(event("queued", 1, "promptId" to "prompt"))
        state = state.accept(event("user_message", 2, "turnId" to "turn", "promptId" to "prompt"))
        assertTrue(state.queue.isEmpty())
        state = state.accept(event("user_message", 3, "turnId" to "turn", "promptId" to "steer", "steer" to true))
        assertEquals(mapOf("prompt" to 2L), state.promptSeqs)
        state = state.accept(event("turn_result", 4, "turnId" to "turn"))
        assertEquals(mapOf("turn" to 4L), state.replySeqs)
        state = state.accept(event("bookmarks", 5, "bookmarks" to JSONArray(listOf(2, 4, 4))))
        assertEquals(setOf(2L, 4L), state.marks)
        assertEquals(setOf(4L), state.accept(event("bookmarks", 6, "bookmarks" to JSONArray(listOf(4)))).marks)
    }
}
