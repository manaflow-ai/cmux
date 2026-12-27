package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class WorkspaceHistoryTest {
    private fun group(mac: String, id: String, collapsed: Boolean) = WsSection(
        "group/$mac/$id", "Group", emptyList(), group = "Group", macId = mac, groupId = id, folded = collapsed,
    )

    private fun row(path: String, time: Long) = WsItem(
        "ws$time", "Workspace", "mac", "Mac", listOf(WsTab("tab", "Chat", "agent")),
        folder = path, lastActivityAt = time,
    )

    @Test fun emptyGroupsLearnTheFirstMacFoldOnlyAndNeverLearnPlaceholders() {
        val history = WorkspaceHistory(false)
        val writes = mutableListOf<WorkspaceHistoryChange>()
        history.restore(WorkspaceHistoryState()) { writes.add(it) }
        val closed = group("one", "itm_g_a/nested", true)
        val open = group("two", "itm_g_a/nested", false)
        history.learn(listOf(closed, open, group("one", "itm_g_pending-new", true)))
        history.learn(listOf(closed.copy(folded = false), open.copy(folded = true)))
        assertEquals(setOf(closed.id, "open/${open.id}"), history.state.folds)
        assertEquals(listOf(WorkspaceHistoryChange(mapOf(closed.id to true, open.id to false), learned = true)), writes)
        history.setFolds(history.state.folds.withWorkspaceFold(closed.id, false))
        history.learn(listOf(closed))
        assertFalse(closed.isFolded(history.state.folds))
        assertEquals(mapOf(closed.id to false), writes.last().folds)
        assertFalse(writes.last().learned)
    }

    @Test fun initialMacStateLosesToStoredFoldsAndEarlyTapsWinOverBoth() {
        val a = group("one", "a", true)
        val b = group("one", "b", true)
        val history = WorkspaceHistory(false)
        history.learn(listOf(a, b))
        history.setFolds(history.state.folds.withWorkspaceFold(b.id, false))
        val updates = mutableListOf<WorkspaceHistoryChange>()
        history.restore(WorkspaceHistoryState(setOf("open/${a.id}", b.id))) { updates.add(it) }
        assertEquals(setOf("open/${a.id}", "open/${b.id}"), history.state.folds)
        assertEquals(listOf(WorkspaceHistoryChange(mapOf(b.id to false))), updates)
    }

    @Test fun recentChoicesAreUniquePerMacAndReplayOverALateDiskRead() {
        val history = WorkspaceHistory(false)
        history.use("one", "~/new")
        history.use("one", "/old")
        history.use("one", "/old")
        history.use("two", "/second")
        history.use("two", "relative")
        history.use("two", "/unsafe\npath")
        history.restore(WorkspaceHistoryState(folders = mapOf(
            "one" to listOf("/old", "/1", "/2", "/3", "/4"),
        ))) {}
        assertEquals(listOf("/old", "~/new", "/1", "/2", "/3"), history.state.folders["one"])
        assertEquals(listOf("/second"), history.state.folders["two"])
        assertNull(history.state.folders["unrelated"])
    }

    @Test fun recentClosedFoldersAreExplicitChoicesOnly() {
        val rows = listOf(row("~/busy", 5), row("~/chosen", 1), row("~/offline", 6).copy(offline = true))
        val used = listOf("~/closed", "~/chosen")
        assertEquals(listOf("~/closed", "~/chosen", "~/busy"), workspaceRecentFolders(rows, used))
        assertEquals("~/chosen", workspacePillFolder(rows, used))
        assertEquals("~/busy", workspacePillFolder(rows, listOf("~/closed", "~/offline")))
        assertNull(workspacePillFolder(emptyList(), used))
        assertEquals(used, workspaceRecentFolders(emptyList(), used))
    }

    @Test fun previewIsInMemoryAndCannotImportOrExportLiveData() {
        val history = WorkspaceHistory(true)
        history.restore(WorkspaceHistoryState(setOf("group/live/real"))) { error("unexpected persistence") }
        assertTrue(history.state.folds.isEmpty())
        history.setFolds(setOf("group/demo/group"))
        history.use("demo", "~/sample")
        assertEquals(listOf("~/sample"), history.state.folders["demo"])
        assertFalse(persistentWorkspaceFold("group/mac/pending-draft"))
        assertFalse(persistentWorkspaceFold("group//invalid"))
        assertFalse(persistentWorkspaceFold("empty/preview"))
        assertTrue(persistentWorkspaceFold("folder/mac//Users/test/projects"))
    }
}
