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

/** ART on API 35 rejected ChiefThread's original DEX method during class
 * verification. Exercise actual activity routes so JVM tests cannot mask it. */
@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class ChiefRouteSmokeDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext

    private fun launch(scene: String, verify: () -> Unit) {
        check(BuildConfig.DEBUG)
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
            putExtra("appearance", "light")
        }
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previousTab = prefs.getString("tab", null)
        val existingZoom = prefs.contains("chief.zoom")
        try {
            ActivityScenario.launch<MainActivity>(intent).use {
                compose.waitForIdle()
                verify()
            }
        } finally {
            val edit = prefs.edit().putString("tab", previousTab)
            if (!existingZoom) edit.remove("chief.zoom")
            edit.apply()
        }
    }

    private fun awaitTag(tag: String) {
        compose.waitUntil(10_000) {
            compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty()
        }
    }

    private fun assertCoreChrome() {
        awaitTag("chief.header")
        compose.onNodeWithTag("chief.header").assertIsDisplayed()
        compose.onNodeWithTag("chief.transcript").assertIsDisplayed()
        compose.onNodeWithTag("chief.field").assertIsDisplayed()
        compose.onNodeWithTag("chief.composer", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithTag("chief.controls").assertIsDisplayed()
    }

    @Test fun chiefRootOpensHistoryAndComposer() = launch("chief") {
        assertCoreChrome()
        compose.onNodeWithTag("chief.message.approval", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText("Message Chief").assertIsDisplayed()
    }

    @Test fun chiefFailureRouteKeepsRetryableChrome() = launch("chief-error") {
        assertCoreChrome()
        compose.onNodeWithText("Open Chief on your Mac, then try again.").assertIsDisplayed()
        compose.onNodeWithText("Try Again").assertIsDisplayed()
    }

    @Test fun chiefEmptyRouteKeepsStartPromptAndComposer() = launch("chief-empty") {
        assertCoreChrome()
        compose.onNodeWithText("Start a conversation").assertIsDisplayed()
        compose.onNodeWithContentDescription("Add").assertIsDisplayed()
    }

    @Test fun chiefLoadingRouteKeepsHeaderAndComposerWhileWaiting() = launch("chief-loading") {
        assertCoreChrome()
        compose.onNodeWithTag("chief.transcript").assertIsDisplayed()
        compose.onNodeWithText("Message Chief").assertIsDisplayed()
    }

    @Test fun chiefHistoryRouteStartsAtTheBottom() = launch("chief-history") {
        assertCoreChrome()
        compose.onNodeWithText("Message 120").assertIsDisplayed()
    }

    @Test fun chiefHistoryMarkdownRouteShowsTranscriptAndMenu() = launch("chief-markdown") {
        assertCoreChrome()
        compose.onNodeWithTag("chief.message.markdown", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithContentDescription("More").assertIsDisplayed()
    }
}
