package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test
import java.util.Base64

class TerminalControlsTest {
    @Test fun joystickHasDeadZoneDominantAxisAndBoundedAcceleration() {
        assertNull(terminalDirection(5f, 5f))
        assertEquals("right", terminalDirection(8f, 0f))
        assertEquals("up", terminalDirection(7f, -9f))
        assertEquals("down", terminalDirection(8f, 9f))
        assertEquals("left", terminalDirection(-18f, 18f))
        assertEquals(100L, terminalRepeatDelay(9f))
        assertEquals(100L, terminalRepeatDelay(24f))
        assertEquals(71L, terminalRepeatDelay(36f))
        assertEquals(56L, terminalRepeatDelay(150f))
    }

    @Test fun stickyTapConsumesOnlyArmedKeysAndLocksAtFourHundredMilliseconds() {
        val held = TerminalSticky().tap(terminalControl, 10).tap(terminalControl, 410)
        val pair = held.tap(terminalOption, 430)
        assertEquals(terminalControl or terminalOption, pair.flags)
        assertEquals(held, pair.consumed())
        assertEquals(0, held.tap(terminalControl, 600).flags)
        assertEquals(0, TerminalSticky().tap(terminalShift, 0).tap(terminalShift, 401).flags)
    }

    @Test fun committedTextArrivesExactlyOnceEvenWhenImeFinishesImmediatelyAfterCommit() {
        val sent = mutableListOf<TerminalStroke>()
        val ime = TerminalComposition { sent += it }
        ime.mark("ke")
        ime.mark("仮🙂")
        ime.erase(1, 0)
        assertEquals("仮", ime.marked)
        assertTrue(sent.isEmpty())
        ime.commit("仮名")
        ime.finish()
        ime.mark("中文")
        ime.finish()
        ime.commit("\n")
        ime.erase(2, 1)
        assertEquals(listOf(TerminalStroke(text = "仮名"), TerminalStroke(text = "中文"),
            TerminalStroke("enter"), TerminalStroke("backspace"), TerminalStroke("backspace"),
            TerminalStroke("delete")), sent)
        assertEquals("a\rb\rc", terminalTyped("a\r\nb\nc").text)
    }

    @Test fun commandArrowsEditTheLineWithoutInjectingLiteralGlyphs() {
        assertArrayEquals(byteArrayOf(21), TerminalStroke("backspace").using(terminalCommand).fallback())
        assertEquals("\u001b[3~", TerminalStroke("delete").using(terminalCommand).fallback().decodeToString())
        assertArrayEquals(byteArrayOf(127), TerminalStroke("backspace").using(terminalCommand or terminalShift).fallback())
        assertArrayEquals(byteArrayOf(1), TerminalStroke("left").using(terminalCommand).fallback())
        assertArrayEquals(byteArrayOf(5), TerminalStroke("right").using(terminalCommand).fallback())
        assertArrayEquals(byteArrayOf(27, 127), TerminalStroke("backspace").using(terminalOption).fallback())
        assertArrayEquals(byteArrayOf(3), terminalTyped("c").using(terminalControl).fallback())
        assertArrayEquals(byteArrayOf(27, 120), terminalTyped("x").using(terminalOption).fallback())
        assertEquals("A", terminalTyped("a").using(terminalShift).text)
        assertEquals("multi", terminalTyped("multi").using(terminalShift).text)
        assertEquals("\u001b[Z", TerminalStroke("tab", mods = terminalShift).fallback().decodeToString())
    }

    @Test fun shortcutRejectsInvalidSuffixWithoutSendingTheValidPrefix() {
        assertNull(terminalShortcut(""))
        assertNull(terminalShortcut("ctrl+a typo"))
        assertNull(terminalShortcut("ctrl+a invalid+b"))
        assertNull(terminalShortcut("f25"))
        assertNull(terminalShortcut("x ".repeat(17)))
        val steps = checkNotNull(terminalShortcut("ctrl+b C alt+left f5 f24 esc"))
        assertEquals(listOf(21, 22, 76, 125, 144, 120), steps.map { it.code })
        assertEquals(listOf(2, 1, 4, 0, 0, 0), steps.map { it.mods })
    }

    @Test fun textAndPasteCannotAddScriptOrMarkup() {
        val text = "')\n</script><p>字"
        val encoded = Base64.getEncoder().encodeToString(text.encodeToByteArray())
        assertEquals("input(decode('$encoded'))", TerminalStroke(text = text).asScript())
        assertEquals("terminalPaste('$encoded')", terminalPasteScript(text))
        assertEquals("terminalPress(22,2,99,'Yw==','Aw==')", terminalTyped("c").using(terminalControl).asScript())
    }

    @Test fun shiftedSymbolsKeepTheirPhysicalKeyAndControlCode() {
        val keys = checkNotNull(terminalShortcut("ctrl++ ctrl+@ ctrl+shift+c ? :"))
        assertEquals(listOf(16, 8, 22, 50, 49), keys.map { it.code })
        assertEquals(listOf("=", "2", "c", "?", ":"), keys.map { it.text })
        assertEquals(listOf(3, 3, 3, 1, 1), keys.map { it.mods })
        assertEquals("terminalPress(22,3,99,'Yw==','Aw==')", keys[2].asScript())
    }

    @Test fun agentLaunchersOnlyTypeACommandPrefix() {
        assertEquals(listOf("claude ", "codex ", "ollama run "), terminalLaunchers.values.toList())
        assertTrue(terminalLaunchers.values.none { it.any(Char::isISOControl) })
    }

    @Test fun defaultKeyRowMatchesIosIncludingAllItsControlChords() {
        val keys = settingsKeys(null)
        assertEquals(listOf("joystick", "select", "control", "option", "command", "shift", "paste"), keys.take(7))
        assertEquals(listOf("ctrl-c", "ctrl-d", "ctrl-l", "ctrl-z"), keys.filter { it.startsWith("ctrl-") })
        assertEquals(listOf("zoom-out", "zoom-in", "hide-toolbar"), keys.takeLast(3))
        assertEquals(26, terminalExtraKeyNames.keys.count { it.startsWith("ctrl-") })
        assertEquals(20, terminalExtraKeyNames.keys.count { it.startsWith("symbol-") })
        assertEquals(12, terminalExtraKeyNames.keys.count { it.matches(Regex("f[0-9]+")) })
    }
}
