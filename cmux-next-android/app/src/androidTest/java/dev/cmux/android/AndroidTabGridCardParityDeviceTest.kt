package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** A grid card activates the already captured tab page directly. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class AndroidTabGridCardParityDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()

    @Test fun tappingAnotherCardLeavesTheGridForItsLivePage() {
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
                val card = compose.onNodeWithTag("workspace.grid.card.cmux-browser", useUnmergedTree = true)
                card.assertIsDisplayed().performClick()
                compose.waitUntilAtLeastOneExists(hasTestTag("workspace.tabs.page"), 10_000)
                compose.onNodeWithTag("workspace.tabs.page").assertIsDisplayed()
                compose.onNodeWithTag("workspace.tabs.grid").assertDoesNotExist()
            }
        } finally {
            prefs.edit().putString("tab", previous).apply()
        }
    }
}
