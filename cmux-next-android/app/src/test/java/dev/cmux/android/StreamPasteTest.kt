package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class StreamPasteTest {
    @Test fun textClipboardBecomesOneTextInputEvent() {
        val packets = listOfNotNull(StreamPaste.textPacket("hello \uD83D\uDE00"))
        assertEquals(1, packets.size)
        assertEquals("text", packets.single().getString("t"))
        assertEquals("hello \uD83D\uDE00", packets.single().getString("s"))
    }

    @Test fun emptyAndOversizeTextAreDropped() {
        assertTrue(StreamPaste.textPacket("") == null)
        val huge = "x".repeat(StreamPaste.MAXIMUM_TEXT_BYTES + 1)
        assertTrue(StreamPaste.textPacket(huge) == null)
    }

    @Test fun packetProtocolUsesRustNames() {
        // A text packet remains compatible with ScreenInput's `text` message and never carries an
        // image-only field that a strict host could reject.
        val packet = checkNotNull(StreamPaste.textPacket("x"))
        assertEquals(setOf("t", "s"), packet.keys().asSequence().toSet())
        assertEquals("text", packet.getString("t"))
    }

}
