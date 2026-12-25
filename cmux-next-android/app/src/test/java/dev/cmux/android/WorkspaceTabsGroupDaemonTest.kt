package dev.cmux.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WorkspaceTabsGroupDaemonTest {
    private val row = JSONObject(
        """{"id":4,"key":"one","resource_id":"ws_1","registry_id":"s","generation":"a","macId":"mac",
        "screens":[{"id":3,"active":true,"active_pane":7,"panes":[
            {"id":7,"resource_id":"pane_7","tab_groups":[{"id":"g","name":"Dev","color":"blue"}],"tabs":[
                {"kind":"pty","surface":40,"tab_resource_id":"tab_a","group":"g","terminal_id":"term_a","terminal_incarnation":"a"},
                {"kind":"browser","surface":41,"tab_resource_id":"tab_b","group":"g"}]}]}]}"""
    )
    private val screen = row.getJSONArray("screens").getJSONObject(0)
    private val pane = screen.getJSONArray("panes").getJSONObject(0)
    private val slots = pane.getJSONArray("tabs")
    private val group = pane.getJSONArray("tab_groups").getJSONObject(0)
    private val terminal = slots.getJSONObject(0)
    private val rows = listOf(row)
    private fun target(): WorkspaceTabTarget {
        val workspace = requireNotNull(daemonWorkspace(row))
        return WorkspaceTabTarget("team", workspace, workspace.tabs.single { it.surface == "40" })
    }
    private fun command(action: WorkspaceTabOp, value: String = "", source: WorkspaceTabTarget = target()) =
        source.command(WorkspaceTabEdit(action, value), rows)

    private fun fails(code: String, action: () -> Unit) {
        assertEquals(code, assertThrows(LiveError::class.java) { action() }.code)
    }

    @Test fun restartOnlyTargetsAnExitedLocalShellAndNeverAWakingOne() {
        fun visible(connected: Boolean = true): Boolean {
            val target = target()
            return target.workspace.tabCommands(target.tab, false, emptyList(), connected = connected)
                .drawerRows("terminal").any { it.command == TabCommand.Restart && it.title == "Restart Shell Here" }
        }
        assertFalse(visible())
        fails("shell_changed") { command(WorkspaceTabOp.Restart) }
        terminal.put("dead", true)
        val ended = target()
        assertTrue(visible())
        assertFalse(visible(connected = false))
        val (method, data) = command(WorkspaceTabOp.Restart)
        assertEquals("restart-tab", method)
        assertEquals(1, data.length())
        assertEquals(40L, data.getLong("surface"))
        terminal.put("relaunch", JSONObject().put("on_show", true))
        assertFalse(visible())
        fails("shell_changed") { command(WorkspaceTabOp.Restart, source = ended) }
        terminal.remove("relaunch")
        terminal.put("terminal_incarnation", "b")
        fails("stale_tab") { command(WorkspaceTabOp.Restart, source = ended) }
        terminal.put("kind", "remote-terminal").put("dead", false)
        assertFalse(visible())
    }

    @Test fun saveUnsaveCloseAndPromoteNameOnlyTheGroup() {
        val original = target()
        for ((action, expected) in listOf(
            WorkspaceTabOp.Save to "save-tab-group", WorkspaceTabOp.Close to "close-tab-group",
            WorkspaceTabOp.Promote to "move-tab-group-to-new-workspace", WorkspaceTabOp.Ungroup to "ungroup-tab-group",
            WorkspaceTabOp.Unsave to "unsave-tab-group",
        )) {
            if (action == WorkspaceTabOp.Unsave) {
                fails("stale_group") { command(action) }
                group.put("saved_id", "saved")
                fails("stale_group") { command(WorkspaceTabOp.Save) }
                fails("stale_group") { command(action, source = original) }
            }
            val (method, fields) = command(action)
            assertEquals(expected, method)
            assertEquals(1, fields.length())
            assertEquals("g", fields.getString("group"))
        }
    }

    @Test fun aChangedMemberOrReusedIdentityDoesNotReceiveTheAction() {
        val seen = target()
        fun close() = command(WorkspaceTabOp.Close, source = seen)
        row.put("generation", "b")
        fails("stale_workspace") { close() }
        row.put("generation", "a")
        pane.put("resource_id", "pane_8")
        fails("stale_pane") { close() }
        pane.put("resource_id", "pane_7")
        val sibling = slots.getJSONObject(1)
        sibling.put("tab_resource_id", "tab_c")
        fails("stale_pane") { close() }
        sibling.put("tab_resource_id", "tab_b").put("group", "other")
        fails("stale_group") { close() }
        sibling.put("group", "g")
        terminal.put("agent_state", "working").put("agent_name", "codex")
        assertEquals("Codex", target().tab.runningAgent)
        fails("stale_group") { close() }
        terminal.remove("agent_state")
        slots.put(JSONObject("""{"surface":42,"kind":"conversation","group":"g"}"""))
        fails("stale_group") { close() }
    }

    @Test fun wholeRunsIncludingHiddenSlotsMoveInTheRemainingPane() {
        fails("group_at_edge") { command(WorkspaceTabOp.Left) }
        fails("group_at_edge") { command(WorkspaceTabOp.Right) }
        val before = JSONArray("""[
            {"surface":30,"kind":"pty","pinned":true},
            {"surface":31,"kind":"conversation","group":"a"},
            {"surface":32,"kind":"browser","group":"a"}]""")
        pane.put("tabs", before.put(terminal).put(slots.getJSONObject(1))
            .put(JSONObject("""{"surface":42,"kind":"browser","group":"b"}"""))
            .put(JSONObject("""{"surface":43,"kind":"conversation","group":"b"}""")))
        assertEquals(TabGroupMoves(1, 5), target().tab.groupState?.moves)
        for ((op, index) in mapOf(WorkspaceTabOp.Left to 1, WorkspaceTabOp.Right to 5)) {
            val (method, fields) = command(op)
            assertEquals("move-tab-group", method)
            assertEquals("g", fields.getString("group"))
            assertEquals(7L, fields.getLong("pane"))
            assertEquals(index, fields.getInt("index"))
            assertEquals(3, fields.length())
        }
        before.getJSONObject(2).put("pinned", true)
        fails("group_at_edge") { command(WorkspaceTabOp.Left) }
    }

    @Test fun splitAndColumnUseTheSourcePaneAndRespectAgentDocks() {
        for (edge in listOf("left", "right", "top", "bottom")) {
            val (method, fields) = command(WorkspaceTabOp.Split, edge)
            assertEquals("move-tab-group-to-split", method)
            assertEquals("g", fields.getString("group"))
            assertEquals(7L, fields.getLong("pane"))
            assertEquals(edge, fields.getString("edge"))
            assertEquals(3, fields.length())
        }
        fails("invalid_direction") { command(WorkspaceTabOp.Split, "up") }
        val (method, fields) = command(WorkspaceTabOp.Column)
        assertEquals("move-tab-group-to-column", method)
        assertEquals(7L, fields.getLong("pane"))
        assertEquals("g", fields.getString("group"))
        assertEquals(2, fields.length())
        screen.put("columns", JSONArray("""[{"dock":{"role":"agent_chat"},"rows":[
            {"layout":{"type":"split","a":{"type":"leaf","pane":4},"b":{"type":"stack","panes":[6,7]}}}]}]"""))
        fails("chat_dock") { command(WorkspaceTabOp.Split, "right") }
    }

    @Test fun appendUsesTheFirstScreensDefaultNonDockPaneAndAllOfItsSlots() {
        val destination = JSONObject(
            """{"id":5,"key":"two","resource_id":"ws_2","registry_id":"s","generation":"a","macId":"mac",
                "screens":[{"id":4,"active_pane":8,"columns":[{"dock":{"role":"agent_chat"},"layout":{"type":"leaf","pane":8}}],
                "panes":[{"id":8,"tabs":[]},{"id":9,"tabs":[{"surface":42,"kind":"browser"},{"surface":43,"kind":"conversation"}]},
                {"id":10,"tabs":[]}]},{"id":5,"active":true,"active_pane":11,"panes":[{"id":11,"tabs":[]}]}]}"""
        )
        val dest = requireNotNull(daemonWorkspace(destination))
        fun into(ws: WsItem) = target().command(WorkspaceTabEdit(WorkspaceTabOp.Workspace, destination = ws),
            rows + destination)
        val (method, fields) = into(dest)
        assertEquals("move-tab-group", method)
        assertEquals(9L, fields.getLong("pane"))
        assertEquals(2, fields.getInt("index"))
        assertEquals("g", fields.getString("group"))
        destination.getJSONArray("screens").getJSONObject(0).put("active_pane", 10)
        assertEquals(10L, into(dest).second.getLong("pane"))
        for (stale in listOf(dest.copy(macId = "other"), dest.copy(generation = "b"), dest.copy(offline = true),
            target().workspace)) fails("stale_destination") { into(stale) }
    }

    @Test fun teamChangesStopWritesAndTimeoutsNeverReplayThem() {
        val write = WorkspaceTabEdit(WorkspaceTabOp.Save)
        var allowed = true
        val calls = mutableListOf<String>()
        fun save(revoke: Boolean) = runBlocking {
            target().send(write, rows = { allowed = !revoke; rows },
                current = { if (!allowed) throw LiveError("offline") },
                request = { method, _ -> calls += method; throw LiveError("reply_timeout") })
        }
        fails("offline") { save(true) }
        assertTrue(calls.isEmpty())
        allowed = true
        fails("reply_timeout") { save(false) }
        assertEquals(listOf("save-tab-group"), calls)
        assertThrows(CancellationException::class.java) { WorkspaceTabOp.Save.failure(CancellationException()) }
        assertFalse(WorkspaceTabOp.Save.failure(IllegalStateException("private detail")).contains("private detail"))
    }

    @Test fun cleanupRunsAfterCloseAndSkipsAStillVisibleTerminal() {
        val calls = mutableListOf<String>()
        fun close(fail: Boolean) = runBlocking {
            calls.clear()
            target().send(WorkspaceTabEdit(WorkspaceTabOp.Close), rows = { rows }, current = {},
                request = { method, _ ->
                    calls += method
                    if (fail) throw LiveError("reply_timeout")
                    JSONObject()
                },
                resolving = { all, closing ->
                    assertEquals(setOf(40L, 41L), closing)
                    closingTerminals(all, closing)
                },
                end = { ended ->
                    calls += "cleanup"
                    assertEquals(mapOf("term_a" to "a"), ended)
                })
        }
        fails("reply_timeout") { close(true) }
        assertEquals(listOf("close-tab-group"), calls)
        close(false)
        assertEquals(listOf("close-tab-group", "cleanup"), calls)
        slots.put(JSONObject("""{"surface":44,"kind":"pty","terminal_id":"term_a"}"""))
        close(false)
        assertEquals(listOf("close-tab-group"), calls)
    }

    @Test fun aSlimResolutionMustNotCloseAReplacedGroup() {
        terminal.remove("terminal_id")
        val source = target()
        var wrote = false
        fails("stale_group") {
            runBlocking {
                source.send(WorkspaceTabEdit(WorkspaceTabOp.Close), rows = { rows }, current = {},
                    resolving = { _, _ ->
                        slots.getJSONObject(1).remove("group")
                        mapOf("term_a" to "a")
                    }, request = { _, _ -> wrote = true; JSONObject() })
            }
        }
        assertFalse(wrote)
    }

    @Test fun newTabAddsExactlyTheReturnedSurfaceAndCannotReuseAnotherSlot() {
        val methods = mutableListOf<String>()
        fun open(surface: Long, revoke: Boolean = false): String? = runBlocking {
            val fresh = JSONObject(row.toString())
            fresh.getJSONArray("screens").getJSONObject(0).getJSONArray("panes").getJSONObject(0).getJSONArray("tabs")
                .put(JSONObject("""{"kind":"pty","surface":50,"tab_resource_id":"tab_new"}"""))
            methods.clear()
            target().send(WorkspaceTabEdit(WorkspaceTabOp.NewTab),
                rows = { if (methods.isEmpty()) rows else listOf(fresh) },
                current = { if (revoke && methods.isNotEmpty()) throw LiveError("offline") },
                request = { method, fields ->
                    methods += method
                    if (method == "new-tab") {
                        assertEquals(1, fields.length())
                        assertEquals(7L, fields.getLong("pane"))
                    } else {
                        assertEquals(2, fields.length())
                        assertEquals("g", fields.getString("group"))
                        assertEquals(1, fields.getJSONArray("surfaces").length())
                        assertEquals(50L, fields.getJSONArray("surfaces").getLong(0))
                    }
                    JSONObject().put("surface", surface)
                })
        }
        assertEquals("50", open(50))
        assertEquals(listOf("new-tab", "add-tabs-to-tab-group"), methods)
        fails("stale_tab") { open(40) }
        assertEquals(listOf("new-tab"), methods)
        fails("missing_tab") { open(55) }
        assertEquals(listOf("new-tab"), methods)
        fails("offline") { open(50, revoke = true) }
        assertEquals(listOf("new-tab"), methods)
    }

    @Test fun groupAppearanceAndCreationUseTheMacPaletteAndExplicitIconRemoval() {
        assertTrue(command(WorkspaceTabOp.RemoveIcon).second.let { it.has("icon") && it.isNull("icon") })
        assertTrue(command(WorkspaceTabOp.Collapse).second.getBoolean("collapsed"))
        assertFalse(command(WorkspaceTabOp.Expand).second.getBoolean("collapsed"))
        assertEquals("Dev 2", command(WorkspaceTabOp.Rename, "Dev 2").second.getString("name"))
        assertEquals("orange", command(WorkspaceTabOp.Color, "orange").second.getString("color"))
        terminal.remove("group")
        group.put("color", "red")
        val (method, fields) = command(WorkspaceTabOp.Create)
        assertEquals("create-tab-group", method)
        assertEquals("green", fields.getString("color"))
        assertEquals(40L, fields.getJSONArray("surfaces").getLong(0))
        terminal.put("pinned", true)
        fails("stale_tab") { command(WorkspaceTabOp.Create) }
    }

    @Test fun closePromptOmitsShellsPathsAndControlCharacters() {
        fun program(name: String) = tabGroupProgram(JSONObject().put("foreground_executable", name))
        assertNull(program("/bin/-zsh"))
        assertNull(program("/bin/bash"))
        assertNull(program("/private/one\ntwo"))
        assertEquals("nvim", program("/home/developer/tools/nvim"))
    }

    @Test fun reviewAccountPinCloseReopenAndDeleteStayOnTheSameMac() {
        val source = WorkspaceSource("demo", true)
        val first = WsTab("t", "zsh", "terminal", pane = "7")
        source.rows = listOf(WsItem("one", "Test", "mac", "Mac", listOf(first, WsTab("b", "Preview", "browser", pane = "7"))))
        fun edit(action: WorkspaceTabOp, name: String = "") {
            val row = source.rows.single()
            source.rows = listOf(source.editDemoGroup(WorkspaceTabTarget("demo", row, row.tabs.first()),
                WorkspaceTabEdit(action, name)))
        }
        edit(WorkspaceTabOp.Create)
        assertEquals("Red group", source.rows.single().tabs.first().group)
        edit(WorkspaceTabOp.Rename, "Build")
        edit(WorkspaceTabOp.Save)
        val saved = source.demoSavedGroups("mac").single()
        assertTrue(saved.isOpen)
        assertTrue(source.demoSavedGroups("other").isEmpty())
        edit(WorkspaceTabOp.Close)
        assertFalse(source.demoSavedGroups("mac").single().isOpen)
        fun pick(action: SavedGroupAction) {
            val row = source.rows.single()
            source.pickDemoGroup(SavedGroupTarget(action, row, row.tabs.first(), "demo"), saved.id)
        }
        pick(SavedGroupAction.Reopen)
        assertEquals("Build", source.rows.single().tabs.last().group)
        fails("already_open") { pick(SavedGroupAction.Reopen) }
        pick(SavedGroupAction.Delete)
        assertTrue(source.demoSavedGroups("mac").isEmpty())
        assertNull(source.rows.single().tabs.last().groupState?.savedId)
    }
}
