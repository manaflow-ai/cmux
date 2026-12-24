package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class WorkspaceDaemonSessionTest {
    private fun info() = JSONObject().put("sessionId", "session-1").put("harness", "codex")

    @Test
    fun usesListedHarnessWithoutPrefixMatching() {
        assertEquals("codex", workspaceSessionHarness(info(), "session-1"))
        assertThrows(LiveError::class.java) { workspaceSessionHarness(info(), "session") }
    }

    @Test
    fun refusesSessionsOutsideTheSelectedDirectory() {
        val others = listOf(
            info().put("peer", "another-mac"),
            info().put("tags", JSONObject().put("side", "other")),
            info().put("harness", ""),
            info().put("spawnedBy", "parent"),
        )
        for (other in others) {
            assertThrows(LiveError::class.java) { workspaceSessionHarness(other, "session-1") }
        }
    }
}
