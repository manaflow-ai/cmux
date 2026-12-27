package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** New Agent Chat is the only agent creation row. Agent/model choices belong
 * to the started chat's composer picker. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class AndroidNewAgentChatOnlyParityDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()

    @Test fun newTabListsOnlyNewAgentChat() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previous = prefs.getString("tab", null)
        try {
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                putExtra("screen", "workspaces")
            }
            ActivityScenario.launch<MainActivity>(intent).use {
                compose.waitUntilAtLeastOneExists(hasTestTag("workspaces.new"), 15_000)
                compose.onNodeWithTag("workspaces.new").performClick()
                compose.onNodeWithTag("workspaces.newAgentChatOn").assertIsDisplayed()
                compose.onNodeWithText("New Agent Chat With…").assertDoesNotExist()
            }
        } finally {
            prefs.edit().putString("tab", previous).apply()
        }
    }
}
