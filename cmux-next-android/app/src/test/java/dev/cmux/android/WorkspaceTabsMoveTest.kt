package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class WorkspaceTabsMoveTest {
    private val tab = WsTab("id", "zsh", "terminal", pane = "3")
    private val web = WsTab("web", "Browser", "browser", url = "https://www.example.com/overview", pane = "3")
    private val source = WsItem("one", "cmux", "m1", "Studio", listOf(tab, web), tab.id, folder = "/code/cache")
    private val other = WsItem("two", "docs", "m1", "Studio", listOf(WsTab("docs", "Docs", "browser", pane = "4")))

    @Test fun pickerNeverOffersAnotherMacTheSourceOrAnUnavailableWorkspace() {
        val rows = listOf(source, other, other.copy(macId = "m2"), other.copy(id = "three", offline = true),
            other.copy(id = "four", isHome = true))
        assertEquals(listOf(other), source.moveDestinations(rows))
        val all = source.tabCommands(tab, true, emptyList(), hasDestinations = true)
        assertTrue(all.drawerRows(tab.kind).any { it.command == TabCommand.Move })
        assertFalse(all.drawerRows(tab.kind).any { it.command == TabCommand.Promote })
        assertTrue(all.any { it.command == TabCommand.Promote })
        assertFalse(source.copy(isHome = true).tabCommands(tab, true, emptyList()).any { it.command == TabCommand.Promote })
    }

    @Test fun aReusedWorkspaceOrSurfaceIsRejectedBeforeAnyWrite() {
        val fresh = tab.copy(surface = "42", publicId = "tab_42")
        val ws = source.editTab(fresh).copy(generation = "incarnation")
        assertSame(ws, ws.requireMoveSource(fresh, listOf(ws)))
        for (stale in listOf(ws.copy(generation = "other"), ws.copy(macId = "other"),
                ws.editTab(fresh.copy(publicId = "tab_043")), ws.editTab(fresh.copy(surface = "43")))) {
            assertThrows(LiveError::class.java) { ws.requireMoveSource(fresh, listOf(stale)) }
        }
    }

    @Test fun promotionNamesPreferTheLastWorkspaceThenPageOrTerminalDirectory() {
        assertEquals("cmux", source.copy(tabs = listOf(tab)).promotedName(tab))
        assertEquals("example.com", source.promotedName(web))
        assertEquals("cache", source.promotedName(tab))
        assertEquals("debugger", source.promotedName(tab.copy(title = "debugger\nextra line")))
        assertEquals(80, source.promotedName(web.copy(title = "x".repeat(120)))?.length)
    }

    @Test fun aDemoMoveTransfersOnlyTheChosenTabToTheDestinationPane() {
        val store = WorkspaceSource("demo", true)
        store.rows = listOf(source, other)
        val landed = store.moveDemoTab(source, tab, other)
        assertEquals(listOf(web), store.rows.first().tabs)
        assertEquals(listOf("docs", "id"), landed.tabs.map { it.id })
        assertEquals("4", landed.tabs.last().pane)
        assertEquals(tab.id, landed.active)
        assertEquals(1, store.rows.flatMap { it.tabs }.count { it.id == tab.id })
    }
}
