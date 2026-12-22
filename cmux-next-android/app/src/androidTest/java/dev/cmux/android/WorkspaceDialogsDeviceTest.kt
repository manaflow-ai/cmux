package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.height
import androidx.compose.ui.unit.width
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** The plus and its pill use real hit testing. A semantics-only click cannot
 * catch taps leaking through to an underlying workspace or Browse Folders. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class WorkspaceDialogsDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val plus get() = ui.onNodeWithTag("workspaces.new")
    private val pill get() = ui.onNodeWithTag("workspaces.new.primary")

    private val panel get() = ui.onNodeWithTag("workspaces.compose.panel", useUnmergedTree = true)
    private val dismiss get() = ui.onNodeWithTag("workspaces.compose.dismiss", useUnmergedTree = true)
    private val recent get() = ui.onNodeWithTag("workspaces.openRecent")
    private val folder get() = ui.onNodeWithTag("workspaces.recent.cmux")
    private val chat get() = ui.onNodeWithTag("workspaces.newAgentChatOn")
    private val chatFolder get() = ui.onNodeWithTag("workspaces.newAgentChat.cmux")
    private val harnesses get() = ui.onNodeWithTag("workspaces.newAgentWorkspace")
    private val claude get() = ui.onNodeWithTag("workspaces.newAgentWorkspace.claude")

    private fun SemanticsNodeInteraction.tapOption() {
        performScrollTo().assertIsDisplayed().assertHasClickAction().performTouchInput { click() }
    }

    private fun assertPanelFits() {
        val room = dismiss.assertIsDisplayed().getBoundsInRoot()
        val frame = panel.assertIsDisplayed().getUnclippedBoundsInRoot()
        val primary = pill.assertIsDisplayed().getBoundsInRoot()
        assertTrue("Panel fits the window", frame.width <= 402.dp &&
            frame.left >= room.left - 1.dp && frame.right <= room.right + 1.dp &&
            frame.bottom <= room.bottom + 1.dp)
        if (room.height >= 300.dp) {
            val reserve = maxOf(120.dp, room.height * .25f)
            assertTrue("A tap-out area remains above the options", frame.top - room.top >= reserve - 2.dp)
        }
        assertTrue("Primary stays inside the panel", primary.top >= frame.top - 1.dp &&
            primary.bottom <= frame.bottom + 1.dp && primary.width > 0.dp)
        ui.onNodeWithTag("workspace.tabs.toolbar").assertDoesNotExist()
    }

    private fun launch(scene: String, test: () -> Unit) {
        check(BuildConfig.DEBUG)
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val keys = listOf("activeTeam", "folderAccess.studio", "workspaceMac.demo", "tab")
        val saved = keys.associateWith { prefs.getString(it, null) }
        try {
            prefs.edit().apply { keys.forEach { remove(it) } }.apply()
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_CLEAR_TASK or Intent.FLAG_ACTIVITY_NEW_TASK)
                putExtra("screen", scene)
            }
            ActivityScenario.launch<MainActivity>(intent).use {
                ui.waitUntilAtLeastOneExists(hasText("cmux"), 15_000)
                test()
            }
        } finally {
            prefs.edit().apply { saved.forEach { (key, value) -> putString(key, value) } }.apply()
        }
    }

    @Test fun newWorkspacePillOwnsOnlyItsFrame() = launch("workspaces") {
        plus.assertIsDisplayed().performTouchInput { click() }
        val browse = ui.onNodeWithTag("workspaces.browseFolders").performScrollTo()
        val bounds = pill.assertHasClickAction().getUnclippedBoundsInRoot()
        assertTrue(bounds.height >= 44.dp && bounds.height <= 80.dp)
        assertTrue(browse.getBoundsInRoot().bottom <= bounds.top)
        pill.performTouchInput { click() }
        ui.waitUntilAtLeastOneExists(hasTestTag("workspace.tabs.toolbar"), 10_000)
        ui.onNodeWithTag("workspaces.browseFolders").assertDoesNotExist()
    }

    @Test fun openRecentExpandsInPlaceAndCollapsesWithoutMovingThePrimary() = launch("workspaces") {
        plus.assertIsDisplayed().performTouchInput { click() }
        assertPanelFits()
        val initial = panel.getUnclippedBoundsInRoot()
        val anchor = pill.getBoundsInRoot().bottom
        folder.assertDoesNotExist()
        recent.tapOption()
        assertPanelFits()
        val expanded = panel.getUnclippedBoundsInRoot()
        assertTrue("Disclosure grows the panel or scrolls at its limit", expanded.height >= initial.height - 1.dp)
        val newAnchor = pill.getBoundsInRoot().bottom
        assertTrue("Primary stays anchored", newAnchor >= anchor - 1.dp && newAnchor <= anchor + 1.dp)
        // No explicit scroll here. Opening the disclosure must reveal its first child.
        folder.assertIsDisplayed().assertHasClickAction()
        assertTrue(folder.getBoundsInRoot().bottom <= pill.getBoundsInRoot().top)
        recent.tapOption()
        folder.assertDoesNotExist()
        assertPanelFits()
        val closed = panel.getUnclippedBoundsInRoot()
        assertTrue("Collapse returns to the initial height",
            closed.height >= initial.height - 1.dp && closed.height <= initial.height + 1.dp)
    }

    /** compose-rows-move-as-one: the real disclosure keeps each glyph and its
     * label in one row, including while the panel is expanded. */
    @Test fun composeRowsKeepIconAndTitleTogether() = launch("workspaces") {
        plus.performTouchInput { click() }
        val row = recent.assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        // The button merges its children for accessibility. Inspect the actual
        // glyph and label bounds separately from the containing hit target.
        val glyph = ui.onNodeWithTag("workspaces.openRecent.mark", useUnmergedTree = true)
        val mark = glyph.assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        val title = ui.onNodeWithText("Open Recent", useUnmergedTree = true).assertIsDisplayed()
            .fetchSemanticsNode().boundsInRoot
        assertTrue("icon and title start in the same row", mark.center.y in title.top - 32f..title.bottom + 32f)
        recent.performTouchInput { click() }
        ui.onNodeWithTag("workspaces.recent.cmux").assertIsDisplayed()
        val expanded = ui.onNodeWithTag("workspaces.openRecent").fetchSemanticsNode().boundsInRoot
        val expandedMark = glyph.assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        assertTrue("disclosure keeps the row's glyph inside its row", expandedMark.center.y in expanded.top..expanded.bottom)
        assertTrue("row remains a single hit target", expanded.width >= row.width - 2f)
    }

    @Test fun openingADifferentDisclosureReplacesThePreviousChoices() = launch("workspaces") {
        plus.performTouchInput { click() }
        recent.tapOption()
        folder.assertIsDisplayed()
        chat.tapOption()
        folder.assertDoesNotExist()
        chatFolder.assertIsDisplayed().assertHasClickAction()
        assertPanelFits()
        harnesses.tapOption()
        chatFolder.assertDoesNotExist()
        claude.assertIsDisplayed().assertHasClickAction()
        harnesses.tapOption()
        claude.assertDoesNotExist()
        assertPanelFits()
        ui.onNodeWithTag("workspaces.browseFolders").performScrollTo().assertIsDisplayed()
    }

    @Test fun tapAboveExpandedPanelDismissesWithoutOpeningAnUnderlyingWorkspace() = launch("workspaces") {
        plus.performTouchInput { click() }
        recent.tapOption()
        folder.assertIsDisplayed()
        assertPanelFits()
        val room = dismiss.fetchSemanticsNode().boundsInRoot
        val gap = panel.fetchSemanticsNode().boundsInRoot.top - room.top
        assertTrue(gap > 0f)
        dismiss.performTouchInput { click(Offset(center.x, gap * .75f)) }
        panel.assertDoesNotExist()
        pill.assertDoesNotExist()
        ui.onNodeWithTag("workspace.tabs.toolbar").assertDoesNotExist()
        ui.onNodeWithTag("workspaces.row/studio/cmux").assertIsDisplayed()
        plus.assertIsDisplayed().performTouchInput { click() }
        folder.assertDoesNotExist()
        recent.assertExists()
        assertPanelFits()
    }

    @Test fun openingFramesStayInsideThePopupAndSettleAboveThePill() = launch("workspaces") {
        val closedWidth = plus.assertIsDisplayed().getBoundsInRoot().width
        ui.mainClock.autoAdvance = false
        try {
            plus.performTouchInput { click() }
            // Sample the transition without requiring a particular duration or motion setting.
            // A reduced-motion device can render the final frame immediately.
            repeat(8) {
                ui.mainClock.advanceTimeByFrame()
                val frame = ui.onAllNodesWithTag("workspaces.compose.panel", useUnmergedTree = true)
                    .fetchSemanticsNodes().singleOrNull()?.boundsInRoot ?: return@repeat
                if (frame.width <= 0f || frame.height <= 0f) return@repeat
                val room = dismiss.fetchSemanticsNode().boundsInRoot
                assertTrue("Visible panel remains inside the popup", frame.left >= room.left - 1f &&
                    frame.top >= room.top - 1f && frame.right <= room.right + 1f && frame.bottom <= room.bottom + 1f)
            }
        } finally {
            ui.mainClock.autoAdvance = true
        }
        ui.waitForIdle()
        assertPanelFits()
        assertTrue(panel.getBoundsInRoot().width > closedWidth)
        val browse = ui.onNodeWithTag("workspaces.browseFolders").performScrollTo().assertIsDisplayed()
        assertTrue(browse.getBoundsInRoot().bottom <= pill.getBoundsInRoot().top)
    }

    @Test fun dimmedPlusOwnsTheTapAndNamesTheMac() = launch("workspaces-updating") {
        plus.assertIsDisplayed().performTouchInput { click() }
        ui.onNodeWithText("Not connected to Mac Studio. Reconnecting…").assertIsDisplayed()
        ui.onNodeWithTag("workspace.tabs.toolbar").assertDoesNotExist()
        pill.assertDoesNotExist()
        ui.onNodeWithText("Cancel").performClick()
        plus.assertIsDisplayed()
    }

    @Test fun toolbarEnablesAfterRetryWithoutRecreatingTheActivity() = launch("workspaces-updating") {
        plus.performClick()
        ui.onNodeWithText("Retry").performClick()
        ui.waitUntilDoesNotExist(hasText("Updating…"), 10_000)
        plus.performTouchInput { click() }
        pill.assertIsDisplayed().assertHasClickAction()
        ui.onNodeWithTag("workspace.tabs.toolbar").assertDoesNotExist()
    }
}
