package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** The tab grid's More menu owns workspace actions. New tab creation stays in
 * the bottom (+), as on iOS. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class AndroidGridMoreNoNewParityDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()

    @Test fun gridMoreOmitsNewWhileTheBottomBarOffersNew() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previous = prefs.getString("tab", null)
        try {
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                putExtra("screen", "overview")
            }
            ActivityScenario.launch<MainActivity>(intent).use {
                compose.waitUntilAtLeastOneExists(hasTestTag("workspace.tabs.grid"), 15_000)
                compose.onNodeWithTag("workspace.grid.more", useUnmergedTree = true).performClick()
                compose.onNodeWithText("New Tab").assertDoesNotExist()
                compose.onNodeWithText("New Agent Chat With…").assertDoesNotExist()
                compose.onNodeWithTag("workspace.grid.new", useUnmergedTree = true).assertIsDisplayed()
            }
        } finally {
            prefs.edit().putString("tab", previous).apply()
        }
    }
}
