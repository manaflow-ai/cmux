package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.os.SystemClock
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Uses the real IME and Ghostty. Only the Mac side of the terminal is a fixture. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class TerminalSizeDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext

    @Test fun rustClaimDebounceKeepsTheOriginalDeadlineAndReleasesBackgroundImmediately() {
        val lease = TerminalViewportLease()
        fun update(now: Long, visible: Boolean = true, active: Boolean = true,
            covered: Boolean = false, obscured: Boolean = false) =
            lease.update(visible, active, covered, obscured, now)
        assertEquals(false, update(0, visible = false).claims)
        assertEquals(true, update(1).claims)
        val due = 1_000_000_002L
        assertEquals(due, update(2, covered = true).recheckAtNs)
        assertEquals(due, update(50, obscured = true).recheckAtNs)
        assertEquals(false, update(due, visible = false).claims)
        assertEquals(true, update(due + 1).claims)
        assertTrue(update(due + 2, visible = false).recheckAtNs != null)
        assertEquals(null, update(due + 3).recheckAtNs)
        assertEquals(false, update(due + 4, active = false).claims)
        assertEquals(true, update(due + 5).claims)
    }

    private fun launch(scene: String, theme: String, body: ActivityScenario<MainActivity>.() -> Unit) {
        check(BuildConfig.DEBUG && demoScene(true, scene) == scene)
        val demo = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val before = demo.all
        try {
            demo.edit().putString("terminalTheme", theme).putInt("terminalFontSize", 12)
                .putBoolean("fitToPhone", false).putBoolean("horizontalTabs", true).apply()
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                putExtra("screen", scene)
                putExtra("appearance", theme)
            }
            ActivityScenario.launch<MainActivity>(intent).use { it.body() }
        } finally {
            val restore = demo.edit()
            for (key in listOf("tab", "terminalTheme", "terminalFontSize", "fitToPhone", "horizontalTabs")) {
                when (val value = before[key]) {
                    is String -> restore.putString(key, value)
                    is Int -> restore.putInt(key, value)
                    is Boolean -> restore.putBoolean(key, value)
                    null -> restore.remove(key)
                }
            }
            restore.apply()
        }
    }

    @Test fun firstOpenRowsFillBothTerminalTabsAndBack() {
        for (theme in listOf("light", "dark")) launch("terminal-claude", theme) {
            fun verifyTab(name: String): Int {
                val frame = settled("terminal-claude", false)
                compose.onNodeWithTag("workspace.tabs.active").assertTextEquals(name)
                assertEquals(theme == "light", frame.getBoolean("light"))
                return frame.getInt("rows")
            }
            val original = verifyTab("zsh")
            compose.onNodeWithContentDescription("New tab").performClick()
            compose.onNodeWithText("New Terminal").performScrollTo().performClick()
            assertEquals(original, verifyTab("New Terminal"))
            compose.onNodeWithContentDescription("Previous tab, zsh").performClick()
            assertEquals(original, verifyTab("zsh"))
        }
    }

    @Test fun keyboardFitsTheFullscreenAppAndPreservesTheShellGrid() {
        for (theme in listOf("dark", "light")) {
            keyboardRounds("terminal-claude", theme)
            keyboardRounds("terminal", theme)
        }
    }

    @Test fun tuiResizesOncePerKeyboardToggle() {
        keyboardRounds("terminal-alt", "dark")
        for (theme in listOf("dark", "light")) {
            keyboardRounds("terminal-vim", theme)
            keyboardRounds("terminal-claude-stream", theme)
        }
    }

    private fun keyboardRounds(scene: String, theme: String) = launch(scene, theme) {
        val fullscreen = scene != "terminal"
        val first = settled(scene, false)
        val initialRows = first.getInt("rows")
        var changes = first.getInt("changes")
        repeat(5) {
            for (show in listOf(true, false)) {
                if (show) compose.onNodeWithTag("terminal-message").assertIsDisplayed().performClick()
                else onActivity { activity ->
                    ViewCompat.getWindowInsetsController(activity.window.decorView)?.hide(WindowInsetsCompat.Type.ime())
                }
                val frame = settled(scene, show, initialRows)
                if (fullscreen) changes++
                assertEquals("$scene $theme keyboard=$show $frame", changes, frame.getInt("changes"))
                assertEquals(first.getInt("cols"), frame.getInt("cols"))
                if (!fullscreen || !show) assertEquals(initialRows, frame.getInt("rows"))
            }
        }
    }

    // The local renderer part of terminal-size-steady-under-output. Host leases need a live Mac.
    @Test fun gridIsSteadyWhileOutputAdvances() = launch("terminal-streaming", "dark") {
        val first = settled("terminal-streaming", false)
        val next = settled("terminal-streaming", false, afterRow = first.getInt("output") + 100)
        assertEquals(first.getInt("cols"), next.getInt("cols"))
        assertEquals(first.getInt("rows"), next.getInt("rows"))
        assertEquals(first.getInt("changes"), next.getInt("changes"))
        assertTrue(next.getInt("history") > first.getInt("history"))
    }

    private fun ActivityScenario<MainActivity>.settled(
        scene: String, keyboard: Boolean, original: Int? = null, afterRow: Int = 0,
    ): JSONObject {
        var last: JSONObject? = null
        var stableSince = 0L
        try {
            compose.waitUntil(timeoutMillis = 30_000) {
                val frame = measure() ?: return@waitUntil false
                val previous = last
                last = frame
                val rows = frame.getInt("rows")
                val viewport = frame.getInt("viewport")
                val ready = frame.getBoolean("ime") == keyboard && frame.getBoolean("continuous") &&
                    (original == null || if (keyboard) viewport < original else viewport == original) &&
                    (if (keyboard && scene == "terminal") rows == original else rows == viewport) &&
                    when (scene) {
                        "terminal-streaming" -> frame.getInt("output") > afterRow
                        "terminal" -> frame.getBoolean("shell")
                        "terminal-alt" -> frame.getBoolean("htop")
                        "terminal-vim" -> frame.getBoolean("vim")
                        else -> frame.getBoolean("claude")
                    }
                if (!ready || previous == null || previous.getInt("height") != frame.getInt("height") ||
                    previous.getInt("changes") != frame.getInt("changes")
                ) stableSince = SystemClock.elapsedRealtime()
                ready && SystemClock.elapsedRealtime() - stableSince >= 350
            }
        } catch (failure: Throwable) {
            throw AssertionError("Terminal $scene keyboard=$keyboard last measurement $last", failure)
        }
        val frame = checkNotNull(last)
        if (frame.getBoolean("alt")) assertTrue(frame.toString(), frame.getBoolean("fills"))
        val grid = compose.onNodeWithTag("terminal-grid").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        val keys = compose.onNodeWithTag("terminal-keybar").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        assertTrue("Grid overlaps keys: $grid $keys", grid.bottom <= keys.top + 1f)
        return frame
    }

    private fun View.webView(): WebView? {
        if (!isShown) return null
        if (this is WebView) return this
        if (this is ViewGroup) for (i in 0 until childCount) getChildAt(i).webView()?.let { return it }
        return null
    }

    private fun ActivityScenario<MainActivity>.measure(): JSONObject? {
        val result = CompletableFuture<String?>()
        var ime = false
        onActivity { activity ->
            val decor = activity.window.decorView
            ime = ViewCompat.getRootWindowInsets(decor)?.isVisible(WindowInsetsCompat.Type.ime()) == true
            val web = decor.webView()
            if (web == null) result.complete(null)
            else web.evaluateJavascript(measureGrid) { result.complete(it) }
        }
        val json = result.get(5, TimeUnit.SECONDS)?.takeIf { it.startsWith("{") } ?: return null
        return JSONObject(json).put("ime", ime)
    }
}

