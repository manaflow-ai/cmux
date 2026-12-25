package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class WorkspaceModelsTest {
    @Test fun overviewProjectionKeepsTheRealThreeTabFixture() {
        val item = WorkspaceDemo.overviewItem(WorkspaceDemo.items.first())
        assertEquals("cmux", item.id)
        assertEquals(listOf("cmux-agent", "cmux-terminal", "cmux-browser"), item.tabs.map { it.id })
        assertEquals("SwiftUI | Apple Developer Documentation", item.tabs.last().title)
        assertEquals(3, item.tabs.size)
        assertEquals("Refactor transport layer", item.tabs.first().title)
        assertEquals("Aziz’s Mac Studio", item.mac)
    }

    private val rows = WorkspaceDemo.items

    @Test fun directRoutesOpenRequestedKind() {
        for (kind in workspaceKinds) {
            val row = requireNotNull(findWorkspace(rows, kind, demo = true))
            assertEquals(kind, row.tabs.single { it.id == row.active }.kind)
        }
        assertEquals("terminal-chat", workspaceKind("terminal-chat-closed"))
        assertEquals("screen-sharing", workspaceKind("screen-sharing-controls"))
        assertEquals("agent", workspaceKind("agent-error"))
        assertNull(findWorkspace(rows, "workspaces", true))
        assertNull(findWorkspace(rows, "search", true))
        assertNull(findWorkspace(emptyList(), "agent", false))
    }

    @Test fun openingGroupSceneKeepsPreviewLabelsOutOfOtherWorkspaces() {
        val grouped = WorkspaceDemo.withTabGroup(rows)
        val active = requireNotNull(findWorkspace(grouped, "group", true))
        assertEquals("cmux", active.id)
        assertEquals(active, findWorkspace(grouped, "workspace", true))
        assertEquals(active, findWorkspace(grouped, "group:demo-group", true))
        assertEquals(listOf("agent", "terminal", "browser"),
            active.tabs.filter { it.group == "Development" }.map { it.kind })
        assertTrue(active.tabs.take(3).all { it.screenLabel == "Main" && it.groupIcon == "terminal" })
        assertTrue(active.tabs.drop(3).all { it.group == null && it.screenLabel == "Preview" })
        assertEquals(rows.drop(1), grouped.drop(1))
        assertNull(findWorkspace(rows, "group", true))
    }

    @Test fun linksSelectOnlyTheAddressedWorkspaceOrTab() {
        val ws = rows.first().copy(publicId = "public-ws", tabs = listOf(
            WsTab("session", "Agent", "agent", pane = "pane1", publicId = "pub", group = "group1"),
            WsTab("shell", "Shell", "terminal", pane = "pane2"),
        ))
        val data = listOf(ws)
        assertEquals(ws, findWorkspace(data, "workspace:public-ws", false))
        assertEquals("session", findWorkspace(data, "tab:pub", false)?.active)
        assertEquals("session", findWorkspace(data, "agent:session", false)?.active)
        assertEquals("session", findWorkspace(data, "group:group1", false)?.active)
        assertEquals("shell", findWorkspace(data, "pane:pane2", false)?.active)
        assertNull(findWorkspace(data, "agent:shell", false))
        assertNull(findWorkspace(data, "workspace:missing", false))
    }

    @Test fun folderPresentationPreservesSpecialSectionsAndKeepsTheBlankFolderLast() {
        val needs = WsSection("needs", "Needs You", rows.take(2))
        val rest = listOf(
            rows[2].copy(folder = ""),
            rows[3].copy(folder = "~/code"),
            rows[4].copy(folder = "~/code"),
            rows[5].copy(group = "Design"),
        )
        val planned = listOf(needs, WsSection("recent", "Recent", rest))
        val shown = arrangeWorkspaceSections(planned, true, listOf("Design", "Empty"))
        assertEquals(listOf("Needs You", "Design", "code", "No Folder", "Empty"), shown.map { it.title })
        assertEquals(needs, shown.first())
        assertEquals(listOf("ios", "fleet"), shown[2].rows.map { it.id })
        assertTrue(shown.last().rows.isEmpty())
        assertEquals(shown.size, shown.distinctBy { it.id }.size)
    }

    @Test fun searchAndDuplicateRespectTabIdentity() {
        assertTrue(rows.first().matchesQuery(" CMUX  transport "))
        assertTrue(rows.first().matchesQuery("zsh"))
        assertFalse(rows.first().matchesQuery("different title"))
        val duplicate = WorkspaceDemo.duplicate(rows.first(), terminalsOnly = true)
        assertNotEquals(rows.first().id, duplicate.id)
        assertTrue(duplicate.tabs.none { it.kind.contains("browser") })
        assertTrue(duplicate.tabs.none { it.id in rows.first().tabs.map { tab -> tab.id } })
        assertTrue(duplicate.tabs.any { it.id == duplicate.active })
    }
}

