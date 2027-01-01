package dev.cmux.android

import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WorkspaceDaemonTest {
    private fun workspace(tabs: String, active: Int = 0): JSONObject = JSONObject(
        """{"id":2,"key":"project","resource_id":"ws_project","registry_id":"session","generation":"run",
            "macId":"mac","name":"Chief","screens":[{"active":true,"active_pane":8,"panes":[
            {"id":8,"resource_id":"pane_test","focused_at":23,"active_tab":$active,"tabs":[$tabs]}]}]}"""
    )

    private val shell = """{"kind":"pty","surface":17,"git_branch":"main","cwd":"/tmp","title":"Shell"}"""
    private val dock = """{"kind":"conversation","surface":18,"conversation":{"page":"home-dock"}}"""

    @Test fun macDisplayLabelWinsOverTitleChatAndGeneratedName() {
        val chat = """{"kind":"conversation","group":"tabs","surface":22,"title":"Selected chat",
            "conversation":{"agent_session":{"session":"agent-1"}}}"""
        val row = workspace(chat).put("name", "workspace-17").put("title", "Custom")
            .put("label", "Display").put("extra", JSONObject().put("pinned", true))
        assertEquals("Display", daemonWorkspace(row)?.name)
        assertFalse(requireNotNull(daemonWorkspace(row)).pinnedInGroup)
        assertEquals("Custom", daemonWorkspace(row.put("label", ""))?.name)
        assertEquals("Selected chat", daemonWorkspace(row.put("title", JSONObject.NULL))?.name)
        assertEquals("Project", daemonWorkspace(row.put("name", "Project"))?.name)
    }

    @Test fun realWorkspaceKeyCannotBeMistakenForALegacyNumber() {
        val named = requireNotNull(daemonWorkspace(workspace(shell).put("key", "w17")))
        val legacy = requireNotNull(daemonWorkspace(workspace(shell).put("id", 17).apply { remove("key") }))
        assertEquals(named.id, legacy.id)
        assertFalse(named.sameDaemonRow(legacy))
        assertFalse(named.address().has("workspace"))
        assertEquals("w17", named.address().getString("key"))
        assertEquals(17L, legacy.address().getLong("workspace"))
        assertFalse(legacy.address().has("key"))
    }

    /** A Mac window's Dock panel (kind `dock`, workspace-kind-dock-v1) is no workspace row. */
    @Test fun dockPanelNotAWorkspace() {
        assertNull(daemonWorkspace(workspace(shell).put("kind", "dock")))
        assertEquals("Chief", requireNotNull(daemonWorkspace(workspace(shell).put("kind", "normal"))).name)
    }

    @Test fun windowHomeNotAWorkspace() {
        val real = requireNotNull(daemonWorkspace(workspace(shell)))
        assertEquals("Chief", real.name)
        assertEquals("17", real.active)
        assertNull(daemonWorkspace(workspace(shell).put("kind", "home")))
        assertNull(daemonWorkspace(workspace("$dock,$shell").put("pinned", true)))
        assertNull(daemonWorkspace(workspace(dock)))
        assertEquals(real, daemonWorkspace(workspace("$shell,$dock")))
        // A window may gain its Home dock after the initial list event.
        val changed = workspace(shell)
        assertNotNull(daemonWorkspace(changed))
        changed.getJSONArray("screens").getJSONObject(0).getJSONArray("panes").getJSONObject(0)
            .getJSONArray("tabs").put(0, JSONObject(dock))
        assertNull(daemonWorkspace(changed))
    }

    @Test fun activePaneAndAgentSessionAreDifferentFromDaemonAddresses() {
        val chat = """{"kind":"conversation","surface":22,"title":"about:blank","agent_state":"blocked",
            "updated_at_ms":120000,"conversation":{"agent_session":{"session":"agent-1","harness":"codex"}},
            "tab_resource_id":"tab_2"}"""
        val row = requireNotNull(daemonWorkspace(workspace("$shell,$chat", 1), 240_000L))
        assertEquals("agent-1", row.active)
        assertEquals("22", row.tabs.last().surface)
        assertEquals("tab_2", row.tabs.last().publicId)
        assertEquals("pane_test", row.tabs.last().panePublicId)
        assertEquals("Codex is waiting", row.status)
        assertEquals("2m", row.age)
        assertEquals(23L, row.focusOrder)
        assertTrue(row.waiting)
        assertFalse(row.sameDaemonRow(row.copy(generation = "new-run")))
        assertFalse(row.sameDaemonRow(row.copy(session = "second")))
        assertFalse(row.sameDaemonRow(row.copy(macId = "different")))
        assertFalse(row.sameDaemonRow(row.copy(isHome = true)))
    }

    @Test fun duplicateConversationTabsKeepTheirOwnSurfaces() {
        fun chat(id: Int) = """{"kind":"conversation","surface":$id,"conversation":{"agent_session":{"session":"same"}}}"""
        val row = requireNotNull(daemonWorkspace(workspace("${chat(5)},${chat(6)}")))
        assertEquals(2, row.tabs.map { it.id }.distinct().size)
        assertEquals(listOf("5", "6"), row.tabs.map { it.surface })
        assertTrue(row.tabs.all { it.agentSession == "same" })
    }

    @Test fun overviewLabelsFollowTheMacScreenBarAndPaneScopedGroupMetadata() {
        val row = workspace(shell)
        val screens = row.getJSONArray("screens")
        val first = screens.getJSONObject(0).put("id", 15).put("name", "  Build  ")
        assertNull(requireNotNull(daemonWorkspace(row)).tabs.single().screenLabel)
        screens.put(JSONObject("""{"panes":[{"id":4,"tabs":[{"kind":"pty","surface":21}]}]}"""))
        assertTrue(requireNotNull(daemonWorkspace(row)).tabs.all { it.screenLabel == null })
        val pane = first.getJSONArray("panes").getJSONObject(0)
        pane.getJSONArray("tabs").getJSONObject(0).put("group", "g")
        pane.put("tab_groups", org.json.JSONArray("""[{"id":"g","name":"Logs","color":"purple","icon":"doc.text"}]"""))
        screens.put(JSONObject("""{"id":8,"name":"   ","panes":[{"id":6,
            "tab_groups":[{"id":"g","name":" ","color":"#129ABC"},{"id":"b","color":"cyan"}],
            "tabs":[{"kind":"pty","surface":22,"group":"g"},{"kind":"pty","surface":23,"group":"b"},
                    {"kind":"pty","surface":24,"group":"missing"}]}]}"""))
        val tabs = requireNotNull(daemonWorkspace(row)).tabs
        assertEquals(listOf("Build", null, "Screen 2", "Screen 2", "Screen 2"), tabs.map { it.screenLabel })
        assertEquals(listOf("Logs", null, "Tab group", "Cyan group", "Grey group"), tabs.map { it.group })
        assertEquals(listOf("purple", null, "#129ABC", "cyan", "grey"), tabs.map { it.groupColor })
        assertEquals(listOf("doc.text", null, null, null, null), tabs.map { it.groupIcon })
        assertEquals(listOf("g", null, "g", "b", "missing"), tabs.map { it.groupId })
    }

    @Test fun sidebarBindsThePublicResourceAndRejectsAmbiguousGroupNames() {
        val doc = WorkspaceSidebar(JSONObject("""{"items":[
            {"id":"itm_g_1","section":"sec_m_session","body":{"type":"group","name":"Build"}},
            {"id":"itm_g_2","section":"sec_m_session","body":{"type":"group","name":"Build"}},
            {"id":"itm_w_test","section":"sec_m_session","parent":"itm_g_2","body":{"type":"workspace",
              "ref":{"session_id":"session","workspace_id":"ws_project"}}}
        ]}"""))
        val row = requireNotNull(daemonWorkspace(workspace(shell)))
        assertEquals("Build", doc.decorate(row).group)
        assertTrue(doc.belongs(row, "2"))
        assertFalse(doc.belongs(row.copy(session = "other"), "2"))
        assertTrue(runCatching { doc.groupId("session", "Build") }.exceptionOrNull() is LiveError)
        assertEquals("2", doc.requireGroup("session", "2", "Build"))
    }

    @Test fun newWorkspaceFailureReason() = runBlocking {
        val made = requireNotNull(daemonWorkspace(workspace(shell)))
        val ids = mutableSetOf<String>()
        var attempts = 0
        val result = createWithRecovery(true, waitForLink = {}) { key ->
            ids.add(key)
            when (++attempts) {
                1 -> throw LiveError("closed")
                2 -> throw LiveError("registry_busy")
                else -> made
            }
        }
        assertEquals(made, result)
        assertEquals(1, ids.size)
        assertEquals(3, attempts)
        val failed = runCatching {
            createWithRecovery(true, "key", waitForLink = {}) { throw LiveError("reply_timeout") }
        }.exceptionOrNull() as WorkspaceCreationFailure
        assertEquals("key", failed.retryKey)
        assertTrue(failed.message.orEmpty().contains("connection"))
        val denied = workspaceCreationFailure("forbidden", "key")
        assertNull(denied.retryKey)
        assertTrue(denied.message.orEmpty().contains("denied"))
        assertFalse(workspaceCreationFailure("unrecognized private data", null).message.orEmpty().contains("private"))
        var sends = 0
        val unsafe = runCatching {
            createWithRecovery(false, waitForLink = {}) { sends++; throw LiveError("closed") }
        }.exceptionOrNull() as WorkspaceCreationFailure
        assertEquals(1, sends)
        assertNull(unsafe.retryKey)
        assertTrue(unsafe.message.orEmpty().contains("Check the list"))
    }
}
