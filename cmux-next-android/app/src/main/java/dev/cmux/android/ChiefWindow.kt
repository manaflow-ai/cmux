package dev.cmux.android

import kotlin.math.max
import kotlin.math.min

/** Monotonic bounds of the conversation reached in this session. Evicting
 * one end of the in-memory window must not move the scroll indicator. */
internal data class ChiefExtent(val oldest: Long = 0, val newest: Long = 0) {
    fun include(rows: List<ChiefBubble>): ChiefExtent {
        val first = rows.firstNotNullOfOrNull { it.seq } ?: return this
        val last = rows.asReversed().firstNotNullOfOrNull { it.seq } ?: return this
        return ChiefExtent(if (oldest > 0) min(oldest, first) else first, max(newest, last))
    }

    /** Return coordinates as fractions of the track, increasing downward. */
    fun thumb(top: Long, bottom: Long): ClosedFloatingPointRange<Float> {
        val count = (newest - oldest + 1).coerceAtLeast(1L).toDouble()
        val start = ((top - oldest) / count).coerceIn(0.0, 1.0)
        val end = ((bottom - oldest + 1) / count).coerceIn(start, 1.0)
        return start.toFloat()..end.toFloat()
    }
}

internal const val CHIEF_WINDOW_ROWS = 200
internal const val CHIEF_PAGE_ROWS = 50

/** A reading anchor keeps its neighbours as arrivals and history pages merge.
 * Undelivered rows belong to the outbox and never count against the window. */
internal fun chiefWindow(
    ordered: List<ChiefBubble>, anchor: Long?, older: Boolean = false,
): List<ChiefBubble> {
    val count = ordered.indexOfFirst { it.seq == null }.let { if (it == -1) ordered.size else it }
    if (count <= CHIEF_WINDOW_ROWS) return ordered
    val limit = count - CHIEF_WINDOW_ROWS
    val pivot = anchor?.let { seq -> ordered.indexOfFirst { it.seq == seq } } ?: -1
    val begin = when {
        older -> 0
        pivot < 0 -> limit
        else -> (pivot - CHIEF_WINDOW_ROWS / 2).coerceIn(0, limit)
    }
    return ordered.subList(begin, begin + CHIEF_WINDOW_ROWS) + ordered.drop(count)
}

internal fun chiefQuote(selection: String, typed: String): String {
    val words = selection.trim()
    if (words.isEmpty()) return typed
    return words.lineSequence().joinToString("\n") { "> $it" } + "\n\n" + typed
}
