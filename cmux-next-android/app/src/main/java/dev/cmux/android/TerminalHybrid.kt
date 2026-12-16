package dev.cmux.android

import java.util.Base64
import org.json.JSONObject

/** A decoded `agent-cli-frame`/`agent-cli-lean` delta. This is deliberately a
 * pure value type. Hybrid frames are converted to the same VT byte stream that
 * the Ghostty mirror consumes, so no second renderer or cell model is needed. */
internal sealed interface HybridColor {
    data object Standard : HybridColor
    data class Palette(val index: Int) : HybridColor
    data class Rgb(val red: Int, val green: Int, val blue: Int) : HybridColor
}

internal data class HybridStyle(
    val fg: HybridColor,
    val bg: HybridColor,
    val attrs: Int,
) {
    companion object { val Plain = HybridStyle(HybridColor.Standard, HybridColor.Standard, 0) }

    fun sgr(): String = buildString {
        append("\u001b[0")
        listOf(
            0x0001 to "1", 0x0010 to "2", 0x0002 to "3", 0x0100 to "4",
            0x0040 to "5", 0x0008 to "7", 0x0020 to "8", 0x0004 to "9",
        ).forEach { (bit, code) -> if (attrs and bit != 0) append(';').append(code) }
        fun color(value: HybridColor, base: Int, bright: Int, extended: Int) {
            when (value) {
                HybridColor.Standard -> Unit
                is HybridColor.Palette -> when {
                    value.index < 8 -> append(';').append(base + value.index)
                    value.index < 16 -> append(';').append(bright + value.index - 8)
                    else -> append(';').append(extended).append(";5;").append(value.index)
                }
                is HybridColor.Rgb -> append(';').append(extended).append(";2;")
                    .append(value.red).append(';').append(value.green).append(';').append(value.blue)
            }
        }
        color(fg, 30, 90, 38)
        color(bg, 40, 100, 48)
        append('m')
    }
}

internal data class HybridCell(val text: String, val style: HybridStyle)
internal sealed interface HybridSpan {
    data class Set(val row: Int, val column: Int, val cells: List<HybridCell>) : HybridSpan
    data class Clear(val row: Int, val column: Int, val count: Int) : HybridSpan
}
internal data class HybridDelta(val seq: Long, val atMs: Long, val shift: Int, val spans: List<HybridSpan>)

internal data class TerminalHybridFrame(
    val stream: String,
    val frame: Long,
    val base: Long?,
    val columns: Int,
    val rows: Int,
    val delta: HybridDelta?,
    val cursorX: Int,
    val cursorY: Int,
    val cursorVisible: Boolean,
) {
    companion object {
        /** Decode one full `agent-cli-frame` event. Null means malformed input. */
        fun from(event: JSONObject): TerminalHybridFrame? {
            val stream = event.text("stream") ?: return null
            val frame = event.longOrNull("frame") ?: return null
            val columns = event.optInt("cols", -1)
            val rows = event.optInt("rows", -1)
            if (columns <= 0 || rows <= 0) return null
            val data = event.text("data")?.let { runCatching { Base64.getDecoder().decode(it) }.getOrNull() }
                ?: return null
            return TerminalHybridFrame(
                stream, frame, event.longOrNull("base"), columns, rows,
                decodeHybridDelta(data), event.optInt("cursor_x", 0), event.optInt("cursor_y", 0),
                event.optBoolean("cursor_visible", false),
            )
        }
    }

    /** Null means the frame has no valid delta and must cause a full resync. */
    fun terminalBytes(): ByteArray? {
        val delta = delta ?: return null
        val out = StringBuilder("\u001b[?25l\u001b[0m")
        if (base == null) out.append("\u001b[H\u001b[2J")
        if (delta.shift > 0) {
            out.append("\u001b[").append(rows).append(";1H")
            repeat(delta.shift) { out.append('\n') }
        } else if (delta.shift < 0) out.append("\u001b[").append(-delta.shift).append('T')
        var style: HybridStyle? = null
        fun use(want: HybridStyle) { if (style != want) { out.append(want.sgr()); style = want } }
        for (span in runs(delta.spans)) when (span) {
            is HybridSpan.Clear -> {
                use(HybridStyle.Plain)
                out.append("\u001b[").append(span.row + 1).append(';').append(span.column + 1).append('H')
                    .append("\u001b[").append(span.count).append('X')
            }
            is HybridSpan.Set -> {
                out.append("\u001b[").append(span.row + 1).append(';').append(span.column + 1).append('H')
                var placed = true
                var skip = false
                span.cells.forEachIndexed { index, cell ->
                    val x = span.column + index
                    if (skip) { skip = false; return@forEachIndexed }
                    val ascii = cell.text.toByteArray().let { it.size == 1 && it[0].toInt() in 0x20..0x7e }
                    if (!ascii && cell.text.isNotEmpty() && index + 1 < span.cells.size && span.cells[index + 1].text.isEmpty()) {
                        out.append("\u001b[").append(span.row + 1).append(';').append(x + 2).append('H')
                        use(span.cells[index + 1].style)
                        out.append(' ').append("\u001b[").append(span.row + 1).append(';').append(x + 1).append('H')
                        use(cell.style)
                        out.append(cell.text)
                        skip = true; placed = false
                    } else {
                        if (!placed) out.append("\u001b[").append(span.row + 1).append(';').append(x + 1).append('H')
                        use(cell.style)
                        if (cell.text.isEmpty()) { out.append(' '); placed = true }
                        else { out.append(cell.text); placed = ascii }
                    }
                }
            }
        }
        out.append("\u001b[0m\u001b[").append(cursorY + 1).append(';').append(cursorX + 1).append('H')
        if (cursorVisible) out.append("\u001b[?25h")
        return out.toString().toByteArray()
    }

    fun invalidReason(): String? {
        val d = delta ?: return "data is not a delta"
        if (columns !in 1..65535 || rows !in 1..65535) return "grid ${columns}x${rows}"
        if (kotlin.math.abs(d.shift) > rows) return "shift ${d.shift} on $rows rows"
        if (cursorX !in 0 until columns || cursorY !in 0 until rows) return "cursor $cursorX,$cursorY"
        d.spans.forEach { span ->
            when (span) {
                is HybridSpan.Set -> {
                    if (span.row !in 0 until rows || span.column < 0 || span.cells.isEmpty() || span.column + span.cells.size > columns)
                        return "span at ${span.row},${span.column} of ${span.cells.size} cells"
                    if (span.cells.any { !drawable(it.text) }) return "a control character in a cell at row ${span.row}"
                }
                is HybridSpan.Clear -> if (span.row !in 0 until rows || span.column < 0 || span.count <= 0 || span.column + span.count > columns)
                    return "clear at ${span.row},${span.column} of ${span.count}"
            }
        }
        return null
    }

    private fun drawable(text: String): Boolean = text.codePoints().allMatch { it >= 0x20 && it !in 0x7f..0x9f }
    private fun runs(spans: List<HybridSpan>): List<HybridSpan> {
        val out = ArrayList<HybridSpan>(spans.size)
        spans.forEach { span ->
            if (span is HybridSpan.Set && out.lastOrNull() is HybridSpan.Set) {
                val last = out.last() as HybridSpan.Set
                if (last.row == span.row && last.column + last.cells.size == span.column) {
                    out[out.lastIndex] = HybridSpan.Set(last.row, last.column, last.cells + span.cells)
                    return@forEach
                }
            }
            out += span
        }
        return out
    }

}

