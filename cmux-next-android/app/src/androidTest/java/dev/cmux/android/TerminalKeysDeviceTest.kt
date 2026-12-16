package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo
import android.webkit.WebView
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.ComposeTestRule
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import kotlin.math.abs
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Uses the debug terminal and its real WebAssembly renderer. Never targets the live account. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class TerminalKeysDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()

    private val row = hasTestTag("terminal-keybar")
    private fun cap(name: String) = hasContentDescription(name) and hasAnyAncestor(row)
    private fun button(name: String) = compose.onNode(cap(name))
    private fun grid() = compose.onNodeWithTag("terminal-grid")
    private fun composer() = compose.onNodeWithTag("terminal-message")

    private fun launch(scene: String = "terminal", body: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val previous = listOf("keyBar", "terminalCustomKeys", "tab").associateWith { prefs.getString(it, null) }
        prefs.edit().putString("keyBar", defaultSettingsKeys).remove("terminalCustomKeys").apply()
        try {
            val intent = Intent(app, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                putExtra("screen", scene)
            }
            ActivityScenario.launch<MainActivity>(intent).use { scenario ->
                compose.waitUntil(30_000) {
                    compose.onAllNodes(cap("Keyboard") and isEnabled()).fetchSemanticsNodes().size == 1
                }
                body(scenario)
            }
        } finally {
            val editor = prefs.edit()
            previous.forEach { (name, value) -> editor.putString(name, value) }
            editor.apply()
        }
    }

    @Test fun keyRowStaysBetweenGridAndComposer() = launch { scenario ->
        compose.assertTerminalLayout(scenario, keyboard = false)
        composer().performClick().performTextInput("hold this draft")
        compose.assertTerminalLayout(scenario, keyboard = true)
        button("Keyboard").performClick()
        compose.assertTerminalLayout(scenario, keyboard = false)
        composer().assertTextContains("hold this draft")
    }

    @Test fun keyboardTogglePreservesField() = launch { scenario ->
        composer().performClick().performTextInput("preserved")
        compose.assertTerminalLayout(scenario, keyboard = true)
        repeat(4) { index ->
            button("Keyboard").performClick()
            compose.assertTerminalLayout(scenario, keyboard = index % 2 == 1)
            composer().assertTextContains("preserved")
        }
    }

    @Test fun hidingToolbarAndRevealingItWithGridTapPreservesDraft() = launch {
        composer().performClick().performTextInput("preserved")
        button("Hide Toolbar").performScrollTo().performClick()
        compose.onNode(row).assertDoesNotExist()
        composer().assertDoesNotExist()
        grid().performTouchInput { click(center) }
        compose.waitUntil(5_000) { compose.onAllNodes(row).fetchSemanticsNodes().size == 1 }
        composer().assertTextContains("preserved")
    }

    @Test fun armedTintStaysInsideCap() = launch {
        val before = button("Command").assertIsNotSelected().captureToImage().toPixelMap()
        val neighbor = button("Shift").captureToImage().toPixelMap()
        button("Command").performClick().assertIsSelected()
        val armed = button("Command").captureToImage().toPixelMap()
        val after = button("Shift").assertIsNotSelected().captureToImage().toPixelMap()
        assertEquals(neighbor.width, after.width)
        assertEquals(neighbor.height, after.height)
        val strip = (after.width / 7).coerceAtLeast(1)
        var lit = 0
        for (x in 0 until strip) for (y in 0 until after.height) {
            val l = neighbor[x, y]
            val r = after[x, y]
            assertTrue(abs(l.blue - r.blue) + abs(l.red - r.red) + abs(l.green - r.green) < .05f)
            if (abs(armed[x, y].blue - before[x, y].blue) > .10f) lit++
        }
        assertTrue("The active key should be highlighted", lit > 0)
    }

    @Test fun pinnedKeysSurviveScroll() = launch {
        val left = button("Keyboard").fetchSemanticsNode().boundsInRoot
        val right = button("Customize Keys").fetchSemanticsNode().boundsInRoot
        val scroller = compose.onNodeWithTag("terminal-key-scroll")
        button("Control").assertIsDisplayed()
        scroller.performTouchInput { swipeLeft() }
        button("Terminal Size").performScrollTo().assertIsDisplayed()
        button("Control").assertIsNotDisplayed()
        assertEquals(left, button("Keyboard").fetchSemanticsNode().boundsInRoot)
        assertEquals(right, button("Customize Keys").fetchSemanticsNode().boundsInRoot)
        scroller.performTouchInput { swipeRight() }
        button("Control").performScrollTo().assertIsDisplayed()
        button("Terminal Size").assertIsNotDisplayed()
    }

    @Test fun customKeysCanBeAddedAndRemoved() = launch {
        button("Customize Keys").performClick()
        compose.onNodeWithText("New custom key").performScrollTo().performClick()
        compose.onNodeWithTag("terminal-custom-title").performTextInput("SigInt")
        compose.onNodeWithText("Save").assertIsNotEnabled()
        compose.onNodeWithTag("terminal-custom-value").performTextInput("text")
        compose.onNodeWithText("Save").performClick()
        compose.onNodeWithText("Done").performScrollTo().performClick()
        button("SigInt").performScrollTo().assertIsDisplayed()
        button("Customize Keys").performClick()
        compose.onNodeWithContentDescription("Remove custom key").performScrollTo().performClick()
        compose.onNodeWithText("Done").performScrollTo().performClick()
        button("SigInt").assertDoesNotExist()
    }

    private fun View.descendants(): Sequence<View> = sequence {
        yield(this@descendants)
        val parent = this@descendants as? ViewGroup ?: return@sequence
        for (i in 0 until parent.childCount) yieldAll(parent.getChildAt(i).descendants())
    }

    /** Count only events in the disposable Vim fixture. No typed text or terminal bytes leave the page. */
    private fun observeJoystick(scenario: ActivityScenario<MainActivity>) {
        val installed = CompletableFuture<String?>()
        scenario.onActivity { activity ->
            val web = activity.window.decorView.descendants().filterIsInstance<WebView>().first { it.isShown }
            web.evaluateJavascript("""
                (() => {
                    const counts = window.joystickStats = {presses: 0, inputs: 0, downInputs: 0, writes: 0, draws: 0};
                    const press = terminalPress, push = input, output = write, paint = draw;
                    terminalPress = function() { counts.presses++; return press.apply(this, arguments); };
                    input = function(bytes) {
                        counts.inputs++;
                        if (bytes.length === 3 && bytes[0] === 27 && (bytes[1] === 91 || bytes[1] === 79)
                            && bytes[2] === 66) counts.downInputs++;
                        return push.apply(this, arguments);
                    };
                    write = function() { counts.writes++; return output.apply(this, arguments); };
                    draw = function() { counts.draws++; return paint.apply(this, arguments); };
                    return true;
                })()
            """.trimIndent()) { installed.complete(it) }
        }
        assertEquals("true", installed.get(10, TimeUnit.SECONDS))
    }

    /** Only reads state from this test's in-app, isolated demo terminal. */
    private fun awaitFrame(scenario: ActivityScenario<MainActivity>, condition: String) {
        val probe = """
            (() => {
                if (typeof g === "undefined" || !g || !t) return null;
                return {ok: !!($condition), alt, cursorX, cursorY, cols, rows, painted: snapshot.length,
                    keyboard: typeof terminalPress, bridge: typeof Phone.keys, joystick: window.joystickStats};
            })()
        """.trimIndent()
        var last: JSONObject? = null
        try {
            compose.waitUntil(30_000) {
                val result = CompletableFuture<String?>()
                scenario.onActivity { activity ->
                    val web = activity.window.decorView.descendants().filterIsInstance<WebView>().first { it.isShown }
                    web.evaluateJavascript(probe) { result.complete(it) }
                }
                val json = result.get(5, TimeUnit.SECONDS)?.takeIf { it.startsWith("{") } ?: return@waitUntil false
                val frame = JSONObject(json)
                last = frame
                frame.getBoolean("ok")
            }
        } catch (failure: Throwable) {
            throw AssertionError("Vim expected $condition, last render state $last", failure)
        }
    }

    @Test fun accessibleCursorDownUsesTheSameVimKeyEncoder() = launch("terminal-vim") { scenario ->
        awaitFrame(scenario, "alt && cursorY === 0")
        awaitCommit(scenario)
        observeJoystick(scenario)
        val actions = button("Cursor joystick").fetchSemanticsNode()
            .config[androidx.compose.ui.semantics.SemanticsActions.CustomActions]
        compose.runOnIdle { assertTrue(actions.single { it.label == "Move down" }.action()) }
        awaitFrame(scenario, "alt && cursorY === 1 && window.joystickStats.downInputs === 1")
    }

    @Test fun joystickAndTypingUseGhostty() = launch("terminal-vim") { scenario ->
        awaitFrame(scenario, "alt && cursorY === 0")
        awaitCommit(scenario)
        observeJoystick(scenario)
        val cap = button("Cursor joystick").assertIsDisplayed().assertIsEnabled()
        val probe = cap.fetchSemanticsNode().config[TerminalJoystickProbe]
        cap.performTouchInput {
            // Cross the 8 dp dead zone inside the 28 dp cap across several motion
            // events. Release before the 400 ms repeat delay to send exactly one key.
            swipe(center, center + Offset(0f, height * .45f), 160)
        }
        compose.runOnIdle {
            if (probe.touches == 0 || probe.sentKeys != 1) {
                val metrics = JSONObject().put("touches", probe.touches).put("keysSent", probe.sentKeys)
                    .put("travelDp", probe.distanceDp.toInt())
                throw AssertionError("Short joystick flick, last render state $metrics")
            }
        }
        awaitFrame(scenario, "alt && cursorY === 1 && window.joystickStats.downInputs === 1")
        grid().performTouchInput { swipe(center, center - Offset(0f, height / 5f), 220) }
        awaitFrame(scenario, "alt && cursorY > 1")
        button("Keyboard").performClick()
        compose.assertTerminalLayout(scenario, keyboard = true)
        scenario.onActivity { activity ->
            val target = activity.window.decorView.descendants().filterIsInstance<TerminalInputView>().single()
            assertTrue(target.hasFocus())
            val ime = target.onCreateInputConnection(EditorInfo())
            assertTrue(ime.commitText("i", 1))
            assertTrue(ime.setComposingText("marked", 1))
            assertTrue(ime.commitText("confirmed", 1))
            assertTrue(ime.finishComposingText())
        }
        awaitFrame(scenario, "alt && lines().some(s=>s.includes('confirmed')) && !lines().some(s=>s.includes('marked'))")
    }
}

