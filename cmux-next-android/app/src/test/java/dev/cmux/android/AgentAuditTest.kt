package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AgentAuditTest {
    @Test fun turnAndPausedQueueNeverEchoErrorBodies() {
        val error = """{"status":429,"detail":"https://example.invalid/error"}"""
        val event = JSONObject().put("dir", "mux").put("kind", "turn_result")
            .put("msg", JSONObject().put("turnId", "t").put("status", "failed").put("errorText", error))
        val transcript = AgentRecords()
        transcript.append(event)
        val paused = AgentControlState().accept(JSONObject().put("dir", "mux")
            .put("kind", "queue_paused").put("msg", JSONObject().put("reason", error)))
        val failed = transcript.rows.single()
        assertEquals(AgentRowKind.FAILED, failed.kind)
        for (message in listOf(failed.text, requireNotNull(paused.pauseNote))) {
            assertTrue("at capacity" in message)
            assertFalse("https" in message || "{" in message || "example.invalid" in message)
        }
    }

    @Test fun failedEditRemovesAnEarlierOptimisticDiff() {
        val records = AgentRecords()
        fun update(value: String) {
            records.append(JSONObject().put("dir", "in").put("msg", JSONObject().put("update", JSONObject(value))))
        }
        update("""{"sessionUpdate":"tool_call","toolCallId":"e","title":"Edited file.kt",
            "content":[{"type":"diff","path":"file.kt","oldText":"before","newText":"after"}]}""")
        assertTrue(records.rows.any { it.kind == AgentRowKind.EDIT })
        update("""{"sessionUpdate":"tool_call_update","toolCallId":"e","status":"failed"}""")
        assertEquals("Edit failed", records.rows.single().text)
        assertEquals("failed", records.rows.single().resolved)
    }

    @Test fun folderConfirmationIsBoundToAnExplicitSafePath() {
        val selected = AppTabStartResult.HomeUnconfirmed("/Users/example")
        val trust = requireNotNull(agentFolderTrust(selected))
        assertEquals("/Users/example", trust.path)
        assertTrue(trust.home)
        for (path in listOf("/", "/Users/example/..", "relative", "/tmp/\u202Efile", "/tmp/\nnext")) {
            assertNull(agentFolderTrust(AppTabStartResult.Untrusted(path)))
        }
        assertNull(agentFolderTrust(AppTabStartResult.Offline))
    }
}
