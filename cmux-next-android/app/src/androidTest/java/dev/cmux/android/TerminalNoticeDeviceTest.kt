package dev.cmux.android

import android.content.Context
import android.content.Intent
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

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class TerminalNoticeDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()

    private fun launch(scene: String, theme: String, check: () -> Unit) {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val prefs = context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE)
        val old = prefs.all
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", scene)
            putExtra("appearance", theme)
        }
        try {
            prefs.edit().putString("terminalTheme", theme).putString("keyBar", defaultSettingsKeys).putBoolean("horizontalTabs", true).putString("devswitch.tabs.pageMenu", "full").apply()
            ActivityScenario.launch<MainActivity>(intent).use { check() }
        } finally {
            val editor = prefs.edit()
            for (key in listOf("tab", "devswitch.tabs.pageMenu", "horizontalTabs", "terminalTheme", "keyBar")) {
                when (val value = old[key]) {
                    is String -> editor.putString(key, value)
                    is Boolean -> editor.putBoolean(key, value)
                    null -> editor.remove(key)
                }
            }
            editor.apply()
        }
    }

    private fun waitFor(item: SemanticsMatcher) {
        ui.waitUntil(15_000) { ui.onAllNodes(item).fetchSemanticsNodes().isNotEmpty() }
        ui.waitForIdle()
    }

    private fun bounds(tag: String) = ui.onNodeWithTag(tag).assertIsDisplayed().fetchSemanticsNode().boundsInRoot

    @Test fun connectionNoticeAndRetryKeepTheDockInPlace() {
        for (theme in listOf("light", "dark")) launch("terminal-error", theme) {
            waitFor(hasText("Can’t reach this terminal."))
            val grid = bounds("terminal-grid")
            val retry = bounds("terminal-connection")
            val bar = bounds("terminal-keybar")
            val field = bounds("terminal-message")
            assertTrue(retry.top >= grid.top && retry.bottom < grid.center.y)
            assertTrue(grid.bottom <= bar.top + 1f && bar.bottom <= field.top + 1f)
            ui.onNodeWithText("Retry").performClick()
            waitFor(hasContentDescription("Keyboard") and isEnabled() and hasAnyAncestor(hasTestTag("terminal-keybar")))
            ui.onNodeWithText("Can’t reach this terminal.").assertDoesNotExist()
            assertEquals(bar, bounds("terminal-keybar"))
            assertEquals(field, bounds("terminal-message"))
        }
    }

    @Test fun reconnectKeepsTheUnsentDraft() = launch("terminal-disconnected", "dark") {
        waitFor(hasText("This Mac is offline."))
        ui.onNodeWithTag("terminal-message").performTextInput("unfinished")
        ui.onNodeWithText("Retry").performClick()
        waitFor(hasContentDescription("Keyboard") and isEnabled() and hasAnyAncestor(hasTestTag("terminal-keybar")))
        ui.onNodeWithTag("terminal-message").assertTextContains("unfinished")
    }

    @Test fun clearStaysDisabledInTheDrawerAndPaletteWhileDetached() = launch("terminal-disconnected", "dark") {
        waitFor(hasText("This Mac is offline."))
        ui.onNodeWithTag("workspace.tabs.active").performClick()
        waitFor(hasText("Command Palette…"))
        val clear = hasText("Clear") and !hasAnyAncestor(hasTestTag("terminal-keybar"))
        ui.onNode(clear).performScrollTo().assertIsDisplayed().assertIsNotEnabled()
        ui.onNodeWithText("Command Palette…").performScrollTo().performClick()
        ui.onNodeWithText("Search actions").performTextInput("clear")
        ui.onNode(clear).assertIsDisplayed().assertIsNotEnabled()
    }

    @Test fun demoPageClearKeepsTheUnsentComposerDraft() = launch("terminal-links", "light") {
        waitFor(hasContentDescription("Keyboard") and isEnabled() and hasAnyAncestor(hasTestTag("terminal-keybar")))
        ui.onNodeWithTag("terminal-message").performTextInput("unfinished")
        ui.onNodeWithTag("workspace.tabs.active").performClick()
        waitFor(hasText("Command Palette…"))
        val clear = hasText("Clear") and !hasAnyAncestor(hasTestTag("terminal-keybar"))
        ui.onNode(clear).performScrollTo().assertIsEnabled().performClick()
        waitFor(hasTestTag("workspace.tabs.active"))
        ui.onNodeWithTag("terminal-message").assertTextContains("unfinished")
    }

    @Test fun takeoverWaitsForRetryOrTypingAndKeepsTheDraft() {
        for (theme in listOf("dark", "light")) {
            launch("terminal-taken-over", theme) {
                waitFor(hasText("Taken over by MacBook Pro"))
                assertTrue(bounds("terminal-connection").bottom < bounds("terminal-grid").center.y)
                ui.onNodeWithTag("terminal-message").performTextInput("unfinished")
                waitFor(hasContentDescription("Keyboard") and isEnabled() and hasAnyAncestor(hasTestTag("terminal-keybar")))
                ui.onNodeWithTag("terminal-message").assertTextContains("unfinished")
                ui.onNodeWithText("Taken over by MacBook Pro").assertDoesNotExist()
            }
            launch("terminal-superseded", theme) {
                waitFor(hasText("Opened in another view"))
                ui.onNodeWithText("Retry").performClick()
                waitFor(hasContentDescription("Keyboard") and isEnabled() and hasAnyAncestor(hasTestTag("terminal-keybar")))
                ui.onNodeWithText("Opened in another view").assertDoesNotExist()
            }
        }
    }

    private fun chipsClearBar(tag: String) {
        val chip = ui.onNodeWithTag(tag).assertIsDisplayed().assertHeightIsAtLeast(44.dp)
            .fetchSemanticsNode().boundsInRoot
        assertTrue("Filter chip must remain below the sheet toolbar", chip.top >= 0f)
    }

    private fun expand() {
        val half = bounds("terminal-files-handle")
        ui.onNodeWithContentDescription("Expand Files and Links").performClick()
        waitFor(hasContentDescription("Collapse Files and Links"))
        assertTrue(bounds("terminal-files-handle").top < half.top)
    }

    @Test fun filesAndLinksChipsClearTheBarAtBothSheetHeights() {
        for (theme in listOf("light", "dark")) {
            launch("terminal-files-empty", theme) {
                waitFor(hasText("All 0"))
                chipsClearBar("artifacts.filter.All")
                expand()
                chipsClearBar("artifacts.filter.All")
                ui.onNodeWithText("Nothing referenced").assertIsDisplayed()
            }
            launch("terminal-links", theme) {
                waitFor(hasContentDescription("Keyboard") and isEnabled() and hasAnyAncestor(hasTestTag("terminal-keybar")))
                ui.onNodeWithTag("workspace.tabs.active").performClick()
                waitFor(hasText("Files and Links"))
                ui.onNodeWithText("Files and Links").performScrollTo().performClick()
                waitFor(hasTestTag("terminal-files-handle"))
                ui.onNodeWithTag("artifacts.layout").assertDoesNotExist()
                ui.onNodeWithContentDescription("Choose files").assertDoesNotExist()
                chipsClearBar("artifacts.filter.All")
                expand()
                ui.onNodeWithTag("artifacts.list").performTouchInput { swipeUp() }
                chipsClearBar("artifacts.filter.All")
                ui.onNodeWithTag("artifacts.filter.Code").performScrollTo().performClick().assertIsSelected()
                chipsClearBar("artifacts.filter.Code")
                ui.onNodeWithTag("terminal-files-handle").performClick()
                waitFor(hasContentDescription("Expand Files and Links"))
                chipsClearBar("artifacts.filter.Code")
            }
        }
    }

    @Test fun pasteGlyphMatchesTheShiftAndTabKeysInLightAndDark() {
        for (theme in listOf("light", "dark")) launch("terminal", theme) {
            fun key(label: String) = hasContentDescription(label) and hasAnyAncestor(hasTestTag("terminal-keybar"))
            waitFor(key("Paste") and isEnabled())
            ui.onNode(key("Tab")).performScrollTo()
            val caps = listOf("Shift", "Paste", "Tab").map { label ->
                ui.onNode(key(label)).assertIsDisplayed().fetchSemanticsNode().boundsInRoot
            }
            val (shift, paste, tab) = caps
            assertEquals(shift.width, paste.width, 1f)
            assertEquals(shift.height, paste.height, 1f)
            assertEquals(shift.center.y, paste.center.y, 1f)
            assertEquals(tab.center.y, paste.center.y, 1f)
            assertTrue(shift.right < paste.left && paste.right < tab.left)
            assertEquals(paste.left - shift.right, tab.left - paste.right, 1f)
            fun tones(label: String): List<Float> {
                val image = ui.onNode(key(label)).captureToImage().toPixelMap()
                return buildList<Float> {
                    for (x in image.width / 6 until image.width * 5 / 6) {
                        for (y in image.height / 6 until image.height * 5 / 6) {
                            val pixel = image[x, y]
                            add(pixel.red * .2126f + pixel.green * .7152f + pixel.blue * .0722f)
                        }
                    }
                }.sorted()
            }
            val background = listOf("Shift", "Paste").map { label ->
                val pixels = tones(label)
                assertTrue("$theme $label has insufficient contrast", pixels.last() - pixels.first() > .16f)
                pixels[pixels.size / 2]
            }
            assertEquals(background.first(), background.last(), .09f)
        }
    }
}
