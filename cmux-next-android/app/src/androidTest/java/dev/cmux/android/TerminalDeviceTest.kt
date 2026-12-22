package dev.cmux.android

import android.content.Intent
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.cmuxterm.mobile.ffi.TerminalDeviceKind
import com.cmuxterm.mobile.ffi.terminalDeviceKindFromWire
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
        try {
            ui.waitUntil(12_000) { evaluate(expression) == "true" }
        } catch (timeout: ComposeTimeoutException) {
            // Layout and selection lengths only. Never include the prompt or terminal text.
            val metrics = evaluate("""
                (() => ({
                    viewCols, viewRows, cols, rows, cursorX, cursorY, historyRows,
                    scrollX: Math.round(scrollX), scrollY: Math.round(scrollY), pageWidth, pageHeight,
                    rowHeight, maxPan: Math.round(geometry?.maxPan || 0), noteHidden: +gridNote.hidden,
                    innerWidth, innerHeight, phoneWidth, phoneHeight, viewportWidth: Math.round(visualViewport.width),
                    noteTop: Math.round(gridNote.getBoundingClientRect().top),
                    firstTop: Math.round(main.firstChild?.getBoundingClientRect().top || 0),
                    lastBottom: Math.round(main.lastChild?.getBoundingClientRect().bottom || 0),
                    firstLength: lines()[0]?.length || 0, selectedLength: terminalSelection.text().length,
                    hasOwner: +gridNote.textContent.endsWith("set by Studio")
                }))()
            """.trimIndent())
            throw AssertionError("Terminal layout, last render state $metrics", timeout)
        }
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

    @Test fun hostThemeRecolorsLiveRowsWithoutLosingTheGridOrSelection() = launch("terminal-links") { app ->
        app.await("lines().some(line=>line.includes('ls -la'))")
        app.onActivity { activity ->
            val terminal = checkNotNull(activity.window.decorView.terminal())
            assertFalse(terminal.isVerticalScrollBarEnabled)
            assertFalse(terminal.isHorizontalScrollBarEnabled)
        }
        val replay = "\u001b[31mindexed\u001b[0m plain"
        val encoded = java.util.Base64.getEncoder().encodeToString(replay.toByteArray())
        assertEquals("true", app.evaluate("write('$encoded',48,20,true,true)"))
        app.await("lines()[0]==='indexed plain'")
        val theme = checkNotNull(TerminalHostTheme.parse(listOf(
            "background=#101112", "foreground=#aabbcc", "palette=1=#ff0102",
        )))
        app.evaluate("terminalSelection.all(); applyHostTheme(${theme.json()})")
        app.await("""
            holdSelection && terminalSelection.text().includes("indexed plain") &&
            cols===48 && rows===20 &&
            getComputedStyle(main.firstChild.children[0]).color==="rgb(255, 1, 2)" &&
            getComputedStyle(main.firstChild.children[1]).color==="rgb(170, 187, 204)" &&
            getComputedStyle(main.firstChild.children[0]).backgroundColor==="rgb(16, 17, 18)"
        """.trimIndent())
        app.evaluate("applyHostTheme(null);releaseSelection()")
        app.await("lines()[0]==='indexed plain' && getComputedStyle(main.firstChild.children[0]).color==='rgb(204, 102, 102)'")
    }

    @Test fun hostPaletteRepaintsHistoryAndRespectsLiteralColorsAndContrast() = launch("terminal-links") { app ->
        app.await("lines().some(line=>line.includes('ls -la'))")
        val replay = "\u001b[?25l\u001b[1;31mA\u001b[1;38;2;18;52;86mB\u001b[0;38;5;196mC" +
            "\u001b[38;5;232mD\u001b[38;5;240mE\u001b[0m\r\nnext\r\nlast"
        val encoded = java.util.Base64.getEncoder().encodeToString(replay.toByteArray())
        assertEquals("true", app.evaluate("write('$encoded',40,2,true,true)"))
        app.await("historyRows===1 && lines()[0]==='ABCDE'")
        fun apply(vararg lines: String) {
            val theme = checkNotNull(TerminalHostTheme.parse(listOf(
                "background=#ffffff", "foreground=#000000", "palette-generate=true",
                "palette=1=#ee3456", "palette=9=#aabbcc", "palette=240=#eeeeee", "bold-color=bright",
            ) + lines))
            app.evaluate("applyHostTheme(" + theme.json() + ")")
        }
        fun color(index: Int) = app.evaluate("getComputedStyle(main.firstChild.children[$index]).color")?.trim('"')
        app.evaluate("terminalSelection.all();window.heldCell=main.firstChild.firstChild")
        apply()
        assertEquals("rgb(170, 187, 204)", color(0)) // Bold ANSI 1 takes bright 9.
        assertEquals("rgb(18, 52, 86)", color(1)) // Bold true color stays literal.
        assertEquals("rgb(238, 52, 86)", color(2)) // Generated red corner.
        assertEquals("rgb(14, 14, 14)", color(3)) // Dark to light, even on a light theme.
        assertEquals("rgb(238, 238, 238)", color(4)) // Explicit slot beats generation.
        apply("palette-harmonious=true")
        assertEquals("rgb(243, 243, 243)", color(3))
        apply("palette-harmonious=true", "minimum-contrast=3")
        assertEquals("rgb(0, 0, 0)", color(3))
        assertEquals("rgb(0, 0, 0)", color(4))
        assertEquals("rgb(18, 52, 86)", color(1))
        app.evaluate("applyHostTheme(null)")
        app.await("main.firstChild.firstChild===window.heldCell && holdSelection && terminalSelection.text().includes('ABCDE')")
        assertEquals("rgb(204, 102, 102)", color(0))
        assertEquals("rgb(8, 8, 8)", color(3))
        app.evaluate("releaseSelection();delete window.heldCell")
    }

    @Test fun hostGridPansWithoutReflowAndLeavesThePhoneClaimAlone() = launch("terminal-links") { app ->
        app.await("lines().some(line=>line.includes('ls -la'))")
        val phoneCols = checkNotNull(app.evaluate("viewCols")).toInt()
        val phoneRows = checkNotNull(app.evaluate("viewRows")).toInt()
        val wide = phoneCols + 48
        val short = maxOf(2, phoneRows / 2)
        val tall = phoneRows + 12
        val own = "viewCols===$phoneCols && viewRows===$phoneRows"
        fun write(text: String, grid: TerminalGrid? = null) {
            val event = TerminalEvent.Bytes(text.toByteArray(), reset = grid)
            assertEquals("true", app.evaluate(event.writeScript(0, event.data.size)))
        }
        app.evaluate("hostContext({claim:'${phoneCols}×$phoneRows',grid:'${wide}×$short',owner:'Studio'})")
        write("x".repeat(wide - 1), TerminalGrid(wide, short))
        app.await("""
            $own && lines()[0].length===$wide-1 && geometry.maxPan>0 &&
            gridNote.textContent==='${wide}×$short · set by Studio' && !gridNote.hidden &&
            gridNote.getBoundingClientRect().top>=main.lastChild.getBoundingClientRect().bottom &&
            Math.abs(main.firstChild.getBoundingClientRect().top-4)<1
        """.trimIndent())
        // Output alone must leave a reader's chosen column alone, even
        // immediately after explicit input revealed the opposite edge.
        app.evaluate("window.scrollTo(geometry.maxPan/2,0)")
        app.await("Math.abs(scrollX-geometry.maxPan/2)<2")
        write("\u001b[2;${wide}H")
        app.await("cursorY===1 && cursorX===cols-1")
        app.await("$own && Math.abs(scrollX-geometry.maxPan/2)<2")
        app.evaluate("revealForInput()")
        app.await("$own && Math.abs(scrollX-geometry.maxPan)<2")
        write("\u001b[3;1H")
        app.await("cursorY===2 && cursorX===0")
        app.await("$own && Math.abs(scrollX-geometry.maxPan)<2")
        app.evaluate("revealForInput()")
        app.await("$own && scrollX<1")

        // JS sees scrollTo before the native scroll range used by the tab
        // pager catches up. Start the drag once both agree on the left edge.
        ui.waitUntil(5_000) {
            var ready = false
            app.onActivity { activity ->
                val web = checkNotNull(activity.window.decorView.terminal())
                ready = web.scrollX == 0 && web.canScrollHorizontally(1)
            }
            ready
        }
        awaitCommit(app)
        // Start on a painted row, above the letterbox. Compose can go idle
        // before WebView's native fling ends. Observe the settled pan itself
        // instead of writing a new offset over an in-flight gesture.
        ui.onNodeWithTag("terminal-grid").performTouchInput {
            val start = Offset(center.x, height * .24f)
            val delta = Offset(width * .22f, 0f)
            down(start)
            for (step in 1..10) moveTo(start - delta * (step / 10f), delayMillis = 20)
            advanceEventTime(180)
            up()
        }
        var pan = 0.0
        var stableAt = SystemClock.uptimeMillis()
        ui.waitUntil(8_000) {
            val x = app.evaluate("scrollX")?.toDoubleOrNull() ?: return@waitUntil false
            if (x != pan) stableAt = SystemClock.uptimeMillis()
            pan = x
            x > 0 && SystemClock.uptimeMillis() - stableAt >= 180
        }
        write("\u001b[4;1H")
        app.await("$own && cursorY===3 && cursorX===0 && !holdSelection && Math.abs(scrollX-$pan)<2")
        write("\u001b[?1049h\u001b[${tall};1H", TerminalGrid(wide, tall))
        app.await("""
            $own && alt && rowShift===12 && Math.abs(scrollY-12*rowHeight)<2 &&
            main.lastChild.getBoundingClientRect().bottom<=pageHeight &&
            gridNote.textContent==='${wide}×$tall' && gridNote.className==='corner'
        """.trimIndent())
        write("\u001b[5;1H")
        app.await("rowShift===4 && Math.abs(scrollY-4*rowHeight)<2")
        write("own", TerminalGrid(phoneCols, phoneRows))
        app.await("$own && !alt && gridNote.hidden && scrollX<1 && lines()[0]==='own'")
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
        // Use an explicit selection color to check painted runs independently
        // of the current Mac theme or Ghostty's default search highlight.
        val theme = checkNotNull(TerminalHostTheme.parse(listOf(
            "background=#101112", "foreground=#ffffff", "search-selected-background=#ffe065",
        )))
        app.evaluate("applyHostTheme(" + theme.json() + ")")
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
        app.await("holdSelection && ['Checking','Compiling','Finished'].includes(getSelection().toString())")
        ui.waitUntilAtLeastOneExists(hasTestTag("terminal-selection"), 5_000)
        ui.onNodeWithTag("terminal-message").assertTextEquals("ls -la")
        ui.onNodeWithTag("terminal-send").assertIsEnabled()
        val before = app.evaluate("JSON.stringify(lines())")
        ui.onNodeWithText("Select All").performClick()
        app.await("terminalSelection.text().includes('ls -la') && terminalSelection.text().includes('Finished')")
        ui.onNodeWithTag("terminal-grid").performTouchInput { click(center) }
        app.await("getSelection().isCollapsed && !holdSelection")
        ui.onNodeWithTag("terminal-message").assertTextEquals("ls -la")
        assertEquals(before, app.evaluate("JSON.stringify(lines())"))
    }

    @Test fun longPressSelectsAWordAndTheHandleExtendsIt() = launch("terminal-links") { app ->
        app.await("lines().some(line=>line.includes('ls -la'))")
        val text = "alpha beta gamma"
        val encoded = java.util.Base64.getEncoder().encodeToString(("\r\n".repeat(10) + text).toByteArray())
        assertEquals("true", app.evaluate("write('$encoded',cols,rows,true,true)"))
        app.await("lines().includes('$text')")
        fun point(expression: String): Offset {
            val values = org.json.JSONArray(checkNotNull(app.evaluate(expression)))
            return Offset(values.getDouble(0).toFloat(), values.getDouble(1).toFloat())
        }
        val at = point("""(() => {
            const r=document.createRange();
            const row=main.children[lines().indexOf('$text')];
            row.scrollIntoView({block:"center"});
            r.setStart(row.firstChild.firstChild,6);
            r.setEnd(row.firstChild.firstChild,10);
            const b=r.getBoundingClientRect();
            return [(b.left+b.width/2)/innerWidth,(b.top+b.height/2)/innerHeight];
        })()""")
        val grid = ui.onNodeWithTag("terminal-grid")
        // Compose batches a longClick into one dispatch. Keep the pointer down
        // until the WebView's own long-press timer has selected the word.
        val selected = "holdSelection && terminalSelection.text()==='beta'"
        grid.performTouchInput { down(Offset(width * at.x, height * at.y)) }
        try {
            app.await(selected)
        } finally {
            grid.performTouchInput { up() }
        }
        app.await(selected)
        ui.waitUntilAtLeastOneExists(hasTestTag("terminal-selection"), 5_000)
        val knob = point("""(() => {
            const b=document.getElementById("selection-end").getBoundingClientRect();
            return [(b.left+b.width/2)/innerWidth,(b.bottom-7)/innerHeight];
        })()""")
        val end = point("""(() => {
            const row=main.children[lines().indexOf('$text')];
            const last=document.createRange();
            last.setStart(row.firstChild.firstChild,15);
            last.setEnd(row.firstChild.firstChild,16);
            const b=last.getBoundingClientRect();
            return [(b.left+b.width/2)/innerWidth,(b.top+b.height/2)/innerHeight];
        })()""")
        // Send the entire drag including release. A single synthetic move can
        // be coalesced into the final motion event by Android's WebView.
        grid.performTouchInput {
            swipe(Offset(width * knob.x, height * knob.y), Offset(width * end.x, height * end.y), 320)
        }
        val extended = "terminalSelection.text().trimEnd()==='beta gamma'"
        app.await(extended)
        val start = point("""(() => {
            const b=document.getElementById("selection-start").getBoundingClientRect();
            return [(b.left+b.width/2)/innerWidth,(b.top+6)/innerHeight];
        })()""")
        grid.performTouchInput {
            swipe(Offset(width * start.x, height * start.y), Offset(0f, height * end.y), 320)
        }
        app.await("terminalSelection.text().trimEnd()==='alpha beta gamma'")
    }

    @Test fun copyModeCanMoveAndExitWithoutWritingToTheShell() = launch("terminal-links") { app ->
        app.await("lines().some(line=>line.includes('ls -la'))")
        val before = app.evaluate("JSON.stringify(lines())")
        ui.onNodeWithContentDescription("Select text").performScrollTo().performClick()
        ui.waitUntilAtLeastOneExists(hasTestTag("terminal.copyMode"), 5_000)
        app.await("holdSelection && terminalSelection.text().includes('❯')")
        app.evaluate("terminalSelection.move('g');terminalSelection.move('v')")
        app.await("terminalSelection.text().startsWith('Last login')")
        ui.onNodeWithText("Done").performClick()
        app.await("!holdSelection && getSelection().isCollapsed")
        assertEquals(before, app.evaluate("JSON.stringify(lines())"))
    }

    @Test fun findNavigatesPaintedTextAndClearsHighlight() = launch("terminal-find") { app ->
        app.await("!!mark && lines()[mark[0]].toLowerCase().includes('demo')")
        ui.onNodeWithContentDescription("Previous match").performClick()
        ui.onNodeWithContentDescription("Close find").performClick()
        app.await("mark===null")
    }

    @Test fun macClearPreservesTheDraftAndDropsErasedRowsWhenHistoryRefillsInOneFrame() = launch("terminal-links") { app ->
        app.await("lines().some(line=>line.includes('ls -la'))")
        fun send(text: String, reset: Boolean = false) {
            val event = TerminalEvent.Bytes(text.toByteArray(), reset = if (reset) TerminalGrid(24, 3) else null)
            assertEquals("true", app.evaluate(event.writeScript(0, event.data.size)))
        }
        val prior = "old one\r\nold two\r\nold three\r\nold four\r\n> keep"
        fun replay() {
            send(prior, reset = true)
            app.await("historyRows===2 && cursorY===2 && cursorX===6 && lines()[0]==='old one'")
        }
        // ghostty-vt clear_history_preserving_prompt with a default scrolling region.
        val erase = "\u001b[3;1H\u001bD\u001bD\u001b[3J\u001b[1;7H"
        replay()
        send(erase)
        app.await("historyRows===0 && lines().join('|')==='> keep||' && cursorY===0 && cursorX===6")
        replay()
        send("\u001b[3J")
        app.await("historyRows===0 && lines().join('|')==='old three|old four|> keep' && cursorY===2 && cursorX===6")
        replay()
        val refill = TerminalEvent.Bytes((erase + "\r\nnew one\r\nnew two\r\nnew three\r\nnew four").toByteArray())
        val at = erase.indexOf('J')
        assertEquals("true", app.evaluate(refill.writeScript(0, at) + " && " + refill.writeScript(at, refill.data.size)))
        app.await("historyRows===2 && lines().join('|')==='> keep|new one|new two|new three|new four'")
    }

    @Test fun hybridResizeClearsReflowedHistoryButRestoresTheCurrentScreenAndInputModes() = launch("terminal-links") { app ->
        app.await("lines().some(line=>line.includes('ls -la'))")
        fun send(event: TerminalEvent.Bytes) {
            assertEquals("true", app.evaluate(event.writeScript(0, event.data.size)))
        }
        val old = (0..10).joinToString("\r\n") { "old line $it" }
        val active = "\u001b[?1h\u001b[?1006h\u001b[?2004h"
        val key = "\u001b[?25l\u001b[0m\u001b[H\u001b[2Jnew"
        val original = TerminalGrid(24, 4)
        val resized = TerminalGrid(26, 3)
        send(TerminalEvent.Bytes((old + active).toByteArray(), reset = original))
        app.await("historyRows > 0 && lines().some(s => s.includes('old line'))")
        send(TerminalEvent.Bytes(key.toByteArray(), resize = resized))
        val restored = "[1,1006,2004].every(m => g.ghostty_terminal_get_mode(t,m,0))"
        app.await("!alt && !historyRows && lines().length === 3 && lines()[0] === 'new' && $restored")
        send(TerminalEvent.Bytes("\u001b[?1049h\u001b[Hother".toByteArray()))
        app.await("alt && lines()[0] === 'other'")
        send(TerminalEvent.Bytes(key.toByteArray(), resize = original))
        app.await("alt && lines().length === 4 && lines()[0] === 'new' && $restored")
        send(TerminalEvent.Bytes("\u001b[?2004l\u001b[?1l\u001b[?1006l\u001b[?1049l".toByteArray()))
        send(TerminalEvent.Bytes(key.toByteArray(), resize = resized))
        app.await("!alt && lines()[0] === 'new' && [1,1006,2004].every(m => !g.ghostty_terminal_get_mode(t,m,0))")
    }

    @Test fun packagedRustRecognizesAndroidAndPreservesUnknownKinds() {
        assertEquals(TerminalDeviceKind.ANDROID, terminalDeviceKindFromWire("android"))
        assertEquals(TerminalDeviceKind.IPHONE, terminalDeviceKindFromWire("iphone"))
        assertEquals(TerminalDeviceKind.UNKNOWN, terminalDeviceKindFromWire("future-device"))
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