// Read the actual Ghostty render state and the DOM it painted. Observe grid changes between
// samples too. The observer never resizes, renders, scrolls or injects any terminal input.
private val measureGrid = """
(() => {
  if (typeof g === "undefined" || !g || !t || !snapshot.length || !main.children.length) return null;
  const size = () => [g.ghostty_render_state_get_cols(t), g.ghostty_render_state_get_rows(t)];
  const [c,r] = size();
  if (!r || main.children.length !== r+historyRows) return null;
  if (!window.gridProbe) {
    const probe = window.gridProbe = {size: size().join(), changes: 0};
    new MutationObserver(() => {
      const next = size().join();
      if (next !== probe.size) { probe.size = next; probe.changes++; }
    }).observe(main, {childList:true});
  }
  const cells = Array.from({length:r}, (_,i) => main.children[historyRows+i]);
  const lines = cells.map(el => el.textContent.trimEnd());
  const boxes = cells.map(el => el.getBoundingClientRect());
  const top = boxes[0].top, bottom = boxes[r-1].bottom;
  const continuous = boxes.every((box,i) => Math.abs(box.height-rowHeight) < 0.5 &&
    Math.abs(box.top-top-i*rowHeight) < 0.5);
  const fills = top >= 0 && top <= 5 && bottom <= innerHeight && innerHeight-bottom < rowHeight+5;
  const body = lines.slice(4,r-3).map(line => Number((line.match(/(\d+)$/)||[])[1]));
  return {
    cols:c, rows:r, changes:window.gridProbe.changes, light, alt, height:innerHeight,
    viewport:Math.max(2,Math.floor((innerHeight-8)/rowHeight)), history:historyRows, continuous, fills,
    // Playback continues through git and cargo. The git command may have
    // scrolled into history by the final keyboard cycle.
    shell:!alt && Array.from(main.children).some(el => el.textContent.includes("git log --on")),
    output:Math.max(...lines.map(line => Number((line.match(/^#(\d{7}) /)||[])[1]||0))),
    vim:alt && lines[0].includes("# cmux-next") && lines[r-1].includes("README.md"),
    htop:alt && lines[0].includes("0[") && lines[r-1].startsWith("F1") &&
      (r <= 14 || lines[13].includes("PID USER")),
    claude:alt && r >= 8 && lines[1].includes("Claude Code (mock)") &&
      lines[r-3].startsWith("╭") && lines[r-2].startsWith("│ >") && lines[r-1].startsWith("╰") &&
      body.every((n,i) => n === body[0]+i)
  };
})()
""".trimIndent()
