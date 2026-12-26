package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class WorkspaceListDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val first = "workspaces.row/studio/cmux"
    private val toolbar = "workspace.tabs.toolbar"
    private val layout get() = InstrumentationRegistry.getInstrumentation().targetContext.resources.configuration.run {
        WorkspaceLayout(screenWidthDp, screenHeightDp, null, true)
    }

    private fun launch(scene: String, body: () -> Unit) {
        check(BuildConfig.DEBUG)
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val keys = listOf("activeTeam", "workspaceMac.demo", "tab")
        val saved = keys.associateWith { prefs.getString(it, null) }
        try {
            prefs.edit().apply { keys.forEach { remove(it) } }.apply()
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_CLEAR_TASK or Intent.FLAG_ACTIVITY_NEW_TASK)
                putExtra("screen", scene)
            }
            ActivityScenario.launch<MainActivity>(intent).use {
                ui.waitForIdle()
                body()
            }
        } finally {
            prefs.edit().apply { saved.forEach { (key, value) -> putString(key, value) } }.apply()
        }
    }

    private fun waitForRow() {
        ui.waitUntilAtLeastOneExists(hasTestTag(first), 15_000)
        ui.onNodeWithTag(first).assertIsDisplayed()
    }

    private fun leaveDetail() {
        ui.waitUntilAtLeastOneExists(hasTestTag(toolbar), 15_000)
        if (layout.wide) androidx.test.espresso.Espresso.pressBack()
        else ui.onNode(hasContentDescription("Back") and hasAnyAncestor(hasTestTag(toolbar))).performClick()
        ui.waitUntilDoesNotExist(hasTestTag(toolbar), 5_000)
    }

    @Test fun directTerminalRouteReturnsToListWithAllActions() = launch("terminal") {
        leaveDetail()
        waitForRow()
        ui.onNodeWithContentDescription("Teams").assertIsDisplayed()
        ui.onNodeWithContentDescription("Filter").assertIsDisplayed()
        ui.onNodeWithTag("workspaces.new").assertIsDisplayed()
        ui.onNodeWithTag("shell.tab.workspaces").assertIsSelected()
    }

    @Test fun tappingThenReturningLeavesNoRowSelected() = launch("workspaces") {
        waitForRow()
        ui.onNodeWithTag(first).performTouchInput { click() }
        leaveDetail()
        waitForRow()
        ui.onNodeWithTag(first).assertIsNotSelected()
    }

    @Test fun leftSwipeExposesRenameAndCloseWithoutOpeningTheWorkspace() = launch("workspaces") {
        waitForRow()
        ui.onNodeWithTag(first).performTouchInput { swipeLeft() }
        ui.onNodeWithText("Close").assertIsDisplayed().performClick()
        ui.onNodeWithText("Cancel").performClick()
        ui.onNodeWithTag(toolbar).assertDoesNotExist()
        waitForRow()
    }

    @Test fun swipeAndLongPressFollowThisPhonesOpenAndExplicitMarks() = launch("search") {
        val key = "workspaces.row/studio/fleet"
        ui.onNodeWithTag("workspaces.search").performTextInput("fleet")
        ui.waitUntilAtLeastOneExists(hasTestTag(key), 15_000)
        val row = ui.onNodeWithTag(key)
        row.performClick()
        leaveDetail()
        row.performTouchInput { swipeLeft() }
        ui.onNodeWithText("Unread").assertIsDisplayed().performClick()
        ui.waitUntilAtLeastOneExists(hasText("Done", substring = true) and hasTestTag(key), 5_000)
        row.performTouchInput { longClick() }
        ui.onNodeWithTag("workspace.menu.read").performScrollTo()
            .assertContentDescriptionEquals("Mark Workspace as Read").performClick()
        ui.waitUntilDoesNotExist(hasText("Done", substring = true) and hasTestTag(key), 5_000)
        row.performTouchInput { swipeLeft() }
        ui.onNodeWithText("Unread").assertIsDisplayed()
        ui.onNodeWithTag(toolbar).assertDoesNotExist()
    }

    @Test fun rowCanMoveToAnExistingGroupThenRemoveWithoutASubmenu() = launch("workspaces") {
        waitForRow()
        val row = ui.onNodeWithTag(first)
        row.performTouchInput { longClick() }
        ui.onNodeWithTag("workspace.menu.group").performScrollTo().performClick()
        ui.onNodeWithTag("workspace.group.choice.Development").performScrollTo().performClick()
        ui.waitUntilDoesNotExist(hasTestTag("workspace.group.choice.Development"), 5_000)
        row.performTouchInput { longClick() }
        ui.onNodeWithTag("workspace.menu.group-move").performScrollTo()
            .assertContentDescriptionEquals("Remove Workspace from Group").performClick()
        ui.waitUntilDoesNotExist(hasTestTag("workspace.menu.group-move"), 5_000)
        row.performTouchInput { longClick() }
        ui.onNodeWithTag("workspace.menu.group-move").assertDoesNotExist()
        ui.onNodeWithTag("workspace.menu.group").performScrollTo().performClick()
        ui.onNodeWithText("Move Workspace to New Group").assertIsDisplayed()
    }

    @Test fun overviewMoreSharesWorkspaceGroupPinAndReadActions() = launch("overview") {
        val more = ui.onNodeWithTag("workspace.grid.more", useUnmergedTree = true)
        fun open() {
            ui.waitUntilAtLeastOneExists(hasTestTag("workspace.tabs.grid"), 15_000)
            more.performTouchInput { click() }
        }
        open()
        ui.onNodeWithTag("workspace.grid.menu.unread").performClick()
        open()
        ui.onNodeWithTag("workspace.grid.menu.read").assertExists()
        ui.onNodeWithTag("workspace.grid.menu.group").performClick()
        ui.onNodeWithTag("workspace.group.choice.Development").performClick()
        open()
        ui.onNodeWithTag("workspace.grid.menu.group-move").assertExists()
        ui.onNodeWithTag("workspace.grid.menu.pin").performClick()
        open()
        ui.onNodeWithTag("workspace.grid.menu.unpin").assertExists()
        ui.onNodeWithTag("workspace.grid.menu.group-move").performClick()
    }

    @Test fun searchOpensMatchedWorkspaceAndBackRestoresFilteredRows() = launch("search") {
        val search = ui.onNodeWithTag("workspaces.search")
        search.performTextInput("transport")
        waitForRow()
        ui.waitUntilDoesNotExist(hasText("ghostty"), 5_000)
        ui.onNodeWithTag(first).performClick()
        leaveDetail()
        search.assertTextContains("transport")
        ui.onNodeWithText("Cancel").performClick()
        ui.waitUntilAtLeastOneExists(hasText("ghostty"), 5_000)
    }

    @Test fun searchReplacesTheToolbarAndKeepsNeedsYouAtTheTop() = launch("search") {
        waitForRow()
        ui.onNodeWithTag("workspaces.search").assertIsFocused()
        ui.onNodeWithText("Needs You").assertIsDisplayed()
        if (layout.wide) {
            ui.onNodeWithContentDescription("Filter").assertIsDisplayed()
            ui.onNodeWithText("No Workspace Selected").assertIsDisplayed()
            ui.onNodeWithTag("shell.search").assertIsDisplayed()
        } else {
            ui.onNodeWithContentDescription("Filter").assertDoesNotExist()
            ui.onNodeWithTag("shell.search").assertDoesNotExist()
        }
        ui.onNodeWithText("Cancel").performClick()
        ui.onNodeWithTag("shell.tab.workspaces").assertIsSelected()
        ui.onNodeWithContentDescription("Filter").assertIsDisplayed()
        ui.onNodeWithText("Needs You").assertIsDisplayed()
    }

    @Test fun wideAgentRetainsSelectionAcrossListToggleSearchAndTabChanges() {
        org.junit.Assume.assumeTrue("Requires a tablet window", layout.wide)
        launch("agent") {
            waitForRow()
            ui.waitUntilAtLeastOneExists(hasTestTag(toolbar), 15_000)
            val active = ui.onNodeWithTag("workspace.tabs.active")
            val field = ui.onNodeWithTag("workspaces.search")
            active.assertTextContains("Refactor transport layer")
            ui.onNodeWithTag(first).assertIsSelected()
            ui.onNodeWithTag("workspaces.list").assertWidthIsEqualTo(layout.listWidth.dp)
            field.assertIsDisplayed().assertIsNotFocused()
            ui.onNodeWithContentDescription("Hide Workspaces").performClick()
            ui.onNodeWithTag("workspaces.list").assertDoesNotExist()
            ui.onNodeWithContentDescription("Show Workspaces").assertIsDisplayed()
            ui.onNodeWithTag("shell.search").performClick()
            ui.waitUntilAtLeastOneExists(hasTestTag("workspaces.search") and isFocused(), 5_000)
            field.performTextInput("transport")
            ui.waitUntilDoesNotExist(hasText("ghostty"), 5_000)
            active.assertTextContains("Refactor transport layer")
            ui.onNodeWithTag(first).assertIsSelected()
            ui.onNodeWithText("Cancel").performClick()
            ui.onNodeWithTag("shell.tab.settings").performClick()
            ui.onNodeWithTag("shell.tab.workspaces").performClick()
            waitForRow()
            active.assertTextContains("Refactor transport layer")
            field.assertIsNotFocused()
            ui.onNodeWithTag("shell.tab.workspaces").performClick()
            active.assertTextContains("Refactor transport layer")
        }
    }

    @Test fun wideOverviewTogglesTheSidebarWithoutLeavingTheGrid() {
        org.junit.Assume.assumeTrue("Requires a tablet window", layout.wide)
        launch("overview") {
            waitForRow()
            ui.waitUntilAtLeastOneExists(hasTestTag("workspace.tabs.grid"), 15_000)
            ui.onNodeWithContentDescription("Hide Workspaces").performClick()
            ui.onNodeWithTag("workspaces.list").assertDoesNotExist()
            ui.onNodeWithTag("workspace.tabs.grid").assertIsDisplayed()
            ui.onNodeWithContentDescription("Show Workspaces").performClick()
            waitForRow()
            ui.onNodeWithTag(first).assertIsSelected()
            ui.onNodeWithTag("workspace.tabs.grid").assertIsDisplayed()
        }
    }

    @Test fun reconnectingPreservesThePlannedInboxUnderTheNotice() = launch("workspaces-reconnecting") {
        waitForRow()
        ui.onNodeWithText("Reconnecting…").assertIsDisplayed()
        ui.onNodeWithText("2 need you").assertIsDisplayed()
        ui.onNodeWithText("Needs You").assertIsDisplayed()
        ui.onNodeWithText("Loading workspaces…").assertDoesNotExist()
    }

    @Test fun noMacsShowsSetupStepsAndKeepsPairingReachable() = launch("workspaces-no-macs") {
        ui.waitUntilAtLeastOneExists(hasTestTag("workspaces.connect-mac"), 15_000)
        ui.onNodeWithText("Connect your Mac").assertIsDisplayed()
        ui.onNodeWithText("Account Settings").assertIsDisplayed()
        ui.onNodeWithText("with this account", substring = true).assertIsDisplayed()
        ui.onNodeWithText("Allow iPhone Connections", substring = true).assertIsDisplayed()
        ui.onNodeWithText("Connect Mac").performScrollTo().assertIsDisplayed()
    }

    @Test fun failedFirstLoadRetriesIntoRealRustPlannedRows() = launch("workspaces-error") {
        ui.waitUntilAtLeastOneExists(hasText("Retry"), 5_000)
        ui.onNodeWithText("Retry").performClick()
        waitForRow()
        ui.onNodeWithText("Needs You").assertIsDisplayed()
        ui.onNodeWithText("Recent").assertIsDisplayed()
        ui.onNodeWithText("Couldn't load workspaces").assertDoesNotExist()
    }
}
