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
            if (!event.isNull("base") && event.longOrNull("base") == null) return null
            val columns = event.coordinate("cols") ?: return null
            val rows = event.coordinate("rows") ?: return null
            if (columns == 0 || rows == 0) return null
            val cursorX = event.coordinate("cursor_x", 0) ?: return null
            val cursorY = event.coordinate("cursor_y", 0) ?: return null
            val data = event.text("data")?.let { runCatching { Base64.getDecoder().decode(it) }.getOrNull() }
                ?: return null
            return TerminalHybridFrame(
                stream, frame, event.longOrNull("base"), columns, rows,
                decodeHybridDelta(data), cursorX, cursorY,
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
                    val ascii = cell.text.length == 1 && cell.text[0].code in 0x20..0x7e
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
        // Coalesce adjacent cells in one pass. Wide glyphs can straddle two source spans.
        val out = ArrayList<HybridSpan>(spans.size)
        var active: HybridSpan.Set? = null
        var cells = mutableListOf<HybridCell>()
        for (span in spans) {
            if (span is HybridSpan.Clear) {
                active = null
                out += span
                continue
            }
            span as HybridSpan.Set
            if (active == null || active.row != span.row || active.column + cells.size != span.column) {
                cells = mutableListOf()
                active = HybridSpan.Set(span.row, span.column, cells)
                out += active
            }
            cells.addAll(span.cells)
        }
        return out
    }
}

// JSONObject.optInt and Number.toLong silently truncate fractions and wrap
// oversize values. A truncated frame/base pair can name a different mirror.
private fun JSONObject.longOrNull(key: String) = when (val value = opt(key)) {
    is Int -> value.toLong()
    is Long -> value
    else -> null
}?.takeIf { it >= 0 }

private fun JSONObject.coordinate(key: String, missing: Int? = null): Int? =
    if (has(key)) longOrNull(key)?.takeIf { it <= 65_535 }?.toInt() else missing

private class HybridReader(private val bytes: ByteArray) {
    private var position = 0
    private var remainingCells = 262_144
    private var remainingText = 4 * 1024 * 1024

    fun finished() = position == bytes.size

    private fun byte(): Int {
        require(position < bytes.size)
        return bytes[position++].toInt() and 0xff
    }

    // Unsigned LEB128. An overlong tenth byte would discard its high bits on a JVM shift.
    fun varint(): Long {
        var value = 0L
        for (shift in 0..63 step 7) {
            val b = byte()
            require(shift < 63 || b < 2)
            value = value or ((b and 127).toLong() shl shift)
            if (b < 128) return value
        }
        throw IllegalArgumentException()
    }

    fun bounded(limit: Int = 65_535): Int = varint().also { require(it in 0L..limit.toLong()) }.toInt()

    fun string(limit: Int): String {
        val length = bounded(minOf(limit, bytes.size - position))
        require(length <= bytes.size - position)
        val result = bytes.decodeToString(position, position + length, throwOnInvalidSequence = true)
        position += length
        return result
    }

    private fun color(): HybridColor = when (byte()) {
        0 -> HybridColor.Standard
        1 -> HybridColor.Palette(byte())
        2 -> HybridColor.Rgb(byte(), byte(), byte())
        else -> throw IllegalArgumentException()
    }

    private fun style(styles: MutableList<HybridStyle>?): HybridStyle {
        if (styles != null) {
            val index = bounded(styles.size)
            if (index < styles.size) return styles[index]
            require(styles.size < 65_536)
        }
        return HybridStyle(color(), color(), bounded()).also { styles?.add(it) }
    }

    fun delta(styles: MutableList<HybridStyle>? = null): HybridDelta {
        val lean = styles != null
        val emptyTag = if (lean) 0 else 2
        val seq = if (lean) 0L else varint()
        val at = if (lean) 0L else varint()
        val zig = bounded(if (lean) 65_535 else 131_071)
        val shift = (zig ushr 1) xor -(zig and 1)
        val count = bounded(minOf(65_536, (bytes.size - position) / 3))
        val spans = ArrayList<HybridSpan>(count)
        repeat(count) {
            val row = bounded()
            val col = bounded()
            val length = bounded(131_071)
            val n = length ushr 1
            require(n in 1..remainingCells)
            remainingCells -= n
            if (length and 1 == 0) {
                spans += HybridSpan.Clear(row, col, n)
            } else {
                val style = style(styles)
                val cells = ArrayList<HybridCell>(n)
                while (cells.size < n) {
                    var tag = byte()
                    val repeats = if (lean && tag == 2) {
                        val times = bounded(n - cells.size)
                        require(times > 0)
                        tag = byte()
                        times
                    } else 1
                    val text = when (tag) {
                        in 0x20..0x7e -> tag.toChar().toString()
                        emptyTag -> ""
                        1 -> string(4_096)
                        else -> throw IllegalArgumentException()
                    }
                    remainingText -= text.length * repeats
                    require(remainingText >= 0)
                    val cell = HybridCell(text, style)
                    repeat(repeats) { cells.add(cell) }
                }
                spans += HybridSpan.Set(row, col, cells)
            }
        }
        require(finished())
        return HybridDelta(seq, at, shift, spans)
    }
}

