package dev.cmux.android

import java.io.IOException
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class FeedAgentUpdatesTest {
    private fun row(id: String, pending: Int = 0) =
        JSONObject().put("sessionId", id).put("pendingPermissions", pending)

    private fun page(rows: List<JSONObject>, cursor: String? = null) =
        JSONObject().put("sessions", JSONArray(rows)).put("nextCursor", cursor)

    @Test fun newestRefreshRetiresAnAskFromEarlierPendingPage() = runBlocking {
        var reads = 0
        val sessions = feedSessions(true) { params ->
            reads++
            when {
                !params.optBoolean("pendingOnly") -> page(listOf(row("newest"), row("already-answered")))
                params.text("cursor") == "c" -> page(listOf(row("older", 1)))
                else -> page(listOf(row("already-answered", 1)), "c")
            }
        }
        assertEquals(3, reads)
        assertEquals(3, sessions.size)
        assertEquals("older", sessions.single { it.optInt("pendingPermissions") > 0 }.text("sessionId"))
    }

    @Test fun legacyListPagesDoNotHideAnOlderPendingRequest() = runBlocking {
        val sessions = feedSessions(false) { params ->
            if (params.has("cursor")) page(listOf(row("waiting", 1), row("older")))
            else page(List(500) { row("chat-$it") }, "next")
        }
        assertEquals(501, sessions.size)
        assertEquals("waiting", sessions.last().text("sessionId"))
    }

    @Test fun repeatedCursorAbortsEvenOnAnEmptyPage() {
        val failure = runCatching { runBlocking { feedSessions(true) { page(emptyList(), "cursor") } } }.exceptionOrNull()
        assertTrue(failure is IOException)
    }

    @Test fun watcherIgnoresTypingAndHarmlessListInvalidations() {
        fun changed(kind: String) = JSONObject().put("method", "_acpmux/session_changed")
            .put("params", JSONObject().put("recordKind", kind))
        val lag = JSONObject().put("method", "_acpmux/lagged")
            .put("params", JSONObject().put("reason", "list_changed"))
        assertTrue(feedNeedsRead(changed("turn_result")))
        assertTrue(feedNeedsRead(changed("permission_decision")))
        assertFalse(feedNeedsRead(changed("session/update")))
        assertFalse(feedNeedsRead(lag))
        lag.getJSONObject("params").put("dropped", 1)
        assertTrue(feedNeedsRead(lag))
    }

    @Test fun failingLaneCannotDismissAnAskOrReopenALocalDecision() {
        val row = AgentRow("p", AgentRowKind.PERMISSION, "Run this tool?")
        val ask = FeedPost("ask", "Mac", "Project", "session", "Claude", row, 32L)
        assertTrue(mergeFeed(listOf(ask), emptyList(), null).single().needsYou)
        assertFalse(mergeFeed(listOf(ask), emptyList(), emptyList()).single().needsYou)
        val decided = ask.copy(row = row.copy(resolved = "Denied"))
        val merged = mergeFeed(listOf(decided), emptyList(), listOf(ask))
        assertEquals("Denied", merged.single().row.resolved)
        val changed = ask.copy(row = row.copy(detail = "different command"))
        assertTrue(mergeFeed(listOf(decided), emptyList(), listOf(changed)).single().needsYou)
    }

    @Test fun boundedHistoryKeepsOlderPendingInteractions() {
        val rows = (1..720).map {
            val kind = if (it == 1) AgentRowKind.QUESTION else AgentRowKind.RESPONSE
            FeedPost("post-$it", "Mac", "Project", "session", "Codex", AgentRow("$it", kind, "body"), it.toLong())
        }
        val merged = mergeFeed(emptyList(), emptyList(), rows)
        assertEquals(501, merged.size)
        assertEquals("post-720", merged.first().id)
        assertTrue(merged.last().needsYou)
    }
}
