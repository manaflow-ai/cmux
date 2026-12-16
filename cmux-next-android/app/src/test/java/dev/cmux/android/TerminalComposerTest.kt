package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class TerminalComposerTest {
    @Test fun bareReturnIsExactlyOneByteAndOnlyForAFullScreenProgram() {
        assertNull(terminalComposerInput("", emptyList(), alternate = false))
        assertNull(terminalComposerInput("\u001b", emptyList(), alternate = true))
        val enter = requireNotNull(terminalComposerInput("", emptyList(), alternate = true))
        assertArrayEquals(byteArrayOf(13), enter.data)
        assertFalse(enter.submit)
        assertFalse(enter.typeWithReturn)
    }

    @Test fun multilineDraftPastesAndSingleLineTuiCommandsAreTyped() {
        val multiline = requireNotNull(terminalComposerInput("first\nsecond", emptyList(), true))
        assertEquals("first\nsecond", multiline.data.decodeToString())
        assertTrue(multiline.submit)
        assertFalse(multiline.typeWithReturn)
        val command = requireNotNull(terminalComposerInput(":q", emptyList(), true))
        assertTrue(command.typeWithReturn)
        assertEquals(":q", command.data.decodeToString())
    }

    @Test fun attachmentPathsComeFirstAndFilesAloneDoNotSubmit() {
        assertEquals("'/tmp/a b' '/tmp/quote'\\''s.txt' message",
            terminalDraft("message", listOf("/tmp/a b", "/tmp/quote's.txt")))
        val files = requireNotNull(terminalComposerInput("", listOf("/tmp/one", "/tmp/two", "relative"), false))
        assertEquals("/tmp/one /tmp/two ", files.data.decodeToString())
        assertFalse(files.submit)
    }

    @Test fun controlBytesAreDroppedWithoutLosingNewlinesAndTabs() {
        assertEquals("abc\nd\t", terminalDraft("a\u0000b\u001bc\nd\t", emptyList()))
        assertEquals("", terminalDraft("\u0000\u0007", listOf("relative", "")))
    }
}