private inline fun <T> decodeFrame(read: () -> T): T? = try {
    read()
} catch (_: IllegalArgumentException) {
    null
} catch (_: java.nio.charset.CharacterCodingException) {
    null
}

private fun decodeHybridDelta(bytes: ByteArray) = decodeFrame { HybridReader(bytes).delta() }

/** A resume identifies cells already accepted by the renderer. A fresh attach always
 * starts a new lean header and style table, even when it resumes those cells. */
internal data class TerminalHybridCursor(val stream: String, val frame: Long, val grid: TerminalGrid)

internal class TerminalHybridCheckpoint {
    private var source: TerminalPlace? = null
    private var applied: TerminalHybridCursor? = null

    fun clear() {
        source = null
        applied = null
    }

    fun commit(place: TerminalPlace, cursor: TerminalHybridCursor) {
        source = place.copy(cwd = null)
        applied = cursor
    }

    fun forAttach(place: TerminalPlace, enabled: Boolean, history: Int?): TerminalHybridCursor? {
        if (!enabled || history != null && history > 0 || place.generation.isNullOrBlank() ||
            place.terminal.isNullOrBlank() || place.copy(cwd = null) != source) return null
        return applied
    }
}

/** Only commit decoder state after the complete frame and its base pass validation. */
internal class TerminalHybridStream(private val resume: TerminalHybridCursor? = null) {
    private var previous: TerminalHybridFrame? = null
    private val styles = mutableListOf<HybridStyle>()

    fun decode(event: JSONObject): TerminalHybridFrame? {
        val start = styles.size
        val frame = decodeFrame {
            val prior = previous
            val next = when (event.text("event")) {
                "agent-cli-frame" -> requireNotNull(TerminalHybridFrame.from(event))
                "agent-cli-lean" -> lean(HybridReader(Base64.getDecoder().decode(requireNotNull(event.text("f")))), prior)
                else -> throw IllegalArgumentException()
            }
            require(next.invalidReason() == null)
            require(next.columns <= 2048 && next.rows <= 2048 && next.columns * next.rows <= 262_144)
            require(next.stream.isNotBlank() && next.stream.length <= 4_096 && next.stream.none(Char::isISOControl))
            if (next.base != null) {
                // An idle resume can be a no-op, and an interrupted viewer can be
                // several frames behind. The previous *base* must match exactly.
                val base = prior?.let { TerminalHybridCursor(it.stream, it.frame, TerminalGrid(it.columns, it.rows)) }
                    ?: requireNotNull(resume)
                require(next.stream == base.stream && next.base == base.frame && next.frame >= base.frame)
                require(base.grid.rows == next.rows && base.grid.cols == next.columns)
            }
            next
        }
        if (frame != null) previous = frame else styles.subList(start, styles.size).clear()
        return frame
    }

    private fun lean(input: HybridReader, prior: TerminalHybridFrame?): TerminalHybridFrame {
        val flags = input.bounded(31)
        val header = flags and 2 != 0
        val stream = if (header) input.string(4096) else requireNotNull(prior).stream
        val cols = if (header) input.bounded(2048) else requireNotNull(prior).columns
        val rows = if (header) input.bounded(2048) else requireNotNull(prior).rows
        val numbered = flags and 4 != 0
        if (flags and 1 != 0) require(header && numbered)
        val number = if (numbered) input.varint() else requireNotNull(prior).frame + 1
        val base = when {
            !numbered -> requireNotNull(prior).frame
            flags and 1 != 0 -> null
            else -> input.varint()
        }
        require(number >= 0 && (base == null || base >= 0))
        val x = if (flags and 8 != 0) input.bounded() else prior?.cursorX ?: 0
        val y = if (flags and 8 != 0) input.bounded() else prior?.cursorY ?: 0
        return TerminalHybridFrame(stream, number, base, cols, rows, input.delta(styles), x, y, flags and 16 != 0)
    }
}