private fun JSONObject.longOrNull(key: String): Long? = if (!has(key) || isNull(key)) null else optLong(key, Long.MIN_VALUE).takeIf { it != Long.MIN_VALUE }

private class HybridReader(val bytes: ByteArray) {
    var position = 0
    fun byte(): Int? = if (position < bytes.size) bytes[position++].toInt() and 0xff else null
    fun varint(): Long? {
        var value = 0L
        var shift = 0
        while (true) {
            val b = byte() ?: return null
            if (shift == 63 && b > 1) return null
            value = value or ((b and 0x7f).toLong() shl shift)
            if (b and 0x80 == 0) return value
            shift += 7
            if (shift > 63) return null
        }
    }
    fun color(): HybridColor? { return when (byte()) {
        0 -> HybridColor.Standard
        1 -> byte()?.let(HybridColor::Palette)
        2 -> { val r = byte() ?: return null; val g = byte() ?: return null; val b = byte() ?: return null; HybridColor.Rgb(r, g, b) }
        else -> null
    }
    }
    fun text(): String? { return when (val tag = byte()) {
        in 0x20..0x7e -> tag?.toChar()?.toString()
        2 -> ""
        1 -> { val n = varint()?.toInt() ?: return null; if (n < 0 || n > bytes.size - position) return null; val s = bytes.copyOfRange(position, position + n).toString(Charsets.UTF_8); position += n; s }
        else -> null
    }
    }
}

private fun decodeHybridDelta(bytes: ByteArray): HybridDelta? {
    val r = HybridReader(bytes)
    val seq = r.varint() ?: return null
    val at = r.varint() ?: return null
    val zig = r.varint() ?: return null
    if (zig ushr 1 > 65535) return null
    val shift = ((zig ushr 1).toInt()) xor -((zig and 1).toInt())
    val count = r.varint()?.toInt() ?: return null
    if (count < 0 || count > 1_000_000) return null
    val spans = ArrayList<HybridSpan>(count)
    repeat(count) {
        val row = r.varint()?.toInt() ?: return null
        val col = r.varint()?.toInt() ?: return null
        val length = r.varint() ?: return null
        if (row > 65535 || col > 65535 || length ushr 1 > 65535) return null
        val n = (length ushr 1).toInt()
        if ((length and 1L) == 0L) spans += HybridSpan.Clear(row, col, n)
        else {
            val fg = r.color() ?: return null; val bg = r.color() ?: return null
            val attrs = r.varint()?.toInt() ?: return null
            if (attrs > 65535) return null
            val style = HybridStyle(fg, bg, attrs)
            val cells = ArrayList<HybridCell>(n)
            repeat(n) { cells += HybridCell(r.text() ?: return null, style) }
            spans += HybridSpan.Set(row, col, cells)
        }
    }
    if (r.position != bytes.size) return null
    return HybridDelta(seq, at, shift, spans)
}
