package dev.cmux.android

import android.content.Context
import android.content.Intent
import android.os.SystemClock
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Composer coverage uses isolated demo scenes and never contacts a Mac. */
@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class TerminalComposerDeviceTest {
    @get:Rule val compose = createEmptyComposeRule()

    private fun launch(scene: String, appearance: String = "dark", verify: (ActivityScenario<MainActivity>) -> Unit) {
        check(BuildConfig.DEBUG)
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val oldTab = prefs.getString("tab", null)
        val oldTheme = prefs.getString("terminalTheme", null)
        try {
            prefs.edit().putString("terminalTheme", appearance).apply()
            val intent = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                putExtra("screen", scene)
                putExtra("appearance", appearance)
            }
            ActivityScenario.launch<MainActivity>(intent).use {
                awaitTag("terminal-composer")
                compose.waitUntil(20_000) {
                    compose.onAllNodes(hasContentDescription("Keyboard") and isEnabled() and
                        hasAnyAncestor(hasTestTag("terminal-keybar"))).fetchSemanticsNodes().isNotEmpty()
                }
                verify(it)
            }
        } finally { prefs.edit().putString("tab", oldTab).putString("terminalTheme", oldTheme).apply() }
    }

    private fun node(tag: String) = compose.onNodeWithTag(tag)
    private fun awaitTag(tag: String) {
        compose.waitUntil(10_000) { compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty() }
    }

    @Test fun terminalComposerAlwaysHasMessageAndControls() = launch("terminal") {
        node("terminal-message").assertIsDisplayed()
        node("terminal-attach").assertIsDisplayed()
        node("terminal-send").assertIsDisplayed()
        assertTrue(node("terminal-message").fetchSemanticsNode().boundsInRoot.height >= 36f)
    }

    @Test fun terminalComposerGrowsWithoutClippingSend() = launch("terminal") {
        val before = node("terminal-composer").fetchSemanticsNode().boundsInRoot.height
        node("terminal-message").performTextInput((1..10).joinToString("\n") { "line $it" })
        compose.waitForIdle()
        val after = node("terminal-composer").fetchSemanticsNode().boundsInRoot.height
        assertTrue("multiline composer grows", after > before)
        val send = node("terminal-send").fetchSemanticsNode().boundsInRoot
        assertTrue("send remains visible", send.height >= 24f && send.right > send.left)
    }

    /** composer-no-scroll-indicator: terminal's bounded BasicTextField does
     * not expose a vertical scrollbar after overflowing its max height. */
    @Test fun terminalComposerLongDraftHasNoScrollIndicatorSemantics() = launch("terminal") {
        node("terminal-message").performTextReplacement((1..20).joinToString("\n") { "line $it" })
        compose.waitForIdle()
        val semantics = node("terminal-message").fetchSemanticsNode().config
        assertTrue("terminal composer is not a scrolling container", !semantics.contains(androidx.compose.ui.semantics.SemanticsProperties.VerticalScrollAxisRange))
    }

    /** TE-04 composer-menus-stable. */
    @Test fun terminalComposerMenuExposesFilesAndPhotos() = launch("terminal") {
        node("terminal-attach").performClick()
        compose.onNodeWithText("Choose files").assertIsDisplayed()
        compose.onNodeWithText("Photos and videos").assertIsDisplayed()
        compose.onNodeWithText("Files and Links").assertIsDisplayed()
        compose.onNodeWithText("Dictate").assertIsDisplayed()
    }

    @Test fun emptySendMeansReturnOnlyInAFullScreenProgram() {
        for (theme in listOf("light", "dark")) {
            launch("terminal", theme) {
                node("terminal-send").assertIsNotEnabled().assertContentDescriptionEquals("Send")
                node("terminal-message").performTextInput("pwd")
                node("terminal-send").assertIsEnabled().assertContentDescriptionEquals("Send")
            }
            launch("terminal-vim", theme) {
                compose.waitUntil(10_000) {
                    compose.onAllNodes(hasTestTag("terminal-send") and hasContentDescription("Return") and isEnabled())
                        .fetchSemanticsNodes().isNotEmpty()
                }
                node("terminal-send").performClick()
                node("terminal-message").performTextInput(":q")
                node("terminal-send").assertIsEnabled().assertContentDescriptionEquals("Send").performClick()
                compose.waitUntil(10_000) {
                    compose.onAllNodes(hasTestTag("terminal-send") and hasContentDescription("Send") and isNotEnabled())
                        .fetchSemanticsNodes().isNotEmpty()
                }
            }
        }
    }

    private fun fieldColors(scenario: ActivityScenario<MainActivity>): List<Color> {
        compose.waitForIdle()
        // Window insets can still move the entire dock after Compose goes
        // idle. Sample one committed frame at the field's settled position.
        val field = node("terminal-field").assertIsDisplayed()
        var last = field.fetchSemanticsNode().boundsInWindow
        var stableAt = SystemClock.uptimeMillis()
        compose.waitUntil(5_000) {
            val bounds = field.fetchSemanticsNode().boundsInWindow
            if (bounds != last) stableAt = SystemClock.uptimeMillis()
            last = bounds
            SystemClock.uptimeMillis() - stableAt >= 100
        }
        awaitCommit(scenario)
        val bitmap = field.captureToImage().toPixelMap()
        // Sample the center of the 1 dp rim. Pixel zero at the clipping
        // boundary can be the backdrop on a fractional-density display.
        val rim = with(compose.density) { 0.5.dp.toPx().toInt() }
        return listOf(bitmap[bitmap.width / 2, rim], bitmap[rim, bitmap.height / 2],
            bitmap[bitmap.width / 2, bitmap.height / 2])
    }

    private fun sameColors(reference: List<Color>, measured: List<Color>) {
        reference.zip(measured).forEach { (expected, actual) ->
            assertEquals(expected.red, actual.red, .025f)
            assertEquals(expected.green, actual.green, .025f)
            assertEquals(expected.blue, actual.blue, .025f)
        }
    }

    private fun assertFieldHeights(scenario: ActivityScenario<MainActivity>, theme: String, lines: List<Int>, colored: Boolean) {
        val message = node("terminal-message")
        message.performTextReplacement("i")
        val first = fieldColors(scenario)
        val palette = terminalPalette(theme)
        val rim = palette.foreground.copy(alpha = .13f).compositeOver(palette.surface)
        val expected = listOf(rim, rim, palette.surface)
        sameColors(expected, first)
        if (colored) {
            assertTrue("Colored backing lost its tint", first.last().blue > first.last().red)
            val attach = node("terminal-attach").captureToImage().toPixelMap()
            sameColors(listOf(attach[attach.width / 6, attach.height / 2]), listOf(first.last()))
        }
        var initial = 0f
        for (count in lines) {
            message.performTextReplacement(List(count) { "i" }.joinToString("\n"))
            compose.waitForIdle()
            val bounds = node("terminal-field").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
            if (count == 1) initial = bounds.height
            if (count >= 3) assertTrue("Field did not grow", bounds.height > initial)
            assertTrue(node("terminal-send").assertIsDisplayed().fetchSemanticsNode().boundsInRoot.bottom <= bounds.bottom + 1f)
            val measured = fieldColors(scenario)
            sameColors(expected, measured)
            sameColors(first, measured)
        }
    }

    @Test fun rimAndFillStaySteadyAsTheFieldGrows() {
        for (theme in listOf("light", "dark")) launch("terminal", theme) {
            assertFieldHeights(it, theme, (1..16).toList(), colored = false)
        }
    }

    @Test fun coloredDarkThemesKeepTheirTintAtOneThreeNineAndSixteenLines() {
        for (theme in listOf("catppuccin-frappe", "tomorrow-night-blue", "selenized-dark")) {
            launch("terminal-theme-$theme", "dark") { assertFieldHeights(it, theme, listOf(1, 3, 9, 16), colored = true) }
        }
    }
}
