package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.json.JSONArray
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Regression coverage for TE-09 / terminal-dock-every-tab.
 *
 * The iOS regression occurred when a terminal page kept a cached or connecting frame over the
 * page's own dock. Android exercises the same invariant across the demo's attached, connecting,
 * offline, refused, error and closed states. This checks each dock independently of a Mac link.
 */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class TerminalChatDockDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()

    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext

    private fun launch(scene: String, status: String?, body: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previousTab = prefs.getString("tab", null)
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
        }
        try {
            ActivityScenario.launch<MainActivity>(intent).use { scenario ->
                val phase = if (status == null) {
                    hasContentDescription("Keyboard") and isEnabled() and hasAnyAncestor(hasTestTag("terminal-keybar"))
                } else hasText(status)
                try {
                    compose.waitUntil(30_000) {
                        compose.onAllNodes(phase).fetchSemanticsNodes().isNotEmpty() &&
                            compose.onAllNodesWithTag("terminal-keybar").fetchSemanticsNodes().isNotEmpty() &&
                            compose.onAllNodesWithTag("terminal-message").fetchSemanticsNodes().isNotEmpty()
                    }
                    awaitCommit(scenario)
                    body(scenario)
                } catch (failure: Throwable) {
                    throw AssertionError("Dock scene $scene expected " + (status ?: "enabled keyboard"), failure)
                }
            }
        } finally {
            prefs.edit().putString("tab", previousTab).apply()
        }
    }

    @Test
    fun everyConnectionStateKeepsItsOwnKeyRowAndComposer() {
        // `terminal` is attached and ready. The remaining scenes intentionally leave the
        // renderer in a connecting/error/offline/refused/closed state.
        val scenes = mapOf(
            "terminal" to null,
            "terminal-loading" to "Connecting…",
            "terminal-disconnected" to "This Mac is offline.",
            "terminal-refused" to "The Mac refused this terminal.",
            "terminal-error" to "Can’t reach this terminal.",
            "terminal-closed" to "This terminal closed.",
        )
        // MainActivity rejects unknown debug routes and would otherwise open the live app.
        val routes = context.assets.open("scenes.json").bufferedReader().use { JSONArray(it.readText()) }
        val registered = (0 until routes.length()).map { routes.getString(it) }.toSet()
        check(registered.containsAll(scenes.keys)) { "Missing demo routes " + (scenes.keys - registered) }
        for ((scene, status) in scenes) launch(scene, status) { scenario ->
            val grid = compose.onNodeWithTag("terminal-grid").assertIsDisplayed()
                .fetchSemanticsNode().boundsInRoot
            val keybar = compose.onNodeWithTag("terminal-keybar").assertIsDisplayed()
                .fetchSemanticsNode().boundsInRoot
            val composer = compose.onNodeWithTag("terminal-message").assertIsDisplayed()
                .fetchSemanticsNode().boundsInRoot
            assertTrue("$scene key row must remain below terminal content", grid.bottom <= keybar.top + 1f)
            assertTrue("$scene composer must remain below key row", keybar.bottom <= composer.top + 1f)
            assertTrue("$scene composer must stay inside the window", composer.height > 0f)
            // Touch coordinates exercise the actual hit region, including any overlaid waiting frame.
            compose.onNodeWithTag("terminal-message").performTouchInput { click() }.assertIsFocused()
            compose.assertTerminalLayout(scenario, keyboard = true)
            compose.onNodeWithContentDescription("Customize Keys").performTouchInput { click() }
            compose.waitUntil(15_000) {
                compose.onAllNodesWithText("Customize Keys").fetchSemanticsNodes().isNotEmpty()
            }
            compose.onNodeWithText("Done").performScrollTo().performClick()
            compose.onNodeWithText("Customize Keys").assertDoesNotExist()
        }
    }
}
