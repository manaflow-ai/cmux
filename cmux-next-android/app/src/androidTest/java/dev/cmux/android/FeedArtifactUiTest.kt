package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Use the isolated demo account and the actual bundled file, provider, decoder and picker strip. */
@RunWith(AndroidJUnit4::class)
class FeedArtifactUiTest {
    @get:Rule val compose = createEmptyComposeRule()

    private fun launch(scene: String, verify: () -> Unit) {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val tab = prefs.getString("tab", null)
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
        }
        try {
            ActivityScenario.launch<MainActivity>(intent).use {
                compose.waitForIdle()
                verify()
            }
        } finally {
            prefs.edit().putString("tab", tab).apply()
        }
    }

    private fun awaitNode(matcher: SemanticsMatcher) {
        compose.waitUntil(10_000) {
            compose.onAllNodes(matcher).fetchSemanticsNodes().isNotEmpty()
        }
    }

    @Test fun filteringSurvivesLayoutChangesAndClosingCode() = launch("feed-artifacts") {
        compose.onNodeWithTag("artifacts.list").assertIsDisplayed()
        compose.onNodeWithTag("artifacts.filter.Code").performScrollTo().performClick()
        compose.onNodeWithTag("artifacts.layout").performClick()
        compose.onNodeWithTag("artifacts.grid").assertIsDisplayed()
        compose.onNodeWithText("README.md").assertDoesNotExist()
        compose.onNodeWithText("mux.rs").performClick()
        awaitNode(hasTestTag("artifact.wrap"))
        val toggle = compose.onNodeWithTag("artifact.wrap")
        toggle.assertIsDisplayed().assertIsOff().performClick().assertIsOn()
        toggle.assertIsDisplayed().performClick().assertIsOff()
        compose.onNodeWithTag("artifact.close").performClick()
        compose.onNodeWithTag("artifacts.filter.Code").performScrollTo().assertIsSelected()
        compose.onNodeWithTag("artifacts.layout").performClick()
        compose.onNodeWithTag("artifacts.list").assertIsDisplayed()
    }

    @Test fun htmlHasPreviewSourceAndOneMoreMenu() = launch("feed-artifacts-preview") {
        awaitNode(hasTestTag("artifact.mode.source"))
        fun checkToolbar(showingSource: Boolean) {
            val tools = compose.onNodeWithTag("artifact.tools").fetchSemanticsNode().boundsInRoot
            val buttons = listOf("artifact.mode.preview", "artifact.mode.source", "artifact.more").map {
                compose.onNodeWithTag(it).assertIsDisplayed().fetchSemanticsNode().boundsInRoot
            }
            buttons.forEach {
                assertEquals(tools.center.y, it.center.y, 1f)
                assertTrue(it.left >= tools.left && it.right <= tools.right)
            }
            buttons.zipWithNext().forEach { (left, right) -> assertTrue(left.right <= right.left) }
            val selected = if (showingSource) "source" else "preview"
            compose.onNodeWithTag("artifact.mode.$selected").assertIsSelected()
        }
        checkToolbar(showingSource = false)
        compose.onNodeWithTag("artifact.mode.source").performClick()
        awaitNode(hasTestTag("artifact.wrap"))
        checkToolbar(showingSource = true)
        compose.onNodeWithTag("artifact.more").performClick()
        compose.onNodeWithText("Copy Contents").assertIsDisplayed()
        compose.onNodeWithText("Copy Path").assertIsDisplayed()
    }

    @Test fun unavailablePreviewCanRetry() = launch("feed-artifacts-unavailable") {
        compose.onNodeWithText("Connect to your Mac to preview this.").assertIsDisplayed()
        compose.onNodeWithTag("artifact.retry").performClick()
        compose.onNodeWithTag("artifacts.list").assertIsDisplayed()
    }

    @Test fun removePreparedAttachmentReturnsToEmptyStrip() = launch("feed-artifacts-upload") {
        awaitNode(hasText("Attached"))
        compose.onNodeWithContentDescription("Remove terminal.jpg").performClick()
        awaitNode(hasText("Nothing referenced"))
        compose.onNodeWithContentDescription("Remove terminal.jpg").assertDoesNotExist()
    }
}
