package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.dp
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
        assertTrue(bounds.height in 44.dp..80.dp)
        assertTrue(browse.getBoundsInRoot().bottom <= bounds.top)
        pill.performTouchInput { click() }
        ui.waitUntilAtLeastOneExists(hasTestTag("workspace.tabs.toolbar"), 10_000)
        ui.onNodeWithTag("workspaces.browseFolders").assertDoesNotExist()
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
