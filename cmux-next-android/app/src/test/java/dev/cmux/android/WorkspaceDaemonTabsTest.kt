package dev.cmux.android

import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class WorkspaceDaemonTabsTest {
    private val raw = listOf(
        JSONObject("""{"screens":[{"panes":[{"id":12,"tabs":[
            {"surface":1,"kind":"pty","terminal_id":"term","terminal_incarnation":"i1"},
            {"surface":2,"kind":"hidden"},
            {"surface":3,"kind":"browser"},
            {"surface":4,"kind":"conversation","conversation":{"agent_session":
                {"session":"session-a","harness":"codex","host":"not-forwarded"}}}
        ]}]}]}"""),
        JSONObject("""{"screens":[{"panes":[{"id":99,"tabs":[
            {"surface":8,"kind":"pty","terminal_id":"term","terminal_incarnation":"i1"},
            {"surface":9,"kind":"remote-terminal","terminal_id":"remote"}
        ]}]}]}"""),
    )
    private val slots = workspaceSlots(raw)
    private val a = WsTab("1", "shell", "terminal", pane = "12", surface = "1")
    private val b = WsTab("3", "example", "browser", pane = "12", surface = "3")
    private val c = WsTab("session-a", "chat", "agent", pane = "12", surface = "4", agentSession = "session-a")
    private val tabs = listOf(a, b, c)
    private val workspace = WsItem("w", "demo", "m", "Mac", tabs, a.id)

    @Test fun moveUsesUnfilteredSlotsAndPreRemovalIndex() {
        assertNull(workspaceTabMove(tabs, tabs, slots))
        assertEquals(1L to 4, workspaceTabMove(tabs, listOf(b, c, a), slots))
        assertEquals(4L to 0, workspaceTabMove(tabs, listOf(c, a, b), slots))
        assertEquals(1L to 3, workspaceTabMove(tabs, listOf(b, a, c), slots))
    }

    @Test fun moveRefusesCrossPaneAndMultipleEdits() {
        val other = a.copy(id = "8", pane = "99", surface = "8")
        assertThrows(LiveError::class.java) { workspaceTabMove(listOf(a, other), listOf(other, a), slots) }
        assertThrows(LiveError::class.java) { workspaceTabMove(tabs, listOf(c, b, a), slots) }
        assertThrows(LiveError::class.java) { workspaceTabMove(tabs, listOf(a, c), slots) }
    }

    @Test fun onlyEndOwnedTerminalAfterLastViewCloses() {
        assertEquals(emptyMap<String, String>(), closingTerminals(slots, setOf(1L, 9L)))
        assertEquals(mapOf("term" to "i1"), closingTerminals(slots, setOf(1L, 8L, 9L)))
    }

    private fun issued(next: WsItem, created: String? = null): List<JSONObject> = runBlocking {
        val requests = mutableListOf<JSONObject>()
        val lines = Channel<ByteArray>(Channel.UNLIMITED)
        val daemon = LiveDaemon(LiveLines(read = { lines.receive() }, write = { bytes ->
            val packet = JSONObject(bytes.decodeToString())
            requests += packet
            val response = JSONObject().put("id", packet.getString("id")).put("ok", true)
                .put("data", JSONObject().put("surface", 17))
            lines.send((response.toString() + "\n").toByteArray())
        }))
        val reader = launch { daemon.listen {} }
        try {
            assertEquals(created, updateWorkspaceTabs(daemon, workspace, next, raw))
        } finally {
            reader.cancelAndJoin()
            lines.close()
        }
        requests
    }

    @Test fun localSelectionDoesNotChangeMacFocus() {
        assertEquals(emptyList<JSONObject>(), issued(workspace.copy(active = c.id)))
    }

    @Test fun duplicateChatReusesSessionWithoutCopyingHost() {
        val copy = c.copy(id = "duplicate-x")
        val packet = issued(workspace.copy(tabs = tabs + copy, active = copy.id), "session-a:17").single()
        assertEquals("new-conversation-tab", packet.getString("cmd"))
        assertEquals(12L, packet.getLong("pane"))
        val binding = packet.getJSONObject("agent_session")
        assertEquals("session-a", binding.getString("session"))
        assertEquals("codex", binding.getString("harness"))
        assertFalse(binding.has("host"))
    }

    @Test fun tabCommandsAddressMacSurfaceNotSessionId() {
        fun update(value: WsTab) = issued(workspace.copy(tabs = listOf(a, b, value))).single()
        val rename = update(c.copy(title = "renamed"))
        assertEquals("rename-surface", rename.getString("cmd"))
        assertEquals(4L, rename.getLong("surface"))
        assertEquals("renamed", rename.getString("name"))
        assertEquals("set-tab-pinned", update(c.copy(pinned = true)).getString("cmd"))
        val group = update(c.copy(group = "Project"))
        assertEquals("create-tab-group", group.getString("cmd"))
        assertEquals(4L, group.getJSONArray("surfaces").getLong(0))
    }
}
