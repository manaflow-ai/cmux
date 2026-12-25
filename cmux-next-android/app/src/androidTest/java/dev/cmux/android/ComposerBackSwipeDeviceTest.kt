package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.activity.BackEventCompat
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.SemanticsNodeInteraction
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Exercises the production predictive-back callback through a real debug
 * Activity. The page and its composer are measured together so a cancelled
 * gesture cannot leave either one behind. */
@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class ComposerBackSwipeDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext

    private fun launch(
        scene: String,
        pageTag: String,
        composerTag: String,
        body: (ActivityScenario<MainActivity>) -> Unit,
    ) {
        check(BuildConfig.DEBUG)
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
            putExtra("appearance", "dark")
        }
        ActivityScenario.launch<MainActivity>(intent).use { scenario ->
            ui.waitUntil(15_000) {
                ui.onAllNodes(hasTestTag(pageTag)).fetchSemanticsNodes().isNotEmpty() &&
                    ui.onAllNodes(hasTestTag(composerTag)).fetchSemanticsNodes().isNotEmpty()
            }
            body(scenario)
        }
    }

    private fun node(tag: String): SemanticsNodeInteraction = ui.onNodeWithTag(tag)

    private fun bounds(tag: String) = node(tag).fetchSemanticsNode().boundsInRoot

    private fun waitForIme(scenario: ActivityScenario<MainActivity>) {
        val ime = WindowInsetsCompat.Type.ime()
        ui.waitUntil(10_000) {
            var visible = false
            scenario.onActivity { activity ->
                visible = ViewCompat.getRootWindowInsets(activity.window.decorView)?.isVisible(ime) == true
            }
            visible
        }
    }

    private fun dispatchBack(
        scenario: ActivityScenario<MainActivity>,
        page: SemanticsNodeInteraction,
        composerTag: String,
        progress: Float,
        cancel: Boolean,
    ) {
        val pageBefore = page.fetchSemanticsNode().boundsInRoot
        val composerBefore = bounds(composerTag)
        val y = pageBefore.center.y
        scenario.onActivity { activity ->
            val dispatcher = activity.onBackPressedDispatcher
            dispatcher.dispatchOnBackStarted(BackEventCompat(0f, y, 0f, BackEventCompat.EDGE_LEFT))
            dispatcher.dispatchOnBackProgressed(BackEventCompat(pageBefore.width * progress, y, progress, BackEventCompat.EDGE_LEFT))
        }
        // Checking only the final state also passes if no gesture ever started.
        // Verify the actual page and the composer have moved as one mid-swipe.
        ui.waitUntil(5_000) { page.fetchSemanticsNode().boundsInRoot.left > pageBefore.left + 1f }
        val delta = page.fetchSemanticsNode().boundsInRoot.left - pageBefore.left
        assertEquals(pageBefore.width * progress, delta, 2f)
        assertEquals(delta, bounds(composerTag).left - composerBefore.left, 2f)
        scenario.onActivity { activity ->
            val dispatcher = activity.onBackPressedDispatcher
            if (cancel) dispatcher.dispatchOnBackCancelled() else dispatcher.onBackPressed()
        }
        ui.waitForIdle()
    }

    @Test fun terminalPredictiveBackCancelKeepsDraftImeAndRigidComposer() =
        launch("terminal", "workspace.tabs.surface", "terminal-composer") { scenario ->
            val page = node("workspace.tabs.surface")
            node("terminal-message").performClick().performTextInput("keep this draft")
            waitForIme(scenario)
            val pageBefore = bounds("workspace.tabs.surface")
            val composerBefore = bounds("terminal-composer")
            dispatchBack(scenario, page, "terminal-composer", progress = .42f, cancel = true)
            val pageAfter = bounds("workspace.tabs.surface")
            val composerAfter = bounds("terminal-composer")
            assertEquals(pageBefore.left, pageAfter.left, 1f)
            assertEquals(composerBefore.left, composerAfter.left, 1f)
            assertEquals(
                "composer and page keep their relative position",
                pageBefore.left - composerBefore.left,
                pageAfter.left - composerAfter.left,
                1f,
            )
            node("terminal-message").assertTextContains("keep this draft")
            assertTrue("terminal composer remains mounted", composerAfter.height > 0f)
            waitForIme(scenario)
        }

    @Test fun standaloneAgentPredictiveBackCancelKeepsComposerAttached() {
        check(BuildConfig.DEBUG)
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val key = "demo.embedAgentInWorkspace"
        val prior = if (prefs.contains(key)) prefs.getBoolean(key, false) else null
        try {
            check(prefs.edit().putBoolean(key, false).commit())
            launch("agent-markdown", "agent.page", "agent.composer.dock") { scenario ->
                val page = node("agent.page")
                val pageBefore = bounds("agent.page")
                val composerBefore = bounds("agent.composer.dock")
                dispatchBack(scenario, page, "agent.composer.dock", progress = .36f, cancel = true)
                val pageAfter = bounds("agent.page")
                val composerAfter = bounds("agent.composer.dock")
                assertEquals(pageBefore.left, pageAfter.left, 1f)
                assertEquals(composerBefore.left, composerAfter.left, 1f)
                assertEquals(pageBefore.left - composerBefore.left, pageAfter.left - composerAfter.left, 1f)
            }
        } finally {
            val restore = prefs.edit()
            if (prior == null) restore.remove(key) else restore.putBoolean(key, prior)
            check(restore.commit())
        }
    }

    @Test fun pushedChiefPredictiveBackCancelKeepsDraftAndComposerAttached() =
        launch("chief-keyboard", "chief.page", "chief.composer") { scenario ->
            val page = node("chief.page")
            val composer = node("chief.composer")
            composer.performClick().performTextInput("keep Chief draft")
            waitForIme(scenario)
            val pageBefore = bounds("chief.page")
            val composerBefore = bounds("chief.composer")
            dispatchBack(scenario, page, "chief.composer", progress = .38f, cancel = true)
            val pageAfter = bounds("chief.page")
            val composerAfter = bounds("chief.composer")
            assertEquals(pageBefore.left, pageAfter.left, 1f)
            assertEquals(composerBefore.left, composerAfter.left, 1f)
            assertEquals(pageBefore.left - composerBefore.left, pageAfter.left - composerAfter.left, 1f)
            composer.assertTextContains("keep Chief draft")
            waitForIme(scenario)
        }

    @Test fun terminalPredictiveBackCommitPopsTheRealWorkspacePage() =
        launch("terminal", "workspace.tabs.surface", "terminal-composer") { scenario ->
            val page = node("workspace.tabs.surface")
            dispatchBack(scenario, page, "terminal-composer", progress = .82f, cancel = false)
            ui.waitUntil(10_000) {
                ui.onAllNodes(hasTestTag("workspace.tabs.surface")).fetchSemanticsNodes().isEmpty() &&
                    ui.onAllNodes(hasTestTag("workspaces.list")).fetchSemanticsNodes().isNotEmpty()
            }
        }
}
