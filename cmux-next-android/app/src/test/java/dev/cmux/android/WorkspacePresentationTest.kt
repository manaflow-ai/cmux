package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class WorkspacePresentationTest {
    private val row = WorkspaceDemo.items.first()

    @Test fun foldUnfoldPreservesDetailAndNeverHidesBothColumns() {
        val open = WorkspaceLayout(840, 940, row, sidebar = true)
        assertTrue(open.showList && open.showDetail)
        assertFalse(open.immersive)
        val hidden = open.copy(sidebar = false)
        assertTrue(!hidden.showList && hidden.showDetail)
        val folded = hidden.copy(width = 380)
        assertTrue(folded.immersive)
        assertEquals(row, folded.selected)
        assertTrue(folded.copy(width = 840, sidebar = true).showList)
        assertTrue(hidden.copy(selected = null).showList)
        assertFalse(WorkspaceLayout(840, 440, row, true).wide)
    }

    @Test fun wideSidebarKeepsTheAgentAndCapsItsPortraitWidth() {
        // A prior terminal selection must not change the direct agent link.
        val items = WorkspaceDemo.items.map { item ->
            item.copy(active = item.tabs.first { it.kind == "terminal" }.id)
        }
        val agent = requireNotNull(findWorkspace(items, "agent", true))
        assertEquals("cmux-agent", agent.active)
        val split = WorkspaceLayout(820, 1180, agent, sidebar = true)
        assertTrue(split.showList && split.showDetail && split.highlights(agent))
        assertEquals(320, split.listWidth)
        assertEquals(320, split.copy(width = 1180, height = 820).listWidth)
        assertEquals(252, split.copy(width = 600).listWidth)
        assertFalse(split.copy(width = 599).showList)
        assertFalse(split.copy(height = 479).showList)
    }

    @Test fun toolbarContrastsWithThePageUnderIt() {
        assertTrue(workspaceToolbarDark("terminal", darkTheme = false))
        assertTrue(workspaceToolbarDark("screen-sharing", darkTheme = false))
        assertFalse(workspaceToolbarDark("agent", darkTheme = false))
        assertFalse(workspaceToolbarDark(null, darkTheme = false))
        assertTrue(workspaceToolbarDark("agent", darkTheme = true))
    }

    @Test fun backFromRoutedWorkspaceRestoresNavigationAndList() {
        val routed = requireNotNull(findWorkspace(WorkspaceDemo.items, "workspace:cmux", true))
        val detail = WorkspaceLayout(400, 740, routed, sidebar = false)
        assertTrue(detail.immersive)
        assertFalse(detail.showList)
        val back = detail.copy(selected = null)
        assertFalse(back.immersive)
        assertFalse(back.showDetail)
        assertTrue(back.showList)
    }

    @Test fun selectionOnlyMarksVisibleDetailOnTheSameMac() {
        val split = WorkspaceLayout(870, 760, row, true)
        assertTrue(split.highlights(row))
        assertFalse(split.highlights(row.copy(macId = "other")))
        assertFalse(split.copy(selected = null).highlights(row))
        val phone = split.copy(width = 360)
        assertFalse(phone.highlights(row))
        assertFalse(phone.copy(selected = null).highlights(row))
    }

    @Test fun closedWorkspaceExitsAfterAnAuthoritativeListOnly() {
        val remainder = WorkspaceDemo.items.drop(1) + row.copy(macId = "other")
        assertFalse(workspaceClosed(row.macId, row.id, remainder, loading = true, failed = false))
        assertFalse(workspaceClosed(row.macId, row.id, remainder, loading = false, failed = true))
        assertFalse(workspaceClosed(row.macId, row.id, remainder + row.copy(tabs = emptyList()), false, false))
        assertTrue(workspaceClosed(row.macId, row.id, remainder, loading = false, failed = false))
        assertFalse(workspaceClosed(null, null, remainder, loading = false, failed = false))
    }

    @Test fun updatingWaitsTenSecondsAndYieldsToConnectionOrPull() {
        assertNull(workspaceNotice(null, true, true, false, 9_999L))
        assertEquals("Updating…", workspaceNotice(null, true, true, false, 10_000L))
        assertNull(workspaceNotice(null, false, true, false, 10_000L))
        assertNull(workspaceNotice(null, true, false, false, 10_000L))
        assertNull(workspaceNotice(null, true, true, true, 10_000L))
        assertEquals("Reconnecting…", workspaceNotice("Reconnecting…", true, true, false, 10_000L))
    }

    @Test fun cachedEmptyMacStaysEmptyDuringReconnect() {
        assertEquals(WorkspaceInbox.Loading, workspaceInbox(false, true, false, false, true, false, false))
        assertEquals(WorkspaceInbox.Empty, workspaceInbox(false, false, false, false, true, false, true))
        assertEquals(WorkspaceInbox.Empty, workspaceInbox(false, true, false, false, true, false, true))
    }

    @Test fun emptyStatesDistinguishMissingMacOfflineEmptySearchAndFailure() {
        assertEquals(WorkspaceInbox.NoMacs, workspaceInbox(false, false, false, false, false, false, false))
        assertEquals(WorkspaceInbox.Offline, workspaceInbox(false, false, false, false, true, true, false))
        assertEquals(WorkspaceInbox.Empty, workspaceInbox(false, false, false, false, true, false, false))
        assertEquals(WorkspaceInbox.Error, workspaceInbox(false, false, true, false, true, false, false))
        assertEquals(WorkspaceInbox.NoSearchResults, workspaceInbox(false, false, false, true, true, false, false))
    }

    @Test fun initialRowsReplaceSkeletonWithoutIntermediateEmptyPage() {
        val phases = listOf(
            workspaceInbox(false, true, false, false, false, false, false),
            workspaceInbox(false, true, false, false, true, false, false),
            workspaceInbox(true, true, false, false, true, false, false),
            workspaceInbox(true, false, false, false, true, false, false),
            workspaceInbox(true, false, true, false, true, false, false),
        )
        assertEquals(listOf(WorkspaceInbox.Loading, WorkspaceInbox.Rows), phases.distinct())
    }

    @Test fun sameGroupReflectsMacFoldUntilThePhoneOverridesIt() {
        val id = "group/studio/itm_g_team"
        val section = WsSection(id, "Team", listOf(row), "Team")
        assertFalse(section.isFolded(emptySet()))
        val collapsed = section.copy(folded = true)
        assertTrue(collapsed.isFolded(emptySet()))
        val opened = emptySet<String>().withWorkspaceFold(id, false)
        assertFalse(collapsed.isFolded(opened))
        val closed = opened.withWorkspaceFold(id, true)
        assertEquals(setOf(id), closed)
        assertTrue(section.copy(title = "Renamed").isFolded(closed))
        assertFalse(section.copy(id = "group/other/itm_g_team").isFolded(closed))
    }

    @Test fun listClockSleepsWhileAwayAndCatchesUpOnReturn() {
        val clock = WorkspaceMinuteClock(60_000L)
        val live = row.copy(lastActivityAt = 60_000L)
        assertEquals(59_000L, clock.update(true, 61_000L))
        assertEquals("now", live.currentAge(clock.now))
        assertNull(clock.update(false, 260_000L))
        assertEquals(61_000L, clock.now)
        assertEquals(40_000L, clock.update(true, 260_000L))
        assertEquals("3m", live.currentAge(clock.now))
    }

    @Test fun readingAnchorSurvivesNewRowsStatusChangesAndFoldedSections() {
        val items = WorkspaceDemo.items
        val key = items[3].listKey
        val group = WsSection("first", "First", items.take(2), "First")
        val rest = WsSection("rest", "Recent", items.drop(2))
        assertEquals(5, workspaceReaderIndex(listOf(group, rest), emptySet(), key))
        val new = row.copy(id = "new")
        val changed = group.copy(rows = listOf(new, row.copy(status = ""), items[1]))
        assertEquals(6, workspaceReaderIndex(listOf(changed, rest), emptySet(), key))
        assertEquals(3, workspaceReaderIndex(listOf(changed, rest), setOf("first"), key))
        assertNull(workspaceReaderIndex(listOf(group), emptySet(), key))
    }

    @Test fun bulkCommandsNeverTargetHomeOrAnotherMacAndGroupDeleteKeepsMembers() {
        val source = WorkspaceSource("demo", true)
        val mac = WorkspaceDemo.macs.first()
        val rows = listOf(row, row.copy(id = "home", isHome = true), row.copy(macId = "other"))
        assertEquals(listOf(row), workspaceBulkTargets(rows, 0, "all"))
        assertTrue(workspaceBulkTargets(rows, 0, "others").isEmpty())
        val before = source.rows
        source.applyDemoAction("group-create", "Release", row, mac, null)
        assertEquals("Release", source.rows.first().group)
        source.applyDemoAction("group-delete", "", null, mac, "Release")
        assertEquals(before, source.rows)
    }

    @Test fun arrangementUsesNumericOrderAndStableLastUsedTies() {
        val ten = row.copy(id = "10", name = "Project 10", folder = "", lastActivityAt = 2)
        val two = row.copy(id = "2", name = "Project 2", folder = "~/code", lastActivityAt = 2)
        val input = listOf(ten, two)
        assertEquals(listOf(two, ten), sortWorkspaceRows(input, "name"))
        assertEquals(listOf(two, ten), sortWorkspaceRows(input, "directory"))
        assertEquals(input, sortWorkspaceRows(input, "lastUsed"))
        assertEquals(1, workspaceMoveIndex(input, 0, "below:2"))
        assertEquals(0, workspaceMoveIndex(input, 0, "below:missing"))
    }

    @Test fun folderGroupingCombinesRunsAcrossNamedGroupsOnOneMacOnly() {
        val first = row.copy(id = "one", folder = "/work")
        val second = first.copy(id = "two")
        val anotherMac = second.copy(id = "three", macId = "book")
        val section = WsSection("design", "Design", listOf(row), group = "Design")
        val input = listOf(WsSection("a", "Recent", listOf(first)), section,
            WsSection("b", "", listOf(second, anotherMac)))
        assertEquals(input, arrangeWorkspaceSections(input, false, emptyList()))
        val output = arrangeWorkspaceSections(input, true, emptyList())
        assertEquals(listOf("Design", "work", "work"), output.map { it.title })
        assertEquals(listOf(first, second), output[1].rows)
        assertEquals(listOf(anotherMac), output[2].rows)
    }

    @Test fun ambiguousWorkspaceKeyNeverOpensAnotherMac() {
        val other = row.copy(macId = "book", publicId = "portable")
        val both = listOf(row, other)
        assertNull(findWorkspace(both, "workspace:${row.id}", false))
        assertEquals(other, findWorkspace(both, "workspace:portable", false))
    }
}
