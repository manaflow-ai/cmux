package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.assertTextContains
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Exercises the real Chief composer state with two picker-like content URIs.
 * The fixture is deterministic, but the previews, remove gesture and state
 * transition are the production composables used after PickMultipleVisualMedia. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class ChiefMultiPhotoDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()

    @Test fun chiefPhotoPickerConfirmKeepsBothPickedPhotosAndRemoveOneWorks() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val oldTab = prefs.getString("tab", null)
        try {
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                putExtra("screen", "chief-media-multiple")
                putExtra("appearance", "light")
            }
            ActivityScenario.launch<MainActivity>(intent).use {
                compose.waitUntil(10_000) {
                    compose.onAllNodesWithContentDescription("Remove attachment").fetchSemanticsNodes().size == 2
                }
                compose.onAllNodesWithContentDescription("Remove attachment").assertCountEquals(2)
                compose.waitUntil(15_000) {
                    compose.onAllNodesWithTag("chief.media.thumbnail", useUnmergedTree = true).fetchSemanticsNodes().size == 2
                }
                compose.onNodeWithContentDescription("terminal.jpg", useUnmergedTree = true).assertIsDisplayed()
                compose.onNodeWithContentDescription("terminal-copy.jpg", useUnmergedTree = true).assertIsDisplayed()
                compose.onAllNodesWithContentDescription("Remove attachment")[0].assertIsDisplayed().performClick()
                compose.waitUntil(5_000) {
                    compose.onAllNodesWithContentDescription("Remove attachment").fetchSemanticsNodes().size == 1
                }
                compose.onAllNodesWithContentDescription("Remove attachment").assertCountEquals(1)
                compose.onAllNodesWithTag("chief.media.thumbnail", useUnmergedTree = true).assertCountEquals(1)
                compose.onNodeWithContentDescription("terminal.jpg", useUnmergedTree = true).assertDoesNotExist()
                compose.onNodeWithContentDescription("terminal-copy.jpg", useUnmergedTree = true).assertIsDisplayed()
            }
        } finally {
            prefs.edit().putString("tab", oldTab).apply()
        }
    }

    @Test fun chiefTopTapsReadOnlyOneLoadedPageAndKeepComposerResponsive() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val oldTab = prefs.getString("tab", null)
        try {
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                putExtra("screen", "chief-history")
                putExtra("appearance", "light")
            }
            ActivityScenario.launch<MainActivity>(intent).use {
                compose.waitUntilAtLeastOneExists(hasTestTag("chief.loadedTop"), 10_000)
                compose.onNodeWithTag("chief.loadedTop").performClick().performClick()
                compose.waitUntilAtLeastOneExists(hasText("Message 1"), 10_000)
                compose.onNodeWithText("Message 1").assertIsDisplayed()
                compose.onNodeWithText("Message 120").assertDoesNotExist()
                compose.onNodeWithTag("chief.composer", useUnmergedTree = true)
                    .performClick().performTextInput("still responsive")
                compose.onNodeWithTag("chief.composer", useUnmergedTree = true)
                    .assertTextContains("still responsive")
            }
        } finally {
            prefs.edit().putString("tab", oldTab).apply()
        }
    }
}
