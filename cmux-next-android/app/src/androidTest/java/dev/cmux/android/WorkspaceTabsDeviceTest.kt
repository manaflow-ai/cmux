package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.lifecycle.Lifecycle
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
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
        try {
            prefs.edit().putBoolean("horizontalTabs", true)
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
                .putString("devswitch.tabs.pageMenu", originalMenu)
                .putString("devswitch.tabs.quickSlide", originalQuick)
            if (horizontal == null) editor.remove("horizontalTabs") else editor.putBoolean("horizontalTabs", horizontal)
            editor.apply()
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
                ui.onNodeWithText("New Tab Group…").performScrollTo().assertIsDisplayed()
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
}
