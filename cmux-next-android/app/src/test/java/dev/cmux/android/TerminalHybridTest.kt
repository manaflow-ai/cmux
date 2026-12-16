package dev.cmux.android

import java.util.Base64
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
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

    @Test fun joinsAdjacentSpansWithoutErasingWideCell() {
        val style = HybridStyle.Plain
        val spans = listOf(
            HybridSpan.Set(0, 0, listOf(HybridCell("A", style))),
            HybridSpan.Set(0, 1, listOf(HybridCell("B", style))),
        )
        val f = TerminalHybridFrame("s", 1, null, 4, 2, HybridDelta(0, 0, 0, spans), 0, 0, false)
        val text = f.terminalBytes()!!.decodeToString()
        assertEquals(1, text.split("\u001b[1;1H").size - 1)
        assertTrue(text.contains("AB"))
    }

    @Test fun rejectsOutOfGridAndControls() {
        val badGrid = TerminalHybridFrame.from(hybridEvent(cols = 0))
        assertNull(badGrid)
        val frame = TerminalHybridFrame("s", 1, null, 4, 2,
            HybridDelta(0, 0, 0, listOf(HybridSpan.Set(1, 3, listOf(HybridCell("A", HybridStyle.Plain))))), 0, 0, false)
        assertNotNull(frame.invalidReason())
        val control = TerminalHybridFrame("s", 1, null, 4, 2,
            HybridDelta(0, 0, 0, listOf(HybridSpan.Set(0, 0, listOf(HybridCell("\u001b", HybridStyle.Plain))))), 0, 0, false)
        assertTrue(control.invalidReason()!!.contains("control"))
    }

    @Test fun rejectsTruncatedAndTrailingDelta() {
        assertNull(TerminalHybridFrame.from(hybridEvent(hybridData().copyOf(4))))
        assertNull(TerminalHybridFrame.from(hybridEvent(hcat(hybridData(), byteArrayOf(0)))))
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
        assertTrue(out.contains("38;5;9"))
        assertTrue(out.contains("Z"))
    }
}
