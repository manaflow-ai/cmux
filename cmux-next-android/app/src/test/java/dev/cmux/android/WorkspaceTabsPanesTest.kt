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
}
