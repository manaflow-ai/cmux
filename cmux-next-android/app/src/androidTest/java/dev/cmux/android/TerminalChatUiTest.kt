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
class TerminalChatUiTest {
    @get:Rule val compose = createEmptyComposeRule()

    @Test fun chatHidesTheTerminalDockAndFindDismissesWithoutChangingFaces() {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val tab = prefs.getString("tab", null)
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", "terminal-chat")
        }
        try {
            ActivityScenario.launch<MainActivity>(intent).use {
                compose.waitUntil(20_000) {
                    compose.onAllNodesWithContentDescription("Show Terminal").fetchSemanticsNodes().size == 1
                }
                compose.onNodeWithTag("terminal-keybar").assertDoesNotExist()
                compose.onNodeWithTag("terminal-message").assertDoesNotExist()
                compose.onNodeWithContentDescription("Find in chat").performClick()
                compose.onNode(hasSetTextAction()).performTextInput("absent-search-token-397")
                compose.onNodeWithText("No results").assertIsDisplayed()
                compose.onNodeWithText("Done").performClick()
                compose.onNodeWithContentDescription("Show Terminal").performClick()
                compose.onNodeWithTag("terminal-keybar").assertIsDisplayed()
                compose.onNodeWithContentDescription("Switch Terminal and Chat").performScrollTo().performClick()
                compose.onNodeWithContentDescription("Show Terminal").assertIsDisplayed()
                compose.onNodeWithTag("terminal-keybar").assertDoesNotExist()
            }
        } finally {
            prefs.edit().putString("tab", tab).apply()
        }
    }
}
