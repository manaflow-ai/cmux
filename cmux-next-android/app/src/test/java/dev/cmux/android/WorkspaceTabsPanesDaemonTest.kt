package dev.cmux.android

import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WorkspaceTabsPanesDaemonTest {
    private val row = JSONObject(
        """{"id":4,"key":"one","resource_id":"ws_1","registry_id":"session","generation":"abc","macId":"mac",
        "screens":[{"id":3,"active":true,"active_pane":7,"panes":[
            {"id":7,"resource_id":"pane_7","tabs":[
                {"kind":"pty","surface":40,"tab_resource_id":"tab_a","title":"Build"},
                {"kind":"browser","surface":41,"tab_resource_id":"tab_b"}]},
            {"id":8,"resource_id":"pane_8","tabs":[
                {"kind":"pty","surface":42,"tab_resource_id":"tab_c"},
                {"kind":"conversation","surface":43,"conversation":{"page":"settings"}},
                {"kind":"pty","surface":44,"tab_resource_id":"tab_d"}]}]},
            {"id":4,"active":false,"panes":[{"id":9,"resource_id":"pane_9","tabs":[
                {"kind":"pty","surface":45,"tab_resource_id":"tab_e"}]}]}]}"""
    )
    private val ws = requireNotNull(daemonWorkspace(row))
    private val tab = ws.tabs.first()
    private fun targets(seen: WsItem = ws) = PaneTargets(seen, listOf(row))
    private fun fails(code: String, action: () -> Unit) {
        assertEquals(code, assertThrows(LiveError::class.java) { action() }.code)
    }
    private fun undo() = JSONObject(
        """{"undone":false,"confirmation_required":true,"screen":3,"revision":213,"closes_panes":[8,10]}"""
    )

    @Test fun undoConfirmationUsesTheOriginalScreenPaneAndRevision() {
        val initial = targets().undoParams("7", null)
        assertEquals(7L, initial.getLong("pane"))
        assertEquals(1, initial.length())
        val pending = requireNotNull(paneUndoReply(ws, "7", 3, undo()).pending)
        assertEquals(2, pending.closing)
        val confirmed = targets().undoParams("7", pending)
        assertEquals(7L, confirmed.getLong("pane"))
        assertEquals(213L, confirmed.getLong("revision"))
        assertEquals(true, confirmed.getBoolean("confirm_close"))
        assertNull(paneUndoReply(ws, "7", 3,
            JSONObject("""{"undone":true,"revision":214,"screen":3}""")).pending)
        fails("layout-undo-stale") { targets().undoParams("9", null) }
        fails("layout-undo-stale") { targets().undoParams("8", pending) }
        fails("layout-undo-stale") { targets().undoParams("7", pending.copy(screen = 4)) }
        fails("layout-undo-stale") {
            targets().undoParams("7", pending.copy(workspace = ws.copy(generation = "different")))
        }
    }

    @Test fun undoRejectsAmbiguousAndMalformedReplies() {
        fails("stale_pane") { paneUndoReply(ws, "7", 4, undo()) }
        val invalid = listOf(
            undo().put("undone", true), undo().put("confirmation_required", false),
            undo().put("undone", 0), undo().put("screen", true), undo().put("screen", "3"),
            undo().put("revision", -1), undo().put("revision", 1.5), undo().put("revision", false),
            undo().apply { remove("revision") },
            undo().put("closes_panes", JSONArray()), undo().put("closes_panes", JSONArray("[1,true]")),
            undo().put("closes_panes", JSONArray("[-2]")), undo().put("closes_panes", JSONArray("[1.5]")),
        )
        for (data in invalid) fails("invalid_reply") { paneUndoReply(ws, "7", 3, data) }
    }

    @Test fun sameNumericAddressesCannotRetargetAnotherWorkspacePaneOrTab() {
        for (other in listOf(ws.copy(generation = "other"), ws.copy(session = "other"),
            ws.copy(publicId = "ws_2"), ws.copy(macId = "other"))) {
            fails("stale_workspace") { targets(other) }
        }
        fails("stale_workspace") { PaneTargets(ws, listOf(row, row)) }
        for (other in listOf(tab.copy(publicId = "tab_x"), tab.copy(panePublicId = "pane_x"),
            tab.copy(agentSession = "other"), tab.copy(surface = "46"))) {
            fails("stale_pane") { targets(ws.copy(tabs = listOf(other) + ws.tabs.drop(1))).pane("7") }
            fails("stale_tab") { targets().tabMove("move", "8", "", other) }
        }
        fails("stale_pane") { targets(ws.copy(tabs = ws.tabs.drop(1))).pane("7") }
        fails("missing_pane") { targets().pane("99") }
    }

    @Test fun swapsAndTabMovesStayOnOneScreen() {
        val swap = targets().swapParams("7", "8")
        assertEquals(7L, swap.getLong("pane"))
        assertEquals(8L, swap.getLong("target"))
        assertFalse(swap.has("dir"))
        for (direction in listOf("left", "right", "up", "down")) {
            val params = targets().swapParams("7", direction)
            assertEquals(direction, params.getString("dir"))
            assertFalse(params.has("target"))
        }
        fails("different_pane") { targets().swapParams("7", "7") }
        fails("different_pane") { targets().swapParams("7", "9") }
        fails("stale_tab") { targets().tabMove("move", "9", "", tab) }
        fails("same_pane") { targets().tabMove("move", "7", "", tab) }
    }

    @Test fun appendCountsPhysicalSlotsAndCloseRefusesHiddenTabs() {
        val (method, fields) = targets().tabMove("move", "8", "", tab)
        assertEquals("move-tab", method)
        assertEquals(40L, fields.getLong("surface"))
        assertEquals(8L, fields.getLong("pane"))
        assertEquals(3, fields.getInt("index"))
        assertEquals(listOf(40L, 41L), targets().wholePane("7", closing = true))
        assertEquals(listOf(42L, 44L), targets().wholePane("8", closing = false))
        fails("stale_tab") { targets().wholePane("8", closing = true) }
        fails("only_pane") { targets().wholePane("9", closing = true) }
    }

    @Test fun splitColumnAndDockUseDaemonEdgeAndWidth() {
        for ((side, edge) in mapOf("left" to "left", "right" to "right", "up" to "top", "down" to "bottom")) {
            val (split, fields) = targets().tabMove("move-split", "7", side, tab)
            assertEquals("move-tab-to-split", split)
            assertEquals(edge, fields.getString("edge"))
            assertEquals(40L, fields.getLong("surface"))
            assertEquals(7L, fields.getLong("pane"))
            val (column, options) = targets().tabMove("move-dock", "7", edge, tab)
            assertEquals("move-tab-to-column", column)
            assertEquals(if (side == "left") .5 else .3, options.getDouble("width"), .0001)
            assertEquals(edge, options.getJSONObject("dock").getString("edge"))
            assertEquals("docked", options.getJSONObject("dock").getString("mode"))
        }
        val (column, plain) = targets().tabMove("move-column", "7", "", tab)
        assertEquals("move-tab-to-column", column)
        assertFalse(plain.has("dock"))
        assertFalse(plain.has("width"))
        fails("invalid_direction") { targets().tabMove("move-dock", "7", "up", tab) }
        fails("invalid_direction") { targets().tabMove("move-split", "7", "bottom", tab) }
        fails("only_tab") { targets().tabMove("move-split", "9", "up", ws.tabs.last()) }
    }

    @Test fun aSplitCannotSwapAnExistingPaneOrAnotherScreen() {
        fun split(screen: Int): JSONObject = JSONObject(row.toString()).apply {
            getJSONArray("screens").getJSONObject(screen).getJSONArray("panes")
                .put(JSONObject("""{"id":10,"resource_id":"pane_10","tabs":[{"kind":"pty","surface":46}]}"""))
        }
        val opened = targets().openedPane("7", "46", listOf(split(0)))
        assertEquals("10", opened.pane)
        assertEquals("46", opened.surface)
        fails("stale_pane") { targets().openedPane("7", "46", listOf(split(1))) }
        fails("stale_pane") { targets().openedPane("7", "42", listOf(split(0))) }
        fails("missing_tab") { targets().openedPane("7", "47", listOf(split(0))) }
        fails("stale_workspace") {
            targets().openedPane("7", "46", listOf(split(0).put("generation", "new")))
        }
    }

    private fun afterTransfer(count: Int): List<JSONObject> {
        val source = JSONObject(row.toString())
        val tabs = source.getJSONArray("screens").getJSONObject(0).getJSONArray("panes")
            .getJSONObject(0).getJSONArray("tabs")
        val moved = JSONArray()
        repeat(count) { moved.put(tabs.remove(0)) }
        val created = JSONObject(
            """{"id":5,"key":"two","macId":"mac","registry_id":"session","generation":"abc","resource_id":"ws_2",
            "screens":[{"id":6,"active":true,"panes":[{"id":12,"resource_id":"pane_12","tabs":$moved}]}]}"""
        )
        return listOf(source, created)
    }

    @Test fun transferNamesNewWorkspaceAndMovesRemainingTabsInOrder() = runBlocking {
        val methods = mutableListOf<String>()
        val created = transferPane(ws, "7", listOf(row), { afterTransfer(methods.size) }) { method, params ->
            methods += method
            if (methods.size == 1) {
                assertEquals("Build", params.getString("name"))
                assertEquals(40L, params.getLong("surface"))
            } else {
                assertEquals(5L, params.getLong("workspace"))
                assertEquals(41L, params.getLong("surface"))
            }
            JSONObject().put("surface", params.getLong("surface")).put("workspace", 5).put("key", "two")
        }
        assertEquals(listOf("move-tab-to-new-workspace", "move-tab-to-workspace"), methods)
        assertEquals("two", created.id)
        assertEquals(listOf("40", "41"), created.tabs.map { it.surface })
    }

    @Test fun transferStopsAtTheFirstStaleReplyOrChangedDestination() {
        val valid = JSONObject("""{"surface":40,"workspace":5,"key":"two"}""")
        fun rejected(reply: JSONObject = valid, fresh: List<JSONObject> = afterTransfer(1)) {
            var count = 0
            fails("stale_workspace") {
                runBlocking {
                    transferPane(ws, "7", listOf(row), { fresh }) { _, _ ->
                        count++
                        reply
                    }
                }
            }
            assertEquals(1, count)
        }
        rejected(JSONObject(valid.toString()).put("surface", 41))
        rejected(JSONObject(valid.toString()).put("workspace", 4))
        rejected(JSONObject(valid.toString()).put("key", "one"))
        rejected(fresh = afterTransfer(1).also { it.last().put("generation", "other") })
        rejected(fresh = afterTransfer(1).also { it.last().put("key", "three") })
    }
}
