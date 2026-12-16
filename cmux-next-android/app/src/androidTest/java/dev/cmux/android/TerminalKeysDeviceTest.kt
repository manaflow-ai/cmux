package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo
import android.webkit.WebView
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.abs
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

    private fun assertLayout(scenario: ActivityScenario<MainActivity>) {
        val grid = grid().assertIsDisplayed().fetchSemanticsNode().boundsInWindow
        val keys = compose.onNode(row).assertIsDisplayed().fetchSemanticsNode().boundsInWindow
        val field = composer().assertIsDisplayed().fetchSemanticsNode().boundsInWindow
        assertTrue(grid.bottom <= keys.top + 1f)
        assertTrue(keys.bottom <= field.top + 1f)
        scenario.onActivity {
            val decor = it.window.decorView
            val ime = ViewCompat.getRootWindowInsets(decor)?.getInsets(WindowInsetsCompat.Type.ime())?.bottom ?: 0
            assertTrue(field.bottom <= decor.height - ime + 1)
        }
    }

    @Test fun keyRowStaysBetweenGridAndComposer() = launch { scenario ->
        assertLayout(scenario)
        composer().performClick().performTextInput("hold this draft")
        compose.waitForIdle()
        assertLayout(scenario)
        button("Keyboard").performClick()
        composer().assertTextContains("hold this draft")
        assertLayout(scenario)
    }

    @Test fun keyboardTogglePreservesField() = launch { scenario ->
        composer().performClick().performTextInput("preserved")
        repeat(4) {
            button("Keyboard").performClick()
            composer().assertTextContains("preserved")
            assertLayout(scenario)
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

    /** Only reads state from this test's in-app, isolated demo terminal. */
    private fun awaitFrame(scenario: ActivityScenario<MainActivity>, condition: String) {
        val result = AtomicReference(false)
        compose.waitUntil(15_000) {
            val frame = CountDownLatch(1)
            scenario.onActivity { activity ->
                val web = activity.window.decorView.descendants().filterIsInstance<WebView>().first { it.isShown }
                web.evaluateJavascript(condition) { encoded ->
                    result.set(encoded == "true")
                    frame.countDown()
                }
            }
            frame.await(1, TimeUnit.SECONDS) && result.get()
        }
    }

    @Test fun joystickAndTypingUseGhostty() = launch("terminal-vim") { scenario ->
        awaitFrame(scenario, "alt && cursorY === 0")
        button("Cursor joystick").performTouchInput {
            down(center)
            moveBy(Offset(0f, height.toFloat()))
            up()
        }
        awaitFrame(scenario, "alt && cursorY === 1")
        grid().performTouchInput { swipe(center, center - Offset(0f, height / 5f), 220) }
        awaitFrame(scenario, "alt && cursorY > 1")
        button("Keyboard").performClick()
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
