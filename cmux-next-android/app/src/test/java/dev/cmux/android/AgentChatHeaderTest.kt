package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AgentChatHeaderTest {
    @Test fun directPhoneChatAndTabHostedConversationHaveDistinctOwners() {
        for (scene in listOf("agent", "agent-incoming", "agent-markdown", "agent-list", "agent-list-refreshing")) {
            assertTrue(pushedAgentScene(scene, scene, demo = true, wide = false, embedded = false))
            assertFalse(pushedAgentScene(scene, scene, demo = true, wide = false, embedded = true))
            assertFalse(pushedAgentScene(scene, scene, demo = true, wide = true, embedded = false))
            assertFalse(pushedAgentScene(scene, scene, demo = false, wide = false, embedded = false))
            assertFalse(pushedAgentScene("workspaces", scene, demo = true, wide = false, embedded = false))
            assertFalse(pushedAgentScene(scene, "workspaces", demo = true, wide = false, embedded = false))
        }
        for (scene in listOf("tabs", "agent-new", "agent-scroll", "agent-links", "agent:real")) {
            assertFalse(pushedAgentScene(scene, scene, demo = true, wide = false, embedded = false))
        }
    }

    @Test fun connectionStatusTakesPriorityAndResolvedPromptsDoNotKeepWaiting() {
        val pending = AgentRow("ask", AgentRowKind.QUESTION, "Continue?")
        val permission = pending.copy(kind = AgentRowKind.PERMISSION)
        fun status(vararg rows: AgentRow, loading: Boolean = false, offline: Boolean = false, busy: Boolean = false) =
            agentHeaderStatus(loading, offline, busy, rows.toList())
        assertEquals(AgentHeaderStatus.Loading, status(pending, loading = true))
        assertEquals(AgentHeaderStatus.Offline, status(pending, offline = true))
        assertEquals(AgentHeaderStatus.Waiting, status(pending, busy = true))
        assertEquals(AgentHeaderStatus.Waiting, status(permission))
        assertEquals(AgentHeaderStatus.Working, status(permission.copy(resolved = "Allowed"), busy = true))
        assertEquals(AgentHeaderStatus.Idle, status(pending.copy(resolved = "Answered")))
    }
}