private data class TerminalWindow(val height: Int, val inset: Int, val visible: Boolean)

private fun ActivityScenario<MainActivity>.terminalWindow(): TerminalWindow? {
    var result: TerminalWindow? = null
    onActivity { activity ->
        val decor = activity.window.decorView
        val insets = ViewCompat.getRootWindowInsets(decor) ?: return@onActivity
        val ime = WindowInsetsCompat.Type.ime()
        result = TerminalWindow(decor.height, insets.getInsets(ime).bottom, insets.isVisible(ime))
    }
    return result
}

private data class TerminalLayout(val window: TerminalWindow, val grid: Rect, val keys: Rect, val field: Rect)

// Compose idleness does not imply that the system IME or its insets animation has settled.
// Sample both sides of the geometry read and wait for a stable endpoint before testing overlap.
@OptIn(ExperimentalTestApi::class)
internal fun ComposeTestRule.assertTerminalLayout(scenario: ActivityScenario<MainActivity>, keyboard: Boolean) {
    fun bounds(tag: String) = onNodeWithTag(tag).fetchSemanticsNode().boundsInWindow
    var last: TerminalLayout? = null
    var since = 0L
    try {
        awaitCommit(scenario)
        waitUntil(30_000) {
            val before = scenario.terminalWindow() ?: return@waitUntil false
            val layout = TerminalLayout(before, bounds("terminal-grid"), bounds("terminal-keybar"), bounds("terminal-message"))
            val ready = before.visible == keyboard && (before.inset > 0) == keyboard && before == scenario.terminalWindow()
            val now = SystemClock.elapsedRealtime()
            if (!ready || last != layout) since = now
            last = layout
            ready && now - since >= 350
        }
    } catch (failure: Throwable) {
        throw AssertionError("Terminal keyboard=$keyboard did not settle, last geometry $last", failure)
    }
    for (tag in listOf("terminal-grid", "terminal-keybar", "terminal-message")) onNodeWithTag(tag).assertIsDisplayed()
    val (window, grid, keys, field) = checkNotNull(last)
    assertTrue("Terminal dock clipped $last", grid.height > 0f && keys.height > 0f && field.height > 0f)
    assertTrue("Grid overlaps keys $last", grid.bottom <= keys.top + 1f)
    assertTrue("Keys overlap composer $last", keys.bottom <= field.top + 1f)
    assertTrue("Composer overlaps keyboard $last", field.bottom <= window.height - window.inset + 1)
}
