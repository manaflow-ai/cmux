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
        assertEquals(TerminalGrid(4, 2), initial.reset)
        assertNull(initial.resize)
        val follow = stream.read(hybridEvent().put("base", 1).put("frame", 2)) as TerminalEvent.Bytes
        assertNull(follow.resize)
        val stale = hybridEvent().put("base", 1).put("frame", 3)
        org.junit.Assert.assertThrows(TerminalHybridLost::class.java) { stream.read(stale) }
        org.junit.Assert.assertThrows(TerminalHybridLost::class.java) { TerminalStream(8).read(stale) }
        assertTrue("agent-cli-hybrid-v2" in terminalCapabilities(terminalClientInfo(true)))
        assertTrue("agent-cli-hybrid-v1" !in terminalCapabilities(terminalClientInfo(false)))
    }

    @Test fun resumesOnlyOnTheSameMirrorAndWithNegotiatedCapabilities() {
        val checkpoint = TerminalHybridCheckpoint()
        val cursor = TerminalHybridCursor("s", 12, TerminalGrid(4, 2))
        val source = TerminalPlace("studio", 7, "g1", "term_7", "/before")
        val features = setOf("agent-cli-hybrid-v1", "attach-identity-v1")
        assertNull(checkpoint.forAttach(source, true, 0))
        checkpoint.commit(source, cursor)
        assertEquals(cursor, checkpoint.forAttach(source.copy(cwd = "/after"), true, 0))
        assertNull(checkpoint.forAttach(source.copy(generation = "g2"), true, 0))
        assertNull(checkpoint.forAttach(source.copy(surface = 8), true, 0))
        assertNull(checkpoint.forAttach(source.copy(mac = "other"), true, 0))
        assertNull(checkpoint.forAttach(source.copy(terminal = "term_8"), true, 0))
        assertNull(checkpoint.forAttach(source, true, 2000))
        assertNull(checkpoint.forAttach(source, false, 0))
        val params = source.attach(features, 0, resume = cursor)
        assertEquals("s", params.getString("hybrid_stream"))
        assertEquals(12L, params.getLong("hybrid_frame"))
        assertEquals("term_7", params.getString("expected_terminal_id"))
        val old = source.attach(emptySet(), 0, resume = cursor)
        assertTrue(!old.has("hybrid_stream") && !old.has("hybrid_frame"))
        checkpoint.clear()
        assertNull(checkpoint.forAttach(source, true, 0))
    }

    @Test fun anIdleOrCombinedResumeKeepsTheGridAndValidatesItsBase() {
        val cursor = TerminalHybridCursor("s", 12, TerminalGrid(4, 2))
        fun resumed() = hybridEvent().put("base", 12).put("frame", 17)
        for (number in listOf(12, 17)) {
            val event = TerminalStream(8, cursor).read(resumed().put("frame", number)) as TerminalEvent.Bytes
            assertEquals(cursor.copy(frame = number.toLong()), event.hybridCursor)
            assertNull(event.reset)
            assertNull(event.resize)
            assertTrue(!event.data.decodeToString().contains("\u001b[2J"))
        }
        for (event in listOf(resumed().put("stream", "other"), resumed().put("cols", 5),
            resumed().put("base", 11), resumed().put("frame", 8))) {
            org.junit.Assert.assertThrows(TerminalHybridLost::class.java) { TerminalStream(8, cursor).read(event) }
        }
    }

    @Test fun aNewLeanConnectionNeedsItsOwnHeaderNumberAndStyleTable() {
        val cursor = TerminalHybridCursor("s", 12, TerminalGrid(4, 2))
        fun lean(vararg values: Int) = JSONObject().put("event", "agent-cli-lean")
            .put("f", Base64.getEncoder().encodeToString(ByteArray(values.size) { values[it].toByte() }))
        val decoder = TerminalHybridStream(cursor)
        assertNull(decoder.decode(lean(0, 0, 1, 1, 0, 3, 0, 'B'.code)))
        assertNull(decoder.decode(lean(6, 1, 's'.code, 4, 2, 16, 12, 0, 1, 1, 0, 3, 0, 'B'.code)))
        val first = lean(6, 1, 's'.code, 4, 2, 16, 12, 0, 1, 1, 0, 3, 0, 0, 0, 1, 'B'.code)
        assertEquals(16L, decoder.decode(first)?.frame)
        assertEquals(17L, decoder.decode(lean(0, 0, 1, 1, 0, 3, 0, 'C'.code))?.frame)
    }

    @Test fun rejectedResumeResetsBeforeAnAlternateKeyframeAndRawOutputInvalidatesIt() {
        fun output(bytes: String) = JSONObject().put("event", "output")
            .put("data", Base64.getEncoder().encodeToString(bytes.toByteArray()))
        val cursor = TerminalHybridCursor("former", 12, TerminalGrid(4, 2))
        val stream = TerminalStream(7, cursor)
        assertNull(stream.read(output("\u001b[?1049h")))
        val fresh = stream.read(hybridEvent()) as TerminalEvent.Bytes
        assertEquals(cursor.grid, fresh.reset)
        assertTrue(fresh.data.decodeToString().startsWith("\u001b[?1049h"))
        val modes = stream.read(output("\u001b[?1h\u001b[?2004h")) as TerminalEvent.Bytes
        assertEquals(fresh.hybridCursor, modes.hybridCursor)
        assertNull((stream.read(output("\u001b[?1049l")) as TerminalEvent.Bytes).hybridCursor)
        val keyframe = stream.read(hybridEvent().put("frame", 3)) as TerminalEvent.Bytes
        assertNull(keyframe.reset)
        assertNull(keyframe.resize)
        assertNull((stream.read(output("ordinary")) as TerminalEvent.Bytes).hybridCursor)
        val replay = stream.read(JSONObject().put("event", "vt-state").put("cols", 4).put("rows", 2)) as TerminalEvent.Bytes
        assertNull(replay.hybridCursor)
        org.junit.Assert.assertThrows(TerminalHybridLost::class.java) {
            stream.read(hybridEvent().put("base", 3).put("frame", 4))
        }
    }

    private fun modes(bytes: String) = JSONObject().put("event", "output")
        .put("data", Base64.getEncoder().encodeToString(bytes.toByteArray()))

    @Test fun combinedModesReachTheFirstFrameAndOnlyTheFirstResizeChunkRestoresThem() {
        val stream = TerminalStream(8, wantsHybrid = true)
        val enter = "\u001b[?1049h\u001b[?2004h"
        assertNull(stream.read(modes(enter)))
        assertNull(stream.read(modes("\u001b[?1h")))
        val page = stream.read(hybridEvent()) as TerminalEvent.Bytes
        assertTrue(page.data.decodeToString().startsWith(enter + "\u001b[?1h"))
        assertTrue(page.writeScript(0, page.data.size).endsWith(",4,2,true,true,false)"))
        val same = stream.read(hybridEvent().put("frame", 2)) as TerminalEvent.Bytes
        assertTrue(same.writeScript(0, same.data.size).endsWith(",0,0,false,true,false)"))
        val resized = stream.read(hybridEvent(cols = 6).put("frame", 3)) as TerminalEvent.Bytes
        assertEquals(TerminalGrid(6, 2), resized.resize)
        assertTrue(resized.writeScript(0, 4).endsWith(",6,2,true,false,true)"))
        assertTrue(resized.writeScript(4, resized.data.size).endsWith(",6,2,false,true,false)"))
    }

    @Test fun onlyInputModesCanInterveneBetweenADeltaAndItsBase() {
        fun next() = hybridEvent().put("base", 1).put("frame", 2)
        val stream = TerminalStream(8)
        stream.read(hybridEvent())
        stream.read(modes("\u001b[?1;1006;2004h\u001b[?1006l"))
        assertEquals(2L, (stream.read(next()) as TerminalEvent.Bytes).hybridCursor?.frame)
        for (payload in listOf("raw text", "\u001b[?1049l", "\u001b[?1h\u001b[?1049h")) {
            val mixed = TerminalStream(8)
            mixed.read(hybridEvent())
            mixed.read(modes(payload))
            org.junit.Assert.assertThrows(TerminalHybridLost::class.java) { mixed.read(next()) }
        }
        val resume = TerminalStream(8, TerminalHybridCursor("s", 1, TerminalGrid(4, 2)))
        resume.read(modes("\u001b[?1049h\u001b[?2004h"))
        org.junit.Assert.assertThrows(TerminalHybridLost::class.java) { resume.read(next()) }
    }

    @Test fun frameNumbersAndCoordinatesMustBeExactIntegers() {
        for ((key, value) in listOf("frame" to 1.5, "base" to 0.5, "cols" to 4_294_967_300L,
            "rows" to "2", "cursor_x" to 4_294_967_296L, "cursor_y" to 1.25)) {
            assertNull(key, TerminalHybridFrame.from(hybridEvent().put(key, value)))
        }
        val stream = TerminalStream(8)
        assertNull(stream.read(JSONObject()))
        stream.read(hybridEvent())
        org.junit.Assert.assertThrows(TerminalHybridLost::class.java) { stream.read(JSONObject()) }
    }

    @Test fun aResumedDeltaKeepsTheExistingGridUntilAResizeKeyframe() {
        val stream = TerminalStream(8, TerminalHybridCursor("s", 1, TerminalGrid(4, 2)))
        val resume = stream.read(hybridEvent().put("base", 1).put("frame", 8)) as TerminalEvent.Bytes
        assertTrue(resume.writeScript(0, resume.data.size).endsWith(",0,0,false,true,false)"))
        assertTrue(resume.data.decodeToString().startsWith("\u001b[?1;1000;1002;1003;1004;1005;1006;1015;2004l"))
        val resized = stream.read(hybridEvent(cols = 10).put("frame", 9)) as TerminalEvent.Bytes
        assertTrue(resized.writeScript(0, resized.data.size).endsWith(",10,2,true,true,true)"))
    }

    @Test fun malformedLengthsAndTruncatedUtf8CannotReachTheRenderer() {
        val decoder = TerminalHybridStream()
        assertNull(decoder.decode(hybridEvent(ByteArray(10) { 0xff.toByte() })))
        assertNull(decoder.decode(hybridEvent(hcat(hybridData(1), hv(2), byteArrayOf(0xc3.toByte(), 0x28)))))
        assertNull(decoder.decode(hybridEvent(hcat(hybridData(1), hv(1), byteArrayOf(27)))))
    }
}
