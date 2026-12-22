package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class WorkspaceTabsTest {
    private val shell = WsTab("one", "zsh", "terminal")
    private val browser = WsTab("two", "Preview", "browser")
    private val agent = WsTab("three", "Agent", "agent", pane = "other")
    private val workspace = WsItem("id", "Work", "mac-id", "Mac", listOf(shell, browser, agent), browser.id)

    @Test
    fun pageReleaseUsesHalfWidthAndAReversedFlingCancels() {
        fun swipe(dx: Float, speed: Float = 0f) = WorkspaceSwipe.target(dx, speed, 1, 3, 400f, false)
        assertEquals(1, swipe(-199f))
        assertEquals(2, swipe(-200f))
        assertEquals(0, swipe(200f))
        assertEquals(1, swipe(360f, -300f))
        assertEquals(2, swipe(-14f, -300f))
        assertEquals(1, swipe(14f, 299f))
        assertEquals(1, swipe(0f, 800f))
    }

    @Test
    fun stripCanReachNewTabButContentCannot() {
        assertEquals(2, WorkspaceSwipe.target(-100f, -600f, 2, 3, 400f, false))
        assertEquals(3, WorkspaceSwipe.target(-28f, -221f, 2, 4, 150f, true))
        assertEquals(2, WorkspaceSwipe.target(-28f, -220f, 2, 4, 150f, true))
        assertEquals(0, WorkspaceSwipe.target(450f, 850f, 0, 4, 150f, true))
    }

    @Test
    fun rubberBandAppliesOnlyPastEitherEnd() {
        assertEquals(-110f, WorkspaceSwipe.offset(-110f, 0, 2, 400f), .001f)
        assertEquals(-400f, WorkspaceSwipe.offset(-900f, 0, 2, 400f), .001f)
        val first = WorkspaceSwipe.offset(80f, 0, 2, 400f)
        assertTrue(first > 0f && first < 44f)
        assertEquals(-first, WorkspaceSwipe.offset(-80f, 1, 2, 400f), .001f)
        assertTrue(WorkspaceSwipe.offset(9000f, 0, 2, 400f) < 400f)
    }

    @Test
    fun pageRespectsTerminalControlsAndRemoteContent() {
        // Composer, row and bottom padding all page. The actual key row and
        // an editing field are protected by a hit test inside TerminalPage.
        assertFalse(WorkspaceSwipe.keepsDrag("terminal", 70f))
        assertFalse(WorkspaceSwipe.keepsDrag("terminal", 1f))
        assertFalse(WorkspaceSwipe.keepsDrag("terminal-chat", 40f))
        assertFalse(WorkspaceSwipe.keepsDrag("terminal", 200f))
        assertTrue(WorkspaceSwipe.keepsDrag("browser", 200f))
        assertFalse(WorkspaceSwipe.keepsDrag("browser", 42f))
        assertTrue(WorkspaceSwipe.keepsDrag("stream-browser", 170f))
        assertTrue(WorkspaceSwipe.keepsDrag("simulator", 12f))
        assertFalse(WorkspaceSwipe.keepsDrag("agent", 160f))
    }

    @Test
    fun reorderAndRenameKeepStableActiveId() {
        val moved = workspace.reorderTab("three", "one")
        assertEquals(listOf(agent, shell, browser), moved.tabs)
        assertEquals("two", moved.active)
        assertSame(moved, moved.reorderTab("one", "stale"))
        val renamed = moved.editTab(browser.copy(title = "Docs"))
        assertEquals("Docs", renamed.tabs.last().title)
        assertEquals(browser.id, renamed.active)
        assertEquals("Preview", workspace.tabs[1].title)
    }

    @Test
    fun scrubbingSelectsOnceAcrossTheWholeStripAndClampsAtEdges() {
        assertEquals(0, WorkspaceSwipe.scrubIndex(-15f, 400f, 8))
        assertEquals(3, WorkspaceSwipe.scrubIndex(177f, 400f, 8))
        assertEquals(7, WorkspaceSwipe.scrubIndex(410f, 400f, 8))
        assertEquals(0, WorkspaceSwipe.scrubIndex(0f, 0f, 0))
    }

    @Test
    fun insertionIsAdjacentAndCannotDuplicateAnId() {
        val new = WsTab("four", "Docs", "browser", url = "https://example.com")
        val result = workspace.insertingTab(new)
        assertEquals(listOf(shell, browser, new, agent), result.tabs)
        assertEquals(new.id, result.active)
        assertSame(result, result.insertingTab(new))
        val empty = workspace.copy(tabs = emptyList(), active = null)
        assertEquals(listOf(new), empty.insertingTab(new).tabs)
    }

    @Test
    fun groupsAreRenamedOrRemovedWithoutChangingOtherTabs() {
        val grouped = workspace.moveTabToGroup(shell, " Dev ").moveTabToGroup(browser, "Dev")
        val renamed = grouped.nameTabGroup(grouped.tabs.first(), "Task")
        assertEquals(listOf("Task", "Task", null), renamed.tabs.map { it.group })
        assertEquals(workspace, renamed.nameTabGroup(renamed.tabs.first(), null))
    }
    @Test
    fun draftAndViewerStayAdjacentWithoutSendingLocalIdsToTheMac() {
        val draft = WsTab("new-draft", "Chat", "agent")
        val viewer = WsTab("local-screen", "Screen Sharing", "screen-sharing")
        val next = workspace.insertingTab(draft).insertingTab(viewer)
        val update = workspace.partitionTabUpdate(next)
        assertEquals(workspace, update.remote)
        assertEquals(viewer.id, update.picked)
        assertEquals(next.tabs, workspace.withPhoneTabs(update.phone))
        val refreshed = workspace.copy(tabs = listOf(browser, agent, shell))
        assertEquals(listOf(browser, draft, viewer, agent, shell), refreshed.withPhoneTabs(update.phone))
        val noBrowser = next.copy(tabs = next.tabs - browser)
        val closed = workspace.partitionTabUpdate(noBrowser)
        assertNull(closed.remote.active)
        assertEquals(listOf(shell, agent), closed.remote.tabs)
    }

    @Test
    fun liveConversationDuplicatePreservesTheSourceAndRemainsAMacRequest() {
        val original = agent.copy(surface = "43", agentSession = "acp-1")
        val target = workspace.editTab(original)
        val duplicate = original.copy(id = "duplicate-1234")
        val next = target.insertingTab(duplicate, original.id)
        val update = target.partitionTabUpdate(next)
        assertEquals(next, update.remote)
        assertTrue(update.phone.isEmpty())
        assertNull(update.picked)
    }

    @Test
    fun renameIsScopedToSamePaneAndGroupIdentity() {
        val one = shell.copy(group = "Dev", pane = "1", groupId = "g1")
        val two = browser.copy(group = "Dev", pane = "1", groupId = "g2")
        val other = agent.copy(group = "Dev", pane = "2", groupId = "g1")
        val ws = workspace.copy(tabs = listOf(one, two, other))
        val renamed = ws.nameTabGroup(one, "Changed")
        assertEquals(listOf("Changed", "Dev", "Dev"), renamed.tabs.map { it.group })
        assertNull(renamed.nameTabGroup(renamed.tabs.first(), null).tabs.first().groupId)
        assertEquals("g2", ws.moveTabToGroup(one, null).tabs[1].groupId)
    }

    @Test
    fun newTabLabelAppearsOnlyAfterItsFullMeasuredWidthClearsTheEdge() {
        for (titleWidth in listOf(36f, 55f, 93f, 130f)) {
            for (width in listOf(160f, 190f, 320f, 750f)) {
                assertEquals(0f, newTabTitleOpacity(0f, titleWidth, width), 0f)
                assertEquals(0f, newTabTitleOpacity(-titleWidth, titleWidth, width), 0f)
                val expected = if (width >= titleWidth + 40f) 1f else 0f
                assertEquals(expected, newTabTitleOpacity(-titleWidth - 20f, titleWidth, width), 0f)
                val ramp = newTabTitleOpacity(-titleWidth - 10f, titleWidth, width)
                if (expected == 1f) assertTrue(ramp > 0f && ramp < 1f)
            }
        }
    }

    @Test
    fun drawerKeepsOrderAndPaletteRetainsTheLongListForEachPage() {
        val pageActions = mapOf(
            "terminal" to listOf("Paste", "Find…", "Clear"),
            "browser" to listOf("Copy Link", "Reload", "Open in Browser"),
            "agent" to listOf("Agent Edits", "Session Info", "Copy…"),
        )
        for (source in workspace.tabs) {
            val tab = source.copy(publicId = "tab_7", panePublicId = "pane_4", surface = "7", agentSession = "acp-8")
            val ws = workspace.editTab(tab).copy(publicId = "ws_1")
            val page = pageActions.getValue(tab.kind)
            val all = ws.tabCommands(tab, false, page)
            val drawer = all.drawerRows(tab.kind)
            assertEquals(page, drawer.take(3).map { it.title })
            assertEquals(TabCommand.Close, drawer.last().command)
            assertTrue(drawer.size * 10 <= all.size * 6)
            assertEquals(drawer, all.filter { it in drawer })
            assertEquals(drawer.size, drawer.distinct().size)
            assertFalse(drawer.any { it.command == TabCommand.Copy })
            assertEquals("workspace_id=ws_1\npane_id=pane_4\nsurface_id=tab_7",
                all.single { it.title == "Copy IDs" }.text)
            val link = if (tab.kind == "agent") "cmux://session/acp-8" else "cmux://tab/tab_7"
            assertEquals(link, all.single { it.title == "Copy Tab Link" }.text)
            assertEquals(tab.kind != "agent", drawer.any { it.command == TabCommand.Duplicate })
        }
    }

    @Test
    fun savedGroupsHaveSeparatePaletteActionsAndLayoutPagesStayOutOfMenus() {
        val tab = shell.copy(surface = "7", pane = "2")
        val current = workspace.editTab(tab)
        for (demo in listOf(false, true)) {
            val palette = current.tabCommands(tab, demo, emptyList())
            assertTrue(palette.none { it.title == "Screens" || it.title == "Panes" })
            val groups = palette.filter { it.command == TabCommand.SavedGroups }
            assertEquals(listOf("Reopen Saved Tab Group…", "Delete Saved Tab Group…"), groups.map { it.title })
            assertEquals(listOf(SavedGroupAction.Reopen, SavedGroupAction.Delete), groups.map { it.savedAction })
            assertTrue(palette.drawerRows(tab.kind).none { it.command == TabCommand.SavedGroups })
            assertTrue(current.copy(offline = true).tabCommands(tab, demo, emptyList())
                .none { it.command == TabCommand.SavedGroups })
        }
    }

    @Test
    fun malformedOrPrivateIdentifiersAreNeverCopied() {
        val unsafe = agent.copy(publicId = "tab_bad/path", panePublicId = "4", agentSession = "id?from=me")
        val ws = workspace.editTab(unsafe)
        assertFalse(ws.tabCommands(unsafe, false, emptyList()).any { it.command == TabCommand.Copy })
        val hidden = workspace.tabCommands(shell, true, emptyList(), canClose = false, canRename = false, canMove = false)
        assertFalse(hidden.any { it.command in setOf(TabCommand.Close, TabCommand.Rename, TabCommand.NewGroup) })
    }

    @Test
    fun restoredDaemonCannotReuseOldTabState() {
        val source = WorkspaceSource("team", false)
        val previous = source.tabMemory(workspace.copy(generation = "1"))
        assertSame(previous, source.tabMemory(workspace.copy(generation = "1", age = "now")))
        assertNotSame(previous, source.tabMemory(workspace.copy(generation = "2")))
        assertNotSame(previous, source.tabMemory(workspace.copy(macId = "unrelated", generation = "1")))
    }
}
