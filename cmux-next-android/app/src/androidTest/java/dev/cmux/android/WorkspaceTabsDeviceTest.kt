package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.activity.compose.setContent
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.lifecycle.Lifecycle
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.CompletableDeferred
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class WorkspaceTabsDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val prefs get() = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)

    // The standalone Agent fixture intentionally omits the workspace toolbar.
    // "tabs" opens the same Agent thread inside a workspace with its real chip.
    private fun launch(scene: String, appearance: String, quick: String, body: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val tab = prefs.getString("tab", null)
        val horizontal = prefs.takeIf { it.contains("horizontalTabs") }?.getBoolean("horizontalTabs", true)
        val originalMenu = prefs.getString("devswitch.tabs.pageMenu", null)
        val originalQuick = prefs.getString("devswitch.tabs.quickSlide", null)
        val originalPaging = prefs.getString("devswitch.tabs.contentPaging", null)
        try {
            prefs.edit().putBoolean("horizontalTabs", true)
                .putString("devswitch.tabs.contentPaging", "on")
                .putString("devswitch.tabs.pageMenu", "drawer")
                .putString("devswitch.tabs.quickSlide", quick)
                .apply()
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                putExtra("screen", scene)
                putExtra("appearance", appearance)
            }
            ActivityScenario.launch<MainActivity>(intent).use { scenario ->
                ui.waitUntilAtLeastOneExists(hasTestTag("workspace.tabs.active"), 15_000)
                body(scenario)
            }
        } finally {
            val editor = prefs.edit().putString("tab", tab)
                .putString("devswitch.tabs.contentPaging", originalPaging)
                .putString("devswitch.tabs.pageMenu", originalMenu)
                .putString("devswitch.tabs.quickSlide", originalQuick)
            if (horizontal == null) editor.remove("horizontalTabs") else editor.putBoolean("horizontalTabs", horizontal)
            editor.apply()
        }
    }

    @Test fun terminalComposerAndBottomEdgePageButKeysAndEditingStayOnTheTerminal() {
        for (appearance in listOf("light", "dark")) launch("terminal", appearance, "dock") {
            fun active(title: String) {
                ui.waitUntilAtLeastOneExists(hasTestTag("workspace.tabs.active") and hasText(title), 10_000)
                ui.waitForIdle()
            }
            fun previous() {
                active("Preview")
                ui.onNodeWithContentDescription("Previous tab, zsh").performClick()
                active("zsh")
            }
            active("zsh")
            val field = ui.onNodeWithTag("terminal-message")
            field.performTouchInput { swipeLeft() }
            previous()
            // Start on the empty padding under the field, above the system navigation bar.
            val dock = ui.onNodeWithTag("terminal-composer")
            val bottom = dock.fetchSemanticsNode().boundsInRoot.bottom
            ui.onRoot().performTouchInput {
                swipe(Offset(width * .8f, bottom + 2f), Offset(width * .2f, bottom + 2f), 250)
            }
            previous()
            ui.onNodeWithTag("terminal-key-scroll").performTouchInput { swipeLeft() }
            active("zsh")
            field.performClick().performTextInput("echo keep this draft")
            field.performTouchInput { swipeLeft() }
            active("zsh")
            field.assertIsFocused().assertTextContains("echo keep this draft")
        }
    }

    @Test fun chipTapOpensTheActivePageMenuWithQuickSlideOnAndOff() {
        for (scene in listOf("tabs", "browser", "terminal")) {
            for (quick in listOf("dock", "off")) launch(scene, "dark", quick) {
                val current = ui.onNodeWithTag("workspace.tabs.active").assertIsSelected()
                current.performTouchInput { click(center) }
                ui.waitUntilAtLeastOneExists(hasText("Command Palette…"), 5_000)
                ui.onNodeWithText("Command Palette…").assertIsDisplayed()
                ui.onNodeWithTag("workspace.tabs.grid").assertDoesNotExist()
                ui.onNodeWithText("Rename Tab…").performScrollTo().assertIsDisplayed()
                ui.onNodeWithText("New Tab Group").performScrollTo().assertIsDisplayed()
            }
        }
    }

    @Test fun drawerStaysAboveHostControlsAcrossResume() = launch("terminal", "dark", "dock") { scenario ->
        val chip = ui.onNodeWithTag("workspace.tabs.active")
        val overview = ui.onNodeWithContentDescription("Tab overview")
        val back = ui.onNodeWithContentDescription("Back")
        val before = chip.assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        back.assertIsDisplayed()
        overview.assertIsDisplayed()
        chip.performClick()
        fun verifyDrawer() {
            ui.waitUntil(10_000) { ui.onNodeWithText("Command Palette…").isDisplayed() }
            overview.assertIsNotDisplayed()
            back.assertIsNotDisplayed()
            chip.assertIsNotDisplayed()
        }
        verifyDrawer()
        scenario.moveToState(Lifecycle.State.CREATED)
        scenario.moveToState(Lifecycle.State.RESUMED)
        verifyDrawer()
        androidx.test.espresso.Espresso.pressBack()
        ui.waitUntil(10_000) { chip.isDisplayed() }
        overview.assertIsDisplayed()
        back.assertIsDisplayed()
        org.junit.Assert.assertEquals(before, chip.fetchSemanticsNode().boundsInRoot)
    }

    @Test fun drawerCanPinAndRenameThenPaletteFindsHiddenActions() {
        for (appearance in listOf("light", "dark")) launch("terminal", appearance, "dock") {
            fun openMenu() {
                ui.onNodeWithTag("workspace.tabs.active").performClick()
                ui.waitUntilAtLeastOneExists(hasText("Command Palette…"), 5_000)
            }
            openMenu()
            ui.onNodeWithText("Pin Tab").performScrollTo().performClick()
            openMenu()
            ui.onNodeWithText("Unpin Tab").performScrollTo().assertIsDisplayed()
            ui.onNodeWithText("Rename Tab…").performScrollTo().performClick()
            ui.onNodeWithText("Name").performTextReplacement("short name")
            ui.onNodeWithText("Save").performClick()
            ui.onNodeWithTag("workspace.tabs.active").assertTextContains("short name")
            openMenu()
            ui.onNodeWithText("Copy Directory").assertDoesNotExist()
            ui.onNodeWithText("Command Palette…").performClick()
            ui.onNodeWithText("Search actions").performTextInput("copy dir")
            ui.onNodeWithText("Copy Directory").assertIsDisplayed()
        }
    }

    @Test fun savedGroupCommandsReachTheEmptyDemoWithoutWritingToAMac() = launch("terminal", "light", "dock") {
        ui.onNodeWithTag("workspace.tabs.active").performClick()
        ui.onNodeWithText("Command Palette…").performClick()
        ui.onNodeWithText("Search actions").performTextInput("saved tab group")
        ui.onNodeWithText("Delete Saved Tab Group…").assertIsDisplayed()
        ui.onNodeWithText("Reopen Saved Tab Group…").assertIsDisplayed().performClick()
        ui.waitUntilAtLeastOneExists(hasText("No saved tab groups on Mac Studio. Pin Group saves one."), 5_000)
        ui.onNodeWithTag("workspace.tabs.active").assertIsDisplayed()
    }

    @Test fun tabGroupPageChangesTheSelectedTabAndReturnsToItsMenu() {
        for (appearance in listOf("light", "dark")) launch("terminal", appearance, "dock") {
            fun menu(label: String) {
                ui.onNodeWithTag("workspace.tabs.active").performClick()
                ui.waitUntilAtLeastOneExists(hasText("Command Palette…"), 5_000)
                ui.onNodeWithText(label).performScrollTo().performClick()
            }
            fun option(tag: String) {
                val node = hasTestTag("tabGroup.$tag")
                ui.onNodeWithTag("tabGroup.list").performScrollToNode(node)
                ui.onNode(node).performScrollTo().assertIsEnabled().performClick()
            }
            menu("New Tab Group")
            menu("Tab Group: Red group…")
            ui.onNodeWithTag("tabGroup.page").assertIsDisplayed()
            ui.onNodeWithTag("tabGroup.tab.cmux-terminal").assertTextContains("zsh")
            option("Rename")
            ui.onNodeWithTag("tabGroup.rename.field").performTextReplacement("Build")
            ui.onNodeWithText("Rename").performClick()
            ui.onNodeWithText("Build").assertIsDisplayed()
            option("Collapse")
            option("Expand")
            option("Save")
            option("Unsave")
            option("moveToSplit")
            ui.onNodeWithText("To the Right").performClick()
            option("Ungroup")
            ui.waitUntilAtLeastOneExists(hasTestTag("workspace.tabs.active"), 5_000)
            ui.onNodeWithTag("workspace.tabs.active").assertTextContains("zsh").performClick()
            ui.onNodeWithText("New Tab Group").performScrollTo().assertIsDisplayed()
        }
    }

    @Test fun savedGroupPickerBlocksDuplicateTapsAndPermitsDeletingOpenGroups() {
        for (action in SavedGroupAction.entries) launch("terminal", "dark", "dock") { scenario ->
            val open = AndroidSavedTabGroup("a", "Main", "red", 2, 1, true)
            val saved = AndroidSavedTabGroup("b", "", "blue", 1, 0, false)
            val sent = mutableListOf<String>()
            val release = CompletableDeferred<Unit>()
            val notices = mutableListOf<String>()
            scenario.onActivity { host ->
                host.setContent {
                    MaterialTheme {
                        WorkspaceSavedGroupPicker(action, "Mac", load = { listOf(open, saved) },
                            pick = { sent.add(it.id); release.await() }, dismiss = {}, notify = { notices.add(it) })
                    }
                }
            }
            val first = ui.onNodeWithTag("saved-group.${action.tag}.a")
            val second = ui.onNodeWithTag("saved-group.${action.tag}.b")
            first.assertIsDisplayed().assertTextContains("Open · 2 terminals, 1 browser tab")
            second.assertIsDisplayed().assertTextContains("Blue group")
            val deleting = action == SavedGroupAction.Delete
            if (deleting) first.assertIsEnabled() else first.assertIsNotEnabled()
            val pick = if (deleting) first else second
            pick.performClick()
            first.assertIsNotEnabled()
            second.assertIsNotEnabled()
            pick.performTouchInput { click() }
            ui.runOnIdle {
                assertEquals(listOf(if (deleting) "a" else "b"), sent)
                release.complete(Unit)
            }
            ui.runOnIdle {
                assertEquals(listOf(if (deleting) "Deleted Main." else "Reopened Blue group."), notices)
            }
        }
    }
}
