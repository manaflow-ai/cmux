package dev.cmux.android

/** The home row that drives the Chief tab badge. A muted primary conversation
 * follows iOS and contributes no badge even when its server unread cursor is
 * non-zero. Opening Chief hides the badge immediately in the shell. */
internal fun chiefTabBadge(rows: List<HomeConversation>, activeId: String? = null): Int {
    val primary = rows.firstOrNull { it.main && it.chief } ?: return 0
    if (activeId == primary.id) return 0
    return if (primary.muted) 0 else primary.unreadCount.coerceAtLeast(if (primary.unread) 1 else 0)
}

/** The session-side count mirrors iOS's read cursor. It is deliberately pure so
 * a relaunch can be tested with the cursor restored before any new reply lands. */
internal fun chiefUnreadReplyCount(
    rows: List<ChiefBubble>, peerRead: Long, muted: Boolean = false, active: Boolean = false,
): Int = if (muted || active) 0 else rows.count { !it.mine && !it.retracted && (it.seq ?: 0L) > peerRead }

/** A compact model for the system photo picker's checkmark. The picker can
 * report the same selection twice when its sheet is dragged over the drawer.
 * The second report is the user's confirmation and closes the drawer while
 * retaining all selected content, including items still being copied. */
internal data class ChiefPhotoSelection(val uris: List<String>, val drawerOpen: Boolean = true) {
    init { require(uris.distinct() == uris && uris.all { it.startsWith("content://") }) }
}

internal fun chiefPhotoPickerResult(previous: ChiefPhotoSelection, selected: List<String>): ChiefPhotoSelection {
    val clean = selected.filter { it.startsWith("content://") }.distinct().take(12)
    return if (clean.isNotEmpty() && clean == previous.uris) {
        previous.copy(drawerOpen = false)
    } else {
        ChiefPhotoSelection(clean, drawerOpen = true)
    }
}

/** Coalesce status-bar taps until the current scroll-to-top landing finishes.
 * This keeps one history request in flight while the list is being measured. */
internal class ChiefTopTapGate {
    private var held = false

    fun begin(): Boolean = if (held) false else { held = true; true }
    fun finish() { held = false }
}

