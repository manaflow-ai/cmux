package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Regression coverage for TE-09 / terminal-dock-every-tab.
 *
 * The iOS regression occurred when a terminal page kept a cached or connecting frame over the
 * page's own dock. Android exercises the same invariant across the demo's attached, connecting,
 * offline, refused, error and closed states. A real workspace with several tabs is
 * covered by the same route for every selected tab, while these deterministic states make the
 * test independent of a Mac link.
 */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class TerminalChatDockDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()

    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext

    private fun launch(scene: String, body: () -> Unit) {
        check(BuildConfig.DEBUG)
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previousTab = prefs.getString("tab", null)
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
        }
        try {
            ActivityScenario.launch<MainActivity>(intent).use {
                compose.waitUntil(20_000) {
                    compose.onAllNodesWithTag("terminal-keybar").fetchSemanticsNodes().isNotEmpty() &&
                        compose.onAllNodesWithTag("terminal-message").fetchSemanticsNodes().isNotEmpty()
                }
                body()
            }
        } finally {
            prefs.edit().putString("tab", previousTab).apply()
        }
    }

    @Test
    fun everyConnectionStateKeepsItsOwnKeyRowAndComposer() {
        // `terminal` is attached and ready. The remaining scenes intentionally leave the
        // renderer in a connecting/error/offline/refused/closed state.
        val scenes = listOf(
            "terminal", "terminal-loading", "terminal-connecting",
            "terminal-offline", "terminal-disconnected", "terminal-refused", "terminal-error",
            "terminal-closed",
        )
        for (scene in scenes) launch(scene) {
            val grid = compose.onNodeWithTag("terminal-grid").assertIsDisplayed()
                .fetchSemanticsNode().boundsInRoot
            val keybar = compose.onNodeWithTag("terminal-keybar").assertIsDisplayed()
                .fetchSemanticsNode().boundsInRoot
            val composer = compose.onNodeWithTag("terminal-message").assertIsDisplayed()
                .fetchSemanticsNode().boundsInRoot
            assertTrue("$scene key row must remain below terminal content", grid.bottom <= keybar.top + 1f)
            assertTrue("$scene composer must remain below key row", keybar.bottom <= composer.top + 1f)
            assertTrue("$scene composer must stay inside the window", composer.height > 0f)
        }
    }
}
