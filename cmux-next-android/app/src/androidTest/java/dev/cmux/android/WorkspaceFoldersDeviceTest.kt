package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlin.math.abs
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class WorkspaceFoldersDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val prefs get() = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
    private fun node(tag: String) = ui.onNodeWithTag(tag)
    private fun waitFor(tag: String) = ui.waitUntilAtLeastOneExists(hasTestTag(tag), 15_000L)

    private fun launch(
        scene: String = "workspace-new-folders",
        choice: String? = "allow",
        look: String = "light",
        test: () -> Unit,
    ) {
        check(BuildConfig.DEBUG)
        val keys = listOf("tab", "activeTeam", "workspaceMac.demo", "folderAccess.studio")
        val before = keys.associateWith { prefs.getString(it, null) }
        val global = prefs.all["folderAllowAll"] as? Boolean
        try {
            prefs.edit().apply { keys.forEach { remove(it) } }
                .putBoolean("folderAllowAll", false).putString("folderAccess.studio", choice).apply()
            val intent = Intent(app, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_CLEAR_TASK or Intent.FLAG_ACTIVITY_NEW_TASK)
                putExtra("screen", scene)
                putExtra("appearance", look)
            }
            ActivityScenario.launch<MainActivity>(intent).use { test() }
        } finally {
            prefs.edit().apply {
                before.forEach { (key, value) -> putString(key, value) }
                if (global == null) remove("folderAllowAll") else putBoolean("folderAllowAll", global)
            }.apply()
        }
    }

    @Test fun labeledActionsOpenTheSelectedFolder() {
        for ((look, action) in listOf("light" to "folders.open", "dark" to "folders.openAgent")) {
            launch(look = look) {
                // The first-use scene always asks, even with saved consent.
                waitFor("folders.ask.ok")
                node("folders.ask.ok").assertIsDisplayed().performClick()
                waitFor("folders.row.Developer")
                node("folders.row.Developer").performClick()
                waitFor("folders.row.cmux")
                node("folders.row.cmux").performClick()
                waitFor("folders.row.Packages")
                val terminal = node("folders.open").assertIsDisplayed().assertIsEnabled()
                    .assertTextContains("New Terminal").fetchSemanticsNode().boundsInRoot
                val chat = node("folders.openAgent").assertIsDisplayed().assertIsEnabled()
                    .assertTextContains("New Agent Chat").fetchSemanticsNode().boundsInRoot
                assertTrue(terminal.width > terminal.height && chat.width > chat.height)
                if (abs(chat.center.y - terminal.center.y) < 2f) {
                    assertTrue(chat.right <= terminal.left)
                } else {
                    assertTrue(terminal.bottom <= chat.top)
                }
                node(action).performTouchInput { click() }
                waitFor("workspace.tabs.toolbar")
                node("folders.sheet").assertDoesNotExist()
            }
        }
    }

    @Test fun firstUseShowsProtectedAndHiddenItems() = launch("workspace-new", null, "dark") {
        waitFor("workspaces.browseFolders")
        node("workspaces.browseFolders").performScrollTo().performClick()
        node("folders.ask.ok").assertIsDisplayed().performClick()
        waitFor("folders.row.Developer")
        assertEquals("allow", prefs.getString("folderAccess.studio", null))
        node("folders.locked.Documents").assertHasNoClickAction()
        node("folders.row.Library").assertHasClickAction()
        node("folders.row..ssh").assertDoesNotExist()
        node("folders.more").performClick()
        node("folders.showHidden").performClick()
        waitFor("folders.row..ssh")
        node("folders.row..ssh").assertHasClickAction().performClick()
        waitFor("folders.row.config")
        node("folders.row.config").assertHasNoClickAction()
    }

    @Test fun terminalOnlyMacHasOneLabeledButton() = launch("workspace-new-folders-terminal") {
        waitFor("folders.row.Developer")
        node("folders.openAgent").assertDoesNotExist()
        node("folders.open").assertTextContains("New Terminal").assertIsEnabled()
    }

    @Test fun hostRefusalDisablesBothStarts() = launch("workspace-new-folders-off") {
        waitFor("folders.error.off")
        node("folders.openAgent").assertIsNotEnabled()
        node("folders.open").assertIsNotEnabled()
    }

    @Test fun loadingDisablesBothStartsUntilMacAnswers() = launch("workspace-new-folders-loading") {
        waitFor("folders.loading")
        node("folders.openAgent").assertIsNotEnabled()
        node("folders.open").assertIsNotEnabled()
        waitFor("folders.row.Developer")
        node("folders.openAgent").assertIsEnabled()
        node("folders.open").assertIsEnabled()
    }

    @Test fun deniedAccessKeepsTypedPathWithoutBrowsing() = launch("workspace-new", "deny") {
        waitFor("workspaces.openFolder")
        node("workspaces.browseFolders").assertDoesNotExist()
        node("workspaces.openFolder").performScrollTo().performClick()
        node("workspaces.openFolder.path").performTextInput("~/Developer/cmux")
        ui.onNodeWithText("Open").performClick()
        waitFor("workspace.tabs.toolbar")
        node("folders.sheet").assertDoesNotExist()
        assertEquals("deny", prefs.getString("folderAccess.studio", null))
    }
}
