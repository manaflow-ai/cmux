package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.click
import androidx.compose.ui.test.swipe
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class ShellDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val wide get() = context.resources.configuration.let {
        WorkspaceLayout(it.screenWidthDp, it.screenHeightDp, null, true).wide
    }
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val prefs get() = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)

    private fun launch(block: () -> Unit) {
        val oldFeed = prefs.takeIf { it.contains("feed") }?.getBoolean("feed", false)
        val oldTab = prefs.getString("tab", null)
        try {
            prefs.edit().remove("feed").apply()
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                putExtra("screen", "settings")
            }
            ActivityScenario.launch<MainActivity>(intent).use {
                ui.waitForIdle()
                block()
            }
        } finally {
            val editor = prefs.edit().putString("tab", oldTab)
            if (oldFeed == null) editor.remove("feed") else editor.putBoolean("feed", oldFeed)
            editor.apply()
        }
    }

    @Test fun searchIsAnActionAndSettingsKeepsItsOwnStack() = launch {
        ui.onNodeWithTag("settings.appearance").performScrollTo().performClick()
        ui.onNodeWithTag("settings.appearance.dark").assertIsDisplayed()
        // Deliver real down/up events so a press observer on the whole bar cannot
        // silently defer hiding the tabs for Search's first half second.
        ui.onNodeWithTag("shell.search").performTouchInput { click() }
        ui.onNodeWithContentDescription("Search workspaces").assertIsDisplayed()
        if (wide) ui.onNodeWithTag("shell.tab.workspaces").assertIsSelected()
        else ui.onNodeWithTag("shell.tab.workspaces").assertDoesNotExist()
        ui.onNodeWithText("Cancel").performClick()
        ui.onNodeWithTag("shell.tab.workspaces").assertIsSelected()
        ui.onNodeWithTag("shell.tab.settings").performClick()
        ui.onNodeWithTag("settings.appearance.dark").assertIsDisplayed()
        ui.onNodeWithTag("shell.tab.settings").performClick()
        ui.onNodeWithTag("settings.root").assertIsDisplayed()
    }

    @Test fun pageOpeningDuringTabPressStaysOpenAndTheTabReturnsAtRest() = launch {
        val workspaces = ui.onNodeWithTag("shell.tab.workspaces")
        workspaces.performClick()
        ui.waitUntil(10_000) { ui.onAllNodesWithText("ghostty").fetchSemanticsNodes().isNotEmpty() }
        val initialSize = workspaces.fetchSemanticsNode().size
        workspaces.performTouchInput { down(center) }
        // A separate accessibility action delivers a page while the original finger is still down.
        ui.onNodeWithText("ghostty").performSemanticsAction(SemanticsActions.OnClick)
        ui.onNodeWithTag("workspace.tabs.toolbar").assertIsDisplayed()
        workspaces.assertIsDisplayed()
        workspaces.performTouchInput { up() }
        ui.mainClock.advanceTimeBy(600)
        if (wide) workspaces.assertIsDisplayed().assertIsSelected() else workspaces.assertDoesNotExist()
        ui.onNodeWithTag("workspace.tabs.toolbar").assertIsDisplayed()
        androidx.test.espresso.Espresso.pressBack()
        workspaces.assertIsSelected()
        org.junit.Assert.assertEquals(initialSize, workspaces.fetchSemanticsNode().size)
    }

    @Test fun tabPlacementTracksTheWorkspaceSizeClass() = launch {
        val tablet = ui.onNodeWithTag("shell.tablet.bar")
        if (wide) tablet.assertIsDisplayed() else tablet.assertDoesNotExist()
        val settings = ui.onNodeWithTag("shell.tab.settings").assertIsDisplayed().assertIsSelected()
        val search = ui.onNodeWithTag("shell.search").assertIsDisplayed()
        val root = ui.onNodeWithTag("settings.root").assertIsDisplayed().fetchSemanticsNode().boundsInWindow
        for (control in listOf(settings, search)) {
            val button = control.fetchSemanticsNode().boundsInWindow
            if (wide) org.junit.Assert.assertTrue(button.bottom <= root.top + 1f)
            else org.junit.Assert.assertTrue(button.top >= root.bottom - 1f)
        }
    }

    @Test fun optionalFeedRespondsToLivePreferenceChanges() = launch {
        ui.onNodeWithTag("shell.tab.feed").assertDoesNotExist()
        ui.runOnIdle { prefs.edit().putBoolean("feed", true).apply() }
        ui.onNodeWithTag("shell.tab.feed").performClick().assertIsSelected()
        ui.runOnIdle { prefs.edit().putBoolean("feed", false).apply() }
        ui.onNodeWithTag("shell.tab.feed").assertDoesNotExist()
        ui.onNodeWithTag("shell.tab.chief").assertIsSelected()
    }

    @Test fun chiefTeamsSwipeKeepsTrackingWhenTheScrimAppears() = launch {
        ui.onNodeWithTag("shell.tab.chief").performClick()
        val container = ui.onNodeWithTag("shell.drawer")
        container.performTouchInput {
            swipe(Offset(4f, center.y), Offset(width * .8f, center.y), 450)
        }
        ui.onNodeWithText("Build Fleet").assertIsDisplayed()
        container.performTouchInput {
            swipe(Offset(width * .65f, center.y), Offset(4f, center.y), 320)
        }
        ui.onNodeWithText("Build Fleet").assertDoesNotExist()
        ui.onNodeWithTag("shell.tab.chief").assertIsSelected()
    }

    @Test fun teamDrawerOpensWithoutChangingTabsAndBackClosesIt() = launch {
        ui.onNodeWithContentDescription("Teams").performClick()
        ui.onNodeWithText("Build Fleet").assertIsDisplayed()
        androidx.test.espresso.Espresso.pressBack()
        ui.onNodeWithText("Build Fleet").assertDoesNotExist()
        ui.onNodeWithTag("shell.tab.settings").assertIsSelected()
    }
}
