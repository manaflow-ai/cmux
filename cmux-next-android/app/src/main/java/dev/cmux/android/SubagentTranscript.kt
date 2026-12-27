package dev.cmux.android

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

/**
 * Bounded transcript model for a nested subagent.
 *
 * The outer AgentRecords projection owns the authoritative child rows. This window owns only
 * presentation state. It keeps 300 rows while following the end, spills whole rows in groups,
 * and restores 40 rows at a time when the reader pages upward. A caller can replace the default
 * in-memory spill with a disk-backed implementation without changing the route.
 */
internal interface SubagentRowSpill {
    val count: Int
    fun append(rows: List<AgentRow>)
    fun takePage(maxRows: Int): List<AgentRow>
    fun clear()
}

internal class MemorySubagentRowSpill : SubagentRowSpill {
    private val pages = ArrayDeque<List<AgentRow>>()
    private var total by mutableIntStateOf(0)
    override val count: Int get() = total

    override fun append(rows: List<AgentRow>) {
        if (rows.isEmpty()) return
        pages.addLast(rows.toList())
        total += rows.size
    }

    override fun takePage(maxRows: Int): List<AgentRow> {
        if (maxRows <= 0 || pages.isEmpty()) return emptyList()
        val wanted = maxRows.coerceAtMost(total)
        val out = ArrayList<AgentRow>(wanted)
        while (out.size < wanted && pages.isNotEmpty()) {
            val page = pages.removeLast()
            val need = wanted - out.size
            if (page.size <= need) {
                out.addAll(0, page)
            } else {
                out.addAll(0, page.takeLast(need))
                pages.addLast(page.dropLast(need))
            }
        }
        total -= out.size
        return out
    }

    override fun clear() {
        pages.clear()
        total = 0
    }
}

internal class SubagentTranscriptWindow(
    initial: List<AgentRow> = emptyList(),
    private val spill: SubagentRowSpill = MemorySubagentRowSpill(),
    private val maxRows: Int = 300,
    private val keepRows: Int = 200,
    private val pageRows: Int = 40,
) {
    /** Rows in chronological order, including rows restored from the spill. */
    var rows by mutableStateOf(initial.distinctBy(AgentRow::id))
        private set
    private var latestProjection: List<AgentRow> = rows
    private var seen = emptySet<String>()
    var following by mutableStateOf(true)
        private set
    var unseen by mutableIntStateOf(0)
        private set
    val hasOlder: Boolean get() = spill.count > 0
    val spilledRows: Int get() = spill.count

    init {
        require(keepRows in 1..maxRows)
        require(pageRows > 0)
        trimIfResting()
    }

    /** Replace the projection from AgentRecords, preserving the reader's anchor. */
    fun update(next: List<AgentRow>, running: Boolean) {
        val incoming = next.distinctBy(AgentRow::id)
        latestProjection = incoming
        if (following) {
            // AgentRecords is authoritative. Rebuild the visible tail and spill it again so a
            // page that was restored earlier cannot be duplicated by the next live projection.
            spill.clear()
            rows = incoming
            unseen = 0
            trimIfResting(running)
        } else {
            // Keep the reader's place while away. Existing visible rows still receive updates,
            // but newly arrived rows are represented only by the unseen counter until a jump.
            val latest = incoming.associateBy(AgentRow::id)
            rows = rows.mapNotNull { latest[it.id] }
            unseen = incoming.count { it.id !in seen }
            if (rows.isEmpty() && !hasOlder) moveToEnd()
        }
    }

    /** The reader moved away from the end. New rows accumulate in the jump pill. */
    fun moveAway() {
        if (following) seen = latestProjection.mapTo(mutableSetOf(), AgentRow::id)
        following = false
    }

    /** The reader is on the end, so future rows follow immediately. */
    fun moveToEnd() {
        seen = emptySet()
        following = true
        // A scroll settling at the end is also a jump acknowledgement. Merge the latest
        // authoritative projection before clearing the pill, removing rows that were retracted.
        spill.clear()
        rows = latestProjection
        trimIfResting()
        unseen = 0
    }

    /** The equivalent of the iOS “N new” pill. */
    fun jumpToEnd(): List<AgentRow> {
        moveToEnd()
        return rows
    }

    /** Restore a whole-row page from the oldest side of the spill. */
    fun pageOlder(): Boolean {
        if (!hasOlder) return false
        moveAway()
        val latest = latestProjection.associateBy(AgentRow::id)
        var page: List<AgentRow>
        do {
            page = spill.takePage(pageRows).mapNotNull { latest[it.id] }
        } while (page.isEmpty() && hasOlder)
        if (page.isEmpty()) return false
        val seen = rows.asSequence().map(AgentRow::id).toHashSet()
        rows = (page.filter { seen.add(it.id) } + rows)
        return true
    }

    /** Reset the window when the nested transcript closes or changes identity. */
    fun clear() {
        rows = emptyList()
        latestProjection = emptyList()
        seen = emptySet()
        unseen = 0
        following = true
        spill.clear()
    }

    private fun trimIfResting(running: Boolean = false) {
        if (!following || rows.size <= maxRows) return
        val target = rows.size - keepRows
        var cut = target
        // Never spill the row containing an unresolved request. A pending ask must remain
        // addressable while a subagent is running or waiting for the person.
        val live = rows.indexOfFirst {
            (it.kind == AgentRowKind.PERMISSION || it.kind == AgentRowKind.QUESTION) && it.resolved == null
        }
        if (live >= 0) cut = minOf(cut, live)
        if (running && cut <= 0) return
        if (cut <= 0) return
        spill.append(rows.take(cut))
        rows = rows.drop(cut)
    }
}
