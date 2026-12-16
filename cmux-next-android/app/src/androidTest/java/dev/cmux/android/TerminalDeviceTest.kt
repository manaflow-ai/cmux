package dev.cmux.android

import android.content.Intent
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.cmux_mobile_link_ffi.TerminalPrediction

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class TerminalDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext

    private fun launch(scene: String, block: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
        }
        ActivityScenario.launch<MainActivity>(intent).use { scenario ->
            ui.waitUntil(10_000) { ui.onAllNodesWithTag("terminal-grid").fetchSemanticsNodes().isNotEmpty() }
            block(scenario)
        }
    }

    private fun View.terminal(): WebView? {
        if (this is WebView) return this
        if (this is ViewGroup) for (i in 0 until childCount) getChildAt(i).terminal()?.let { return it }
        return null
    }

    private fun ActivityScenario<MainActivity>.evaluate(expression: String): String? {
        val done = CountDownLatch(1)
        var result: String? = null
        onActivity { activity ->
            val viewer = activity.window.decorView.terminal()
            if (viewer == null) done.countDown()
            else viewer.evaluateJavascript(expression) { result = it; done.countDown() }
        }
        check(done.await(5, TimeUnit.SECONDS)) { "No response from terminal renderer" }
        return result
    }

    private fun ActivityScenario<MainActivity>.await(expression: String) {
        ui.waitUntil(12_000) { evaluate(expression) == "true" }
    }

    @Test fun firstFrameAndComposerReachTheSameShell() = launch("terminal") { app ->
        app.await("lines().some(line=>line.includes('ls -la'))")
        ui.onNodeWithText("Connecting…").assertDoesNotExist()
        ui.onNodeWithTag("terminal-message").performTextInput("pwd")
        ui.onNodeWithTag("terminal-message").performImeAction()
        app.await("lines().some(line=>line.includes('/Users/demo/cmux-next'))")
    }

    @Test fun loadingCoverEndsAboveComposer() = launch("terminal-loading") {
        val field = ui.onNodeWithTag("terminal-message").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        val cover = ui.onNodeWithText("Connecting…").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        val grid = ui.onNodeWithTag("terminal-grid").fetchSemanticsNode().boundsInRoot
        assertTrue(cover.bottom <= grid.bottom && grid.bottom <= field.top)
    }

    // Inject replays into an idle shell so the paced welcome transcript cannot
    // write into a replacement frame between the test's JavaScript calls.
    @Test fun rendererParsesReplayAtItsDeclaredGrid() = launch("terminal-links") { app ->
        app.await("lines().some(line=>line.includes('ls -la'))")
        val replay = "\u001b[?1049h\u001b[2J\u001b[H\u001b[31m" + "x".repeat(58) + "\r\n中文"
        val encoded = java.util.Base64.getEncoder().encodeToString(replay.toByteArray())
        assertEquals("true", app.evaluate("write('$encoded',58,23,true,true)"))
        app.await("alt && cols===58 && lines().length===23 && lines()[0]==='x'.repeat(58) && lines()[1]==='中文'")
        assertEquals("true", app.evaluate("main.firstChild.firstChild.style.color !== main.lastChild.firstChild.style.color"))
    }

    @Test fun replacementsAtDifferentWidthsStartWithBlankCells() = launch("terminal-links") { app ->
        app.await("lines().some(line=>line.includes('ls -la'))")
        val url = "https://example.com/docs/this-url-wraps-onto-another-row-at-different-widths"
        for (width in listOf(20, 37, 44, 66)) {
            val payload = "replay-$width\r\n$url"
            val encoded = java.util.Base64.getEncoder().encodeToString(payload.toByteArray())
            assertEquals("true", app.evaluate("write('$encoded',$width,15,true,true)"))
            app.await("lines()[0]==='replay-$width' && lines().slice(1).join('')==='$url' && linkAt(2,2)==='$url'")
            app.evaluate("localResize($width+1,19)")
            app.await("lines().length===19 && lines().slice(-5).every(s=>s==='')")
        }
    }

    @Test fun softWrapsPaintEveryMatchSegmentAndHardNewlinesStopTheSearch() = launch("terminal-links") { app ->
        app.await("lines().some(line=>line.includes('ls -la'))")
        val encoded = java.util.Base64.getEncoder().encodeToString("alpha beta gamma delta\r\nzeta".toByteArray())
        assertEquals("true", app.evaluate("write('$encoded',8,5,true,true)"))
        app.await("lines()[0]==='alpha be' && searchRows()[1][1] && searchRows()[2][1] && !searchRows()[3][1]")
        app.evaluate("match(0,6,3,2)")
        app.await("""
            [0,1,2,3].map(i=>Array.from(main.children[i].children)
              .filter(n=>n.style.backgroundColor==="rgb(255, 224, 101)").map(n=>n.textContent).join(""))
              .join("|")==="be|ta gamma| de|"
        """.trimIndent())
        app.evaluate("match(-1,0,0)")
        app.await("mark===null && lines()[1]==='ta gamma'")
    }

    @Test fun scrollingWhileStreamingKeepsPaintedRowsAndCanReturnToTheTail() = launch("terminal-streaming") { app ->
        app.await("historyRows>60 && nearBottom()")
        ui.onNodeWithTag("terminal-grid").performTouchInput { swipeDown(durationMillis = 450) }
        ui.waitUntil(5_000) { ui.onAllNodesWithText("Jump to bottom").fetchSemanticsNodes().isNotEmpty() }
        val past = requireNotNull(app.evaluate("historyRows")).toInt()
        app.await("historyRows>$past && !follows && main.children.length===snapshot.length")
        ui.onNodeWithText("Jump to bottom").performClick()
        app.await("nearBottom() && follows && main.lastChild.getBoundingClientRect().bottom>=innerHeight-6")
        ui.onNodeWithText("Jump to bottom").assertDoesNotExist()
    }

    @Test fun selectionCanBeCancelledWithoutChangingTheBuffer() = launch("terminal-select") { app ->
        app.await("getSelection().toString().includes('ls -la')")
        ui.onNodeWithText("Done").performClick()
        app.await("getSelection().isCollapsed && lines().some(line=>line.includes('ls -la'))")
    }

    @Test fun findNavigatesPaintedTextAndClearsHighlight() = launch("terminal-find") { app ->
        app.await("!!mark && lines()[mark[0]].toLowerCase().includes('demo')")
        ui.onNodeWithContentDescription("Previous match").performClick()
        ui.onNodeWithContentDescription("Close find").performClick()
        app.await("mark===null")
    }

    @Test fun nativePredictionAndGridPolicyUseThePackagedRustLibrary() {
        val measured = TerminalGrid(58, 35)
        assertEquals(measured, measured.hostSize())
        val prediction = TerminalPrediction(true, true)
        try {
            prediction.seedAlternateScreen(false)
            var now = 0uL
            for (key in listOf("l", "s")) {
                prediction.sent(key.toByteArray(), now)
                now += 150_000uL
                prediction.output(key.toByteArray(), now)
                prediction.presentedFrame(now)
            }
            assertNull(prediction.layout(now, 2, 58))
            prediction.sent(" ".toByteArray(), now)
            prediction.sent("-".toByteArray(), now + 1_000uL)
            val layout = requireNotNull(prediction.layout(now + 1_000uL, 2, 58))
            assertEquals(6, prediction.status(now + 1_000uL).toInt())
            assertEquals(" -", layout.glyphs.map { it.character.toInt().toChar() }.joinToString(""))
        } finally {
            prediction.close()
        }
    }

    @Test fun predictionHoldsAnEraseUntilFrameOrExpiry() {
        for (present in listOf(true, false)) {
            val prediction = TerminalPrediction(true, true)
            try {
                prediction.seedAlternateScreen(false)
                var now = 0uL
                for (key in listOf("l", "s")) {
                    prediction.sent(key.toByteArray(), now)
                    now += 150_000uL
                    prediction.output(key.toByteArray(), now)
                    prediction.presentedFrame(now)
                }
                prediction.sent("s".toByteArray(), now)
                prediction.output("s".toByteArray(), now + 70_000uL)
                prediction.sent(byteArrayOf(0x7f), now + 71_000uL)
                now += 141_000uL
                prediction.output("\b\u001b[K".toByteArray(), now)
                assertTrue(prediction.holdsLayout())
                val expiry = requireNotNull(prediction.nextExpiryUs())
                assertTrue(expiry > now)
                if (present) prediction.presentedFrame(now) else prediction.tick(expiry + 1uL)
                assertFalse(prediction.holdsLayout())
            } finally {
                prediction.close()
            }
        }
    }
}
