package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class TerminalComposerTest {
    @Test fun uploadKeepsTheSendArrowDisabledUntilAllFilesAreReady() {
        val ready = FeedArtifactPhase.READY
        for (phase in FeedArtifactPhase.entries) {
            val look = terminalSendLook(false, true, listOf(ready, phase), false)
            assertEquals("Send", look.label)
            assertFalse(look.sendFailed)
            assertEquals(phase == ready, look.enabled)
            val hint = when (phase) {
                FeedArtifactPhase.READY -> null
                FeedArtifactPhase.FAILED, FeedArtifactPhase.CANCELLED -> "An attachment didn't upload"
                else -> "Waiting for attachments to upload"
            }
            assertEquals(hint, look.waitDescription)
        }
        val mixed = listOf(FeedArtifactPhase.FAILED, FeedArtifactPhase.UPLOADING)
        assertEquals("Waiting for attachments to upload", terminalSendLook(false, true, mixed, false).waitDescription)
    }

    @Test fun emptyReturnAndUnacknowledgedSendHaveDistinctStates() {
        assertEquals(TerminalSendLook("Send", false, null, false), terminalSendLook(false, false, emptyList(), false))
        assertEquals(TerminalSendLook("Return", true, null, false), terminalSendLook(true, true, emptyList(), false))
        val failed = terminalSendLook(false, true, listOf(FeedArtifactPhase.READY), true)
        assertEquals(TerminalSendLook("Send failed", true, null, true), failed)
    }

    @Test fun selectionPreservesIndentationButCleansGridPadding() {
        assertEquals("  foo\n\n\tbar", cleanTerminalSelection("  foo   \r\n    \n\tbar \n    \n\n"))
        assertEquals("abc\t", cleanTerminalSelection("abc\t "))
        assertEquals("", cleanTerminalSelection("  \r\n   "))
    }

    @Test fun copyModeHandlesViMotionAndRejectsArbitraryInput() {
        assertEquals("j", terminalCopyKey(TerminalStroke("down")))
        assertEquals("k", terminalCopyKey(TerminalStroke("up")))
        assertEquals("h", terminalCopyKey(TerminalStroke("left")))
        assertEquals("l", terminalCopyKey(TerminalStroke("right")))
        assertEquals("esc", terminalCopyKey(TerminalStroke("esc")))
        assertEquals("all", terminalCopyKey(TerminalStroke(text = "a", mods = terminalControl)))
        assertEquals("y", terminalCopyKey(TerminalStroke(text = "c", mods = terminalCommand)))
        for (ch in "hjklwb0\$gGvy") assertEquals(ch.toString(), terminalCopyKey(TerminalStroke(text = ch.toString())))
        for (text in listOf("", "q", "hj", "');alert(1);", "\u001b")) assertNull(terminalCopyKey(TerminalStroke(text = text)))
    }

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
