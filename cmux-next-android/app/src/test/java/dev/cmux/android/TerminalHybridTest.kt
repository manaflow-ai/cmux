package dev.cmux.android

import java.util.Base64
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

private fun hv(value: Long): ByteArray {
    var n = value
    val out = ArrayList<Byte>()
    do {
        var b = (n and 0x7f).toInt()
        n = n ushr 7
        if (n != 0L) b = b or 0x80
        out += b.toByte()
    } while (n != 0L)
    return out.toByteArray()
}
private fun hcat(vararg values: ByteArray) = values.fold(byteArrayOf()) { a, b -> a + b }
private fun hybridData(text: Int = 'A'.code): ByteArray = hcat(
    hv(1), hv(0), hv(0), hv(1), // sequence, timestamp, shift, span count
    hv(0), hv(0), hv(3), // row, column, odd length means set, one cell
    byteArrayOf(0, 0), hv(0), // standard fg/bg and attributes
    byteArrayOf(text.toByte()),
)
private fun hybridEvent(data: ByteArray = hybridData(), cols: Int = 4, rows: Int = 2) = JSONObject()
    .put("event", "agent-cli-frame").put("stream", "s")
    .put("frame", 1).put("cols", cols).put("rows", rows)
    .put("data", Base64.getEncoder().encodeToString(data))
    .put("cursor_x", 0).put("cursor_y", 0).put("cursor_visible", true)

class TerminalHybridTest {
    @Test fun decodesCellAndRendersThroughVt() {
        val frame = TerminalHybridFrame.from(hybridEvent())
        assertNotNull(frame)
        assertEquals(null, frame!!.invalidReason())
        val bytes = frame.terminalBytes()!!
        assertTrue(bytes.decodeToString().contains("A"))
        assertTrue(bytes.decodeToString().contains("\u001b[1;1H"))
        assertTrue(bytes.decodeToString().endsWith("\u001b[?25h"))
    }

    @Test fun joinsAdjacentSpansWithoutAnExtraCursorMove() {
        val style = HybridStyle.Plain
        val spans = listOf(
            HybridSpan.Set(0, 0, listOf(HybridCell("A", style))),
            HybridSpan.Set(0, 1, listOf(HybridCell("B", style))),
        )
        val f = TerminalHybridFrame("s", 1, null, 4, 2, HybridDelta(0, 0, 0, spans), 0, 0, false)
        val text = f.terminalBytes()!!.decodeToString()
        assertTrue(!text.contains("\u001b[1;2H"))
        assertTrue(text.contains("AB"))
    }

    @Test fun rejectsOutOfGridAndControls() {
        val badGrid = TerminalHybridFrame.from(hybridEvent(cols = 0))
        assertNull(badGrid)
        val frame = TerminalHybridFrame("s", 1, null, 4, 2,
            HybridDelta(0, 0, 0, listOf(HybridSpan.Set(1, 4, listOf(HybridCell("A", HybridStyle.Plain))))), 0, 0, false)
        assertNotNull(frame.invalidReason())
        val control = TerminalHybridFrame("s", 1, null, 4, 2,
            HybridDelta(0, 0, 0, listOf(HybridSpan.Set(0, 0, listOf(HybridCell("\u001b", HybridStyle.Plain))))), 0, 0, false)
        assertTrue(control.invalidReason()!!.contains("control"))
    }

    @Test fun rejectsTruncatedAndTrailingDelta() {
        assertNull(TerminalHybridFrame.from(hybridEvent(hybridData().copyOf(4)))?.delta)
        assertNull(TerminalHybridFrame.from(hybridEvent(hcat(hybridData(), byteArrayOf(0))))?.delta)
    }

    @Test fun supportsClearSpanAndPaletteSgr() {
        val payload = hcat(
            hv(1), hv(0), hv(0), hv(2),
            hv(0), hv(0), hv(4), // clear two cells
            hv(0), hv(2), hv(3), // set span row 0 col 2
            byteArrayOf(1, 9, 2, 1, 2, 3), hv(1), byteArrayOf('Z'.code.toByte()),
        )
        val f = TerminalHybridFrame.from(hybridEvent(payload))!!
        val out = f.terminalBytes()!!.decodeToString()
        assertTrue(out.contains("\u001b[2X"))
        assertTrue(out.contains(";91;48;2;1;2;3m"))
        assertTrue(out.contains("Z"))
    }

    @Test fun leanDecoderSharesHeaderAndStylesUntilTheAttachEnds() {
        val decoder = TerminalHybridStream()
        fun lean(vararg values: Int) = JSONObject().put("event", "agent-cli-lean")
            .put("f", Base64.getEncoder().encodeToString(ByteArray(values.size) { values[it].toByte() }))
        val first = lean(
            31, 1, 's'.code, 4, 2, 1, 0, 1, // keyframe, header, number and cursor
            0, 1, 0, 0, 7, 0, 0, 0, 1, // shift, count, row, column, width, new bold style
            2, 3, 'A'.code,
        )
        val second = lean(0, 0, 1, 1, 0, 3, 0, 'B'.code)
        assertNull(TerminalHybridStream().decode(second))
        val key = requireNotNull(decoder.decode(first))
        assertEquals(1L, key.frame)
        assertTrue(key.terminalBytes()!!.decodeToString().contains("AAA"))
        val delta = requireNotNull(decoder.decode(second))
        assertEquals(2L, delta.frame)
        assertEquals(1L, delta.base)
        assertEquals(1, delta.cursorY)
        assertTrue(delta.terminalBytes()!!.decodeToString().contains("\u001b[0;1mB"))
        assertNull(decoder.decode(lean(0, 0, 1, 1, 0, 3, 0, 2, 2, 'X'.code)))
        assertEquals(3L, decoder.decode(second)?.frame)
    }

    @Test fun missingOrStaleBaseForcesFullReplayAndPreservesTheGrid() {
        val stream = TerminalStream(8)
        val initial = stream.read(hybridEvent()) as TerminalEvent.Bytes
        assertNull(initial.reset)
        assertEquals(TerminalGrid(4, 2), initial.resize)
        val follow = stream.read(hybridEvent().put("base", 1).put("frame", 2)) as TerminalEvent.Bytes
        assertNull(follow.resize)
        val stale = hybridEvent().put("base", 1).put("frame", 3)
        org.junit.Assert.assertThrows(TerminalHybridLost::class.java) { stream.read(stale) }
        org.junit.Assert.assertThrows(TerminalHybridLost::class.java) { TerminalStream(8).read(stale) }
        assertTrue("agent-cli-hybrid-v2" in terminalCapabilities(terminalClientInfo(true)))
        assertTrue("agent-cli-hybrid-v1" !in terminalCapabilities(terminalClientInfo(false)))
    }

    @Test fun malformedLengthsAndTruncatedUtf8CannotReachTheRenderer() {
        val decoder = TerminalHybridStream()
        assertNull(decoder.decode(hybridEvent(ByteArray(10) { 0xff.toByte() })))
        assertNull(decoder.decode(hybridEvent(hcat(hybridData(1), hv(2), byteArrayOf(0xc3.toByte(), 0x28)))))
        assertNull(decoder.decode(hybridEvent(hcat(hybridData(1), hv(1), byteArrayOf(27)))))
    }
}
