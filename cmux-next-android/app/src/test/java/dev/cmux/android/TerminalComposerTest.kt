package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Pure composer contract tests. UI flow coverage lives in TerminalDeviceTest. */
class TerminalComposerTest {
    /** TE-04 terminal-composer-empty-return: text sanitising never manufactures input. */
    @Test fun terminalComposerEmptyDraftIsEmpty() {
        assertEquals("", terminalDraft("", emptyList()))
        assertEquals("", terminalDraft("\u0000\u0007", listOf("relative", "")))
    }

    /** TE-04 terminal-composer-bar: multiline content is retained for acknowledged paste. */
    @Test fun terminalComposerRetainsMultilineDraft() {
        assertEquals("first\nsecond", terminalDraft("first\nsecond", emptyList()))
        assertEquals("hello\tworld", terminalDraft("hello\tworld", emptyList()))
    }

    /** TE-04 files-links-chips-below-bar: paths are shell-quoted and isolated. */
    @Test fun terminalComposerQuotesAttachmentPaths() {
        assertEquals("message '/tmp/a b' '/tmp/quote'\\''s.txt'", terminalDraft("message", listOf("/tmp/a b", "/tmp/quote's.txt")))
        assertEquals("'/tmp/one' '/tmp/two'", terminalDraft("", listOf("/tmp/one", "/tmp/two", "relative")))
    }

    /** TE-04 terminal-field-dark-themes: controls use a bounded, printable draft. */
    @Test fun terminalComposerDropsControlCharactersButKeepsNewlines() {
        val result = terminalDraft("a\u0000b\u001bc\nd", emptyList())
        assertEquals("abc\nd", result)
        assertTrue(result.none { it.code in 0..8 || it.code in 14..31 })
    }
}
