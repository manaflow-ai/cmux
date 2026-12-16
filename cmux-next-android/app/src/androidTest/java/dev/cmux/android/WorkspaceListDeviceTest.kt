package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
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
        ui.onNode(hasContentDescription("Back") and hasAnyAncestor(hasTestTag(toolbar))).performClick()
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

    @Test fun searchOpensMatchedWorkspaceAndBackRestoresFilteredRows() = launch("search") {
        val search = ui.onNode(hasSetTextAction())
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
        ui.onNode(hasSetTextAction()).assertIsFocused()
        ui.onNodeWithText("Needs You").assertIsDisplayed()
        ui.onNodeWithContentDescription("Filter").assertDoesNotExist()
        ui.onNodeWithText("Cancel").performClick()
        ui.onNodeWithContentDescription("Filter").assertIsDisplayed()
        ui.onNodeWithText("Needs You").assertIsDisplayed()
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
