package dev.cmux.android

import androidx.compose.runtime.snapshots.Snapshot
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WorkspaceTabsPanesTest {
    private val a = WsTab("chat-a", "First chat", "agent", pane = "1", surface = "8")
    private val b = WsTab("chat-b", "Second chat", "agent", pane = "1", surface = "9")
    private val shell = WsTab("shell", "Terminal", "terminal", pane = "2", surface = "10")
    private val ws = WsItem("demo", "Work", "mac", "My Mac", listOf(a, b, shell), active = b.id)

    @Test
    fun neighbourChatsInOnePaneDoNotWriteLayoutDuringMeasurement() {
        val memory = WorkspacePaneMemory()
        val prior = memory.project(ws)
        memory.edit(ws, prior.copy(names = prior.names + ("1" to "Chats")), ws)
        var writes = 0
        val snapshot = Snapshot.takeMutableSnapshot(writeObserver = { writes++ })
        try {
            snapshot.enter {
                repeat(100) {
                    val first = memory.project(ws.copy(active = a.id))
                    val second = memory.project(ws.copy(active = b.id))
                    assertEquals("Chats", first.title("1"))
                    assertEquals(setOf(a.id, shell.id), first.shown)
                    assertEquals(setOf(b.id, shell.id), second.shown)
                    assertEquals(first.focus, second.focus)
                    assertEquals(first.root, second.root)
                }
            }
        } finally {
            snapshot.dispose()
        }
        assertEquals(0, writes)
        assertEquals(ws, memory.undo(ws))
        assertFalse(memory.canUndo(ws))
    }

    @Test
    fun splitChangesKeepOtherDividersAndRespectStepLimits() {
        val first = PaneNode.Split(false, PaneNode.Leaf("1"), PaneNode.Leaf("2"), 85)
        val second = PaneNode.Leaf("3")
        val tree = PaneNode.Split(false, first, second, 40)
        assertTrue(first.canStep(1))
        assertFalse(first.stepped(1).canStep(1))
        assertFalse(first.stepped(-100).canStep(-1))
        assertEquals(90, first.stepped(1).stepped(1).percent)
        assertEquals(10, first.stepped(-100).percent)
        val changed = tree.replacing { if (it == first) first.stepped(-1) else null }
        assertEquals(listOf(40, 80), changed.splits().map { it.percent })
        assertEquals(listOf(67, 50), tree.equalized().splits().map { it.percent })
        assertEquals(first, tree.keep(setOf("1", "2")))
        assertEquals(second, tree.keep(setOf("3")))
        assertNull(tree.keep(emptySet()))
    }

    @Test
    fun staleLayoutUndoCannotReopenTabsRemovedElsewhere() {
        val memory = WorkspacePaneMemory()
        val closed = ws.copy(tabs = listOf(shell), active = shell.id)
        memory.edit(ws, memory.project(closed), closed)
        assertTrue(memory.canUndo(closed))
        assertNull(memory.undo(closed.copy(tabs = emptyList())))
        assertEquals(ws, memory.undo(closed))
        assertEquals(setOf(b.id, shell.id), memory.project(ws).shown)
    }

    @Test
    fun actualMacLayoutSkipsDeadPanesAndUsesHostFocusAndZoom() {
        val row = JSONObject(
            """{"macId":"mac","key":"demo","screens":[
                {"active":true,"active_pane":2,"zoomed_pane":1,
                 "layout":{"type":"split","dir":"down","ratio":0.4,
                     "a":{"type":"stack","panes":[1,3],"expanded":3},
                     "b":{"type":"leaf","pane":2}},
                 "panes":[{"id":1,"name":"Build","active_tab":0,"tabs":[{"surface":8},{"surface":9}]},
                          {"id":2,"active_tab":0,"tabs":[{"surface":10}]},
                          {"id":3,"dead":true}]}
            ]}"""
        )
        val view = livePaneView(ws, listOf(row))
        assertEquals("Build", view.title("1"))
        assertEquals("Pane 2", view.title("2"))
        assertEquals(setOf("1","2"), view.names.keys)
        assertEquals("2", view.focus)
        assertEquals(setOf("1"), view.zoomed)
        assertEquals(setOf(a.id, shell.id), view.shown)
        assertEquals(PaneNode.Split(true, PaneNode.Leaf("1"), PaneNode.Leaf("2"), 40), view.root)
        assertTrue(livePaneView(ws.copy(generation = "changed"), listOf(row)).names.isEmpty())
        assertTrue(livePaneView(ws.copy(macId = "different"), listOf(row)).names.isEmpty())
    }

    @Test
    fun resizeOnANonGridFractionSnapsAndFencesChangedLayouts() {
        val split = PaneNode.Split(false, PaneNode.Leaf("1"), PaneNode.Leaf("2"), 67, 81, 2.0 / 3.0)
        val view = PaneView(split, "1", screen = "screen")
        val params = paneRatioEdits(view, view, split, -1, 47).single()
        assertEquals(81, params.getInt("split"))
        assertEquals(47, params.getInt("transaction"))
        assertEquals(.60, params.getDouble("ratio"), .00001)
        assertEquals(.70, paneRatioEdits(view, view, split, 1, 47).single().getDouble("ratio"), .00001)
        assertThrows(LiveError::class.java) { paneRatioEdits(view, view.copy(screen = "new"), split, 1, 47) }
        assertThrows(LiveError::class.java) { paneRatioEdits(view, view, split.copy(split = 82), 1, 47) }
        assertThrows(LiveError::class.java) {
            paneRatioEdits(view, view.copy(dividers = emptyList()), split, 1, 47)
        }
    }

    @Test
    fun equalizeWritesOnlyChangedDividersWithOneTransaction() {
        val child = PaneNode.Split(false, PaneNode.Leaf("1"), PaneNode.Leaf("2"), 30, 5)
        val root = PaneNode.Split(false, child, PaneNode.Leaf("3"), 50, 4)
        val view = PaneView(root, "1", screen = "main")
        val commands = paneRatioEdits(view, view, null, 0, 23)
        assertEquals(listOf(4,5), commands.map { it.getInt("split") })
        assertTrue(commands.all { it.getInt("transaction") == 23 })
        assertEquals(2.0 / 3.0, commands.first().getDouble("ratio"), .00001)
        assertEquals(.5, commands.last().getDouble("ratio"), .00001)
        val equal = PaneView(root.equalized(), "1", screen = "main")
        assertTrue(paneRatioEdits(equal, equal, null, 0, 23).isEmpty())
    }

    @Test
    fun viewportColumnsExcludeCompatibilityDividersAndDockedTargets() {
        val raw = JSONObject(
            """{"macId":"mac","key":"demo","screens":[
              {"id":12,"active":true,"active_pane":2,"panes":[{"id":1},{"id":2},{"id":3}],
               "layout":{"type":"split","dir":"right","split":7,"ratio":0.7,
                         "a":{"type":"leaf","pane":1},"b":{"type":"leaf","pane":2}},
               "columns":[{"width":0.9,"layout":{"type":"leaf","pane":1},
                          "dock":{"edge":"left","mode":"overlay"}},
                          {"width":0.5,"rows":[{"height":200,"layout":{"type":"leaf","pane":2}},
                                                 {"height":700,"layout":{"type":"leaf","pane":3}}]}]}
            ]}"""
        )
        val view = livePaneView(ws, listOf(raw))
        assertEquals(7L, view.root?.splits()?.single()?.split)
        assertTrue(view.dividers.isEmpty())
        assertEquals("3" to "right", view.autoSplit)
    }

    @Test
    fun expandedStackShowsOnePaneWhileSwapAndResizeSeeEveryMember() {
        val raw = JSONObject(
            """{"macId":"mac","key":"demo","screens":[
              {"id":20,"active":true,"active_pane":3,
               "panes":[{"id":1},{"id":2},{"id":3},{"id":4}],
               "layout":{"type":"split","split":14,"dir":"right",
                         "a":{"type":"stack","panes":[1,3],"expanded":3},
                         "b":{"type":"split","split":15,"dir":"down",
                              "a":{"type":"leaf","pane":2},"b":{"type":"leaf","pane":4}}}},
              {"id":21,"name":"Other","panes":[{"id":7}],"layout":{"type":"leaf","pane":7}}
            ]}"""
        )
        val view = livePaneView(ws, listOf(raw))
        assertEquals("3" to "down", view.autoSplit)
        assertEquals(listOf("1","3"), view.dividers.first().first.ids())
        assertEquals(setOf("right"), view.swapsFor("1"))
        assertEquals(setOf("right"), view.swapsFor("3"))
        assertEquals(setOf("left","up"), view.swapsFor("4"))
        assertTrue(view.swapsFor("7").isEmpty())
        assertEquals("Pane 1", view.title("7"))
        assertEquals("Other · Pane 1", view.heading("7"))
    }

    @Test
    fun automaticSplitUsesFirstScrollingPaneWhenLayoutIsAbsentAndNeverPicksADock() {
        val raw = JSONObject("""{"macId":"mac","key":"demo","screens":[
            {"id":19,"active":true,"panes":[{"id":8},{"id":1}]}
        ]}""")
        assertEquals("8" to "right", livePaneView(ws, listOf(raw)).autoSplit)
        val screen = raw.getJSONArray("screens").getJSONObject(0)
        screen.put("columns", org.json.JSONArray("""[{"width":0.5,"layout":{"type":"leaf","pane":8},
            "dock":{"edge":"left","mode":"docked"}}]"""))
        assertEquals("1" to "right", livePaneView(ws, listOf(raw)).autoSplit)
        screen.put("panes", org.json.JSONArray("""[{"id":8}]"""))
        assertNull(livePaneView(ws, listOf(raw)).autoSplit)
    }
}