class WorkspaceActionsTest {
    private val source = WorkspaceSource("demo", true)
    private val mac = WorkspaceDemo.macs.first()

    @Test fun changesTargetOnlyTheOwningWorkspace() {
        val before = source.rows
        val row = before.first()
        source.applyDemoAction("rename", "Renamed", row, mac, null)
        assertEquals("Renamed", source.rows.first().name)
        assertEquals(before.drop(1), source.rows.drop(1))
        source.applyDemoAction("close", "", source.rows.first(), mac, null)
        assertEquals(before.drop(1), source.rows)
        assertEquals(before, WorkspaceDemo.items)
    }

    @Test fun neverApplyDemoWritesToALiveTeam() {
        val live = WorkspaceSource("team", false)
        assertThrows(IllegalStateException::class.java) {
            live.applyDemoAction("create", "terminal", null, mac, null)
        }
        assertTrue(live.rows.isEmpty())
    }

    @Test fun closingOneWorkspaceForgetsItsPhoneStateAndKeepsOtherMacs() {
        val first = source.rows.first()
        val sameKeyOnAnotherMac = first.copy(macId = "other")
        val otherTab = first.tabs.last().id
        source.rememberTab(first)
        source.rememberTab(sameKeyOnAnotherMac.copy(active = otherTab))
        source.tabMemory(first)
        source.tabMemory(sameKeyOnAnotherMac)
        source.macBrowserTabs[first.browserKey("9")] = true
        source.macBrowserTabs[sameKeyOnAnotherMac.browserKey("9")] = true
        source.applyDemoAction("close", "", first, mac, null)
        assertEquals(mapOf(("other" to first.id) to otherTab), source.selectedTabs.toMap())
        assertEquals(setOf("other" to first.id), source.localTabs.keys)
        assertEquals(setOf(sameKeyOnAnotherMac.browserKey("9")), source.macBrowserTabs.keys)
    }

    @Test fun explicitlySelectedAndClosedTabsWinWhenTheInitialReadArrivesLate() {
        val live = WorkspaceSource("team", false)
        val (chosen, closed, untouched) = source.rows
        val picked = chosen.copy(waiting = false, active = chosen.tabs.last().id)
        val selectedKey = chosen.macId to chosen.id
        val closedKey = closed.macId to closed.id
        val untouchedKey = untouched.macId to untouched.id
        live.rememberTab(picked)
        live.forgetWorkspaces(listOf(closed))
        val changes = mutableMapOf<Pair<String, String>, String?>()
        live.restoreTabs(mapOf(
            selectedKey to chosen.tabs.first().id,
            closedKey to closed.tabs.first().id,
            untouchedKey to untouched.tabs.last().id,
        )) { key, tab -> changes[key] = tab }
        assertEquals(picked.active, live.opening(picked.copy(active = chosen.active)).active)
        assertEquals(untouched.tabs.last().id, live.opening(untouched).active)
        assertFalse(live.selectedTabs.containsKey(closedKey))
        assertEquals(mapOf(selectedKey to picked.active, closedKey to null), changes)
        changes.clear()
        live.rememberTab(picked)
        assertTrue(changes.isEmpty())
        live.rememberTab(chosen)
        assertEquals(mapOf(selectedKey to chosen.active), changes)
        live.forgetWorkspaces(listOf(chosen))
        assertTrue(changes.containsKey(selectedKey))
        assertNull(changes[selectedKey])
    }

    @Test fun reviewAccountNeverLoadsOrWritesRealSelections() {
        val first = source.rows.first()
        source.restoreTabs(mapOf((first.macId to first.id) to "private")) { _, _ -> fail() }
        assertTrue(source.selectedTabs.isEmpty())
        source.rememberTab(first)
    }

    @Test fun waitingTabWinsOverLastUsedOnThisPhone() {
        val row = source.rows.first()
        val terminal = row.tabs.first { it.kind == "terminal" }
        source.rememberTab(row.copy(active = terminal.id))
        assertEquals(row.tabs.first { it.unread }.id, source.opening(row).active)
        assertEquals(terminal.id, source.opening(row.copy(waiting = false)).active)
        assertEquals(row.active, source.opening(row.copy(waiting = false, tabs = row.tabs - terminal)).active)
    }
}

class WorkspaceTrackTest {
    @Test fun wholeListAndPageWindowUseDifferentRanges() {
        val whole = workspaceTrack(total = 1000, first = 420, paged = false)
        val window = workspaceTrack(total = 1000, first = 420, paged = true)
        assertEquals(WorkspaceTrack(0, 1000), whole)
        assertEquals(WorkspaceTrack(300, 300), window)
        assertEquals(300, window.target(-1f, 10))
        assertEquals(590, window.target(2f, 10))
        assertEquals(0f, window.fraction(300, 10), .0001f)
        assertEquals(1f, window.fraction(590, 10), .0001f)
        assertEquals(0, workspaceTrack(0, 0, true).target(1f, 0))
    }
}
