package dev.cmux.android

import kotlinx.coroutines.CancellationException
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.assertThrows
import org.junit.Test

class WorkspaceDaemonScreensTest {
    @Test fun screensKeepNumericIdentityAndActivePane() {
        val row = JSONObject("""{"screens":[
          {"id":3,"name":" Main ","active":true,"active_pane":7,"panes":[{"id":7,"tabs":[{"surface":11},{"surface":12}]}]},
          {"id":4,"panes":[{"id":9,"tabs":[{"surface":13}]}]}
        ]}""")
        val screens = workspaceScreens(row)
        assertEquals(listOf(3L, 4L), screens.map { it.id })
        assertEquals("Main", screens[0].name)
        assertEquals(7L, screens[0].activePane)
        assertTrue(screens[0].active)
        assertEquals(listOf(11L, 12L), screens[0].tabSurfaces)
        assertNull(screens[1].name)
        assertEquals(9L, screens[1].activePane)
    }

    @Test fun malformedScreensAreSkipped() {
        val row = JSONObject("""{"screens":[{"id":"3"},{"id":-1},{"id":5,"panes":[{"tabs":[{"surface":"no"}]}]}]}""")
        val screens = workspaceScreens(row)
        assertEquals(listOf(5L), screens.map { it.id })
        assertFalse(screens[0].active)
    }

    @Test fun savedGroupsAcceptBareAndWrappedRepliesAndMarkOpenIds() {
        val saved = JSONObject("""{"data":{"saved_groups":[
          {"id":"g1","name":"Build","color":"blue","members":[{"kind":"terminal"},{"kind":"browser"},{"kind":"terminal"}]},
          {"id":"g2","name":"Empty"}
        ]}}""")
        val open = JSONObject("""{"groups":[{"saved_id":"g1"}]}""")
        val groups = parseSavedTabGroups(saved, open)
        assertEquals(2, groups.size)
        assertEquals(AndroidSavedTabGroup("g1", "Build", "blue", 2, 1, true), groups[0])
        assertEquals(AndroidSavedTabGroup("g2", "Empty", "grey", 0, 0, false), groups[1])
    }
    private val row = JSONObject("""{"id":4,"key":"one","resource_id":"ws_1","registry_id":"session","generation":"abc","macId":"mac",
        "screens":[{"id":3,"active":true,"active_pane":7,"panes":[
            {"id":7,"resource_id":"pane_7","tabs":[{"kind":"pty","surface":40,"tab_resource_id":"tab_a"}]}]}]}""")
    private val workspace = requireNotNull(daemonWorkspace(row))
    private val target = SavedGroupTarget(SavedGroupAction.Reopen, workspace, workspace.tabs.single(), "team")
    private val saved = AndroidSavedTabGroup("s1", "", "blue", 2, 1, false)

    private fun fails(code: String, block: () -> Unit) {
        assertEquals(code, assertThrows(LiveError::class.java) { block() }.code)
    }

    @Test fun selectionRejectsAnActivePaneBelongingToAnotherScreen() {
        val screens = workspaceScreens(JSONObject("""{"screens":[
            {"id":3,"active_pane":8,"panes":[{"id":7}]},
            {"id":4,"panes":[{"id":8,"dead":true},{"id":9}]},
            {"id":5.1,"panes":[{"id":12}]}
        ]}"""))
        assertEquals(listOf(3L, 4L), screens.map { it.id })
        assertNull(screens.first().activePane)
        assertEquals(9L, screens.last().activePane)
    }

    @Test fun newScreenOnlyReturnsTheAlreadyCreatedTerminalOfTheSameWorkspace() {
        val after = JSONObject(row.toString())
        val screen = JSONObject("""{"id":4,"panes":[{"id":8,"tabs":[{"surface":41,"kind":"pty"}]}]}""")
        after.getJSONArray("screens").put(screen)
        assertEquals("41", newlyListedScreenTab(row, after, 41).surface)
        fails("stale_tab") { newlyListedScreenTab(row, after, 40) }
        fails("missing_screen") { newlyListedScreenTab(row, after, 42) }
        fails("stale_workspace") { newlyListedScreenTab(row, after.put("generation", "new"), 41) }
    }

    @Test fun savedPickerMatchesMacLabelsAndPluralization() {
        assertEquals("Blue group", saved.displayName)
        assertEquals("Tab group", saved.copy(color = "#443322").displayName)
        assertEquals("Projects", saved.copy(name = "Projects").displayName)
        assertEquals("2 terminals, 1 browser tab", saved.summary)
        assertEquals("1 terminal, 2 browser tabs", saved.copy(terminals = 1, browsers = 2).summary)
        assertEquals("No tabs", saved.copy(terminals = 0, browsers = 0).summary)
    }

    @Test fun reopenTargetsOnlyTheFreshPaneAndDeleteKeepsOpenTabs() {
        val (method, fields) = target.request("s1", listOf(saved), listOf(row))
        assertEquals("reopen-saved-tab-group", method)
        assertEquals(2, fields.length())
        assertEquals("s1", fields.getString("saved"))
        assertEquals(7L, fields.getLong("pane"))
        val open = saved.copy(isOpen = true)
        fails("already_open") { target.request("s1", listOf(open), listOf(row)) }
        val delete = target.copy(action = SavedGroupAction.Delete)
        val (remove, params) = delete.request("s1", listOf(open), emptyList())
        assertEquals("delete-saved-tab-group", remove)
        assertEquals(1, params.length())
        assertEquals("s1", params.getString("saved"))
        fails("missing_group") { delete.request("s1", emptyList(), emptyList()) }
        fails("missing_group") { target.request("s1", listOf(saved, saved), listOf(row)) }
    }

    @Test fun reopenedGroupCannotFollowAReplacedWorkspaceTabOrPane() {
        fun changed(from: String, to: String) = listOf(JSONObject(row.toString().replace(from, to)))
        fails("stale_workspace") { target.request("s1", listOf(saved), changed("abc", "new")) }
        fails("stale_pane") { target.request("s1", listOf(saved), changed("pane_7", "pane_8")) }
        fails("stale_pane") { target.request("s1", listOf(saved), changed("tab_a", "tab_b")) }
        fails("stale_tab") { target.copy(tab = target.tab.copy(surface = null)).request("s1", listOf(saved), listOf(row)) }
    }

    @Test fun failuresKeepPrivateTextOutAndPropagateCancellation() {
        val action = SavedGroupAction.Reopen
        val failure = IllegalStateException("private argument")
        assertEquals("Couldn't reopen the saved tab group.", action.failure(failure, loading = false))
        assertTrue(action.failure(failure, loading = true).contains("load"))
        assertTrue(action.failure(LiveError("closed"), loading = false).contains("confirm"))
        assertThrows(CancellationException::class.java) { action.failure(CancellationException(), loading = false) }
        assertThrows(CancellationException::class.java) { action.failure(CancellationException(), loading = true) }
    }
}
