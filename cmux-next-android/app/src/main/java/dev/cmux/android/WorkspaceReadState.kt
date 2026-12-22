package dev.cmux.android

import androidx.compose.runtime.mutableStateMapOf

/** One team's device-local opens. Never clear the Mac's unread bit just
 * because this phone opened a row. The daemon needs it for notification ACKs. */
internal class WorkspaceReadState {
    private class Mark(row: WsItem, val seenAt: Long?) {
        private val generation = row.generation
        private val session = row.session
        private val resource = row.publicId
        private val legacy = row.legacyId

        fun matches(row: WsItem) = row.generation == generation && row.session == session &&
            row.publicId == resource && row.legacyId == legacy
    }

    private val marks = mutableStateMapOf<Pair<String, String>, Mark>()

    fun open(row: WsItem, now: Long = System.currentTimeMillis()) {
        marks[row.macId to row.id] = Mark(row, now)
    }

    fun forget(row: WsItem) {
        marks.remove(row.macId to row.id)
    }

    fun showsUnread(row: WsItem): Boolean {
        val mark = marks[row.macId to row.id]?.takeIf { it.matches(row) } ?: return row.unread
        // A pending Mark as Unread forgets this device's open immediately.
        val seen = mark.seenAt ?: return true
        return row.unread && (row.lastActivityAt ?: Long.MIN_VALUE) > seen
    }

    /** A slow response cannot undo a newer mark or open. An unsuccessful
     * write restores what the row showed before this action. */
    suspend fun mark(row: WsItem, unread: Boolean, now: Long = System.currentTimeMillis(), send: suspend () -> Unit) {
        val key = row.macId to row.id
        val mark = Mark(row, now.takeUnless { unread })
        val prior = marks.put(key, mark)
        var sent = false
        try {
            send()
            sent = true
        } finally {
            if (marks[key] === mark) {
                when {
                    !sent && prior?.seenAt != null -> marks[key] = prior
                    !sent || unread -> marks.remove(key)
                }
            }
        }
    }
}
