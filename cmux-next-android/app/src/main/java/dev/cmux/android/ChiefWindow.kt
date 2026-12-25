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

/** A partial cache page must fall back to the Mac. Attachments and questions
 * can leave holes in an older encrypted archive. Never jump over such a row. */
internal fun chiefCachedOlder(rows: List<ChiefBubble>, before: Long): List<ChiefBubble>? {
    if (before <= 1L) return emptyList()
    val first = max(1L, before - CHIEF_PAGE_ROWS)
    val page = rows.filter { row -> row.seq?.let { it in first until before } == true }
    if (page.size.toLong() != before - first || page.withIndex().any { (i, row) -> row.seq != first + i }) return null
    return page
}

/** Place a fresh snapshot next to the retained transcript only if the two
 * overlap or touch. A long offline stretch is a page boundary, not a seam. */
internal fun chiefSnapshotRows(previous: List<ChiefBubble>, incoming: List<ChiefBubble>): List<ChiefBubble> {
    val first = incoming.firstOrNull()?.seq ?: return previous.filter { it.seq == null }
    val keepOld = previous.asReversed().firstNotNullOfOrNull { it.seq }?.let { it >= first - 1 } == true
    return previous.filter { it.seq == null || keepOld && it.seq < first }
}

internal enum class ChiefHorizontalOwner { UNDECIDED, LEFT, RIGHT }

/** Lock a bubble gesture to the first horizontal direction after touch slop. */
internal fun chiefHorizontalOwner(dx: Float, dy: Float, slop: Float): ChiefHorizontalOwner {
    if (kotlin.math.abs(dx) <= slop || kotlin.math.abs(dx) <= kotlin.math.abs(dy)) {
        return ChiefHorizontalOwner.UNDECIDED
    }
    return if (dx < 0f) ChiefHorizontalOwner.LEFT else ChiefHorizontalOwner.RIGHT
}

/** ConversationReplyMotion.swipeArea at pan recognition, in bubble-local dp.
 * An incoming reply starts 28 points into the balloon. A narrow outgoing
 * balloon's area grows to the left. Only rightward motion within 18° counts. */
internal fun chiefReplyStarts(mine: Boolean, x: Float, width: Float, dx: Float, dy: Float): Boolean {
    if (dx <= 0f || kotlin.math.abs(dy) > dx * kotlin.math.tan(Math.toRadians(18.0))) return false
    val span = max(156f, width)
    val left = if (mine) width - span else 28f
    return x >= left && x < left + span
}

/** ConversationReplyMotion's straight pull, post-threshold resistance, and
 * short pull for rows that don't accept replies. Values are in dp. */
internal fun chiefReplyOffset(distance: Float, eligible: Boolean): Float {
    val t = distance.coerceAtLeast(0f)
    if (!eligible) return 14f * (1f - kotlin.math.exp(-t / 80f))
    if (t <= 40f) return t
    return 40f * (1f + .7f * kotlin.math.log10(t / 40f))
}
