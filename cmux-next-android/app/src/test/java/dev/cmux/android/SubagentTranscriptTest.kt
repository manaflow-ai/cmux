package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SubagentTranscriptTest {
    private fun row(id: String, kind: AgentRowKind = AgentRowKind.RESPONSE, resolved: String? = "done") =
        AgentRow(id, kind, id, resolved = resolved)

    @Test fun keepsBoundedWindowAndSpillsWholeRows() {
        val spill = MemorySubagentRowSpill()
        val window = SubagentTranscriptWindow((0 until 350).map { row("r$it") }, spill)
        assertEquals(200, window.rows.size)
        assertEquals(150, spill.count)
        assertEquals("r150", window.rows.first().id)
        assertTrue(window.hasOlder)
    }

    @Test fun olderPagesRestoreInChronologicalOrderWithoutDuplicates() {
        val spill = MemorySubagentRowSpill()
        val window = SubagentTranscriptWindow((0 until 350).map { row("r$it") }, spill)
        assertTrue(window.pageOlder())
        assertEquals(240, window.rows.size)
        assertEquals("r110", window.rows.first().id)
        assertEquals(110, spill.count)
        assertEquals(window.rows.size, window.rows.map(AgentRow::id).toSet().size)
    }

    @Test fun awayReaderCountsOnlyNewRowsAndJumpClearsCount() {
        val window = SubagentTranscriptWindow((0 until 3).map { row("r$it") })
        window.moveAway()
        window.update((0 until 5).map { row("r$it") }, running = true)
        assertEquals(2, window.unseen)
        assertFalse(window.following)
        window.jumpToEnd()
        assertEquals(0, window.unseen)
        assertTrue(window.following)
    }

    @Test fun pendingPermissionPreventsSpillingTheLiveRequest() {
        val rows = (0 until 350).map { row("r$it") } + row("ask", AgentRowKind.PERMISSION, null)
        val window = SubagentTranscriptWindow(rows)
        assertTrue(window.rows.any { it.id == "ask" })
        assertEquals(151, window.spilledRows)
    }

    @Test fun jumpMergesPendingProjectionAndDropsRetractedRows() {
        val window = SubagentTranscriptWindow((0 until 3).map { row("r$it") })
        window.moveAway()
        window.update(listOf(row("r1"), row("new")), running = true)
        assertEquals(1, window.unseen)
        val jumped = window.jumpToEnd()
        assertEquals(listOf("r1", "new"), jumped.map(AgentRow::id))
        assertEquals(0, window.unseen)
        assertTrue(window.following)
    }

    @Test fun updateWhileFollowingTrimsAndDoesNotCountExistingRows() {
        val spill = MemorySubagentRowSpill()
        val window = SubagentTranscriptWindow((0 until 290).map { row("r$it") }, spill)
        window.update((0 until 301).map { row("r$it") }, running = false)
        assertEquals(200, window.rows.size)
        assertEquals(101, spill.count)
        assertEquals(0, window.unseen)
    }

    @Test fun pagingPausesFollowingAndFiltersWithdrawnContent() {
        val all = (0 until 350).map { row("r$it") }
        val window = SubagentTranscriptWindow(all)
        assertTrue(window.pageOlder())
        assertFalse(window.following)
        window.update(all.drop(105).filter { it.id != "r125" } + row("new"), running = true)
        assertTrue(window.pageOlder())
        assertEquals("r105", window.rows.first().id)
        assertFalse(window.rows.any { it.id == "r125" || it.id == "new" })
        assertEquals(1, window.unseen)
        window.update(all.drop(105), running = false)
        assertEquals(0, window.unseen)
        window.moveToEnd()
        assertTrue(window.following)
        assertEquals(all.drop(105), window.rows)
    }

    @Test fun pagesSpanningSeveralAppendsStayInOrder() {
        val spill = MemorySubagentRowSpill()
        spill.append(listOf(row("a"), row("b")))
        spill.append(listOf(row("c")))
        assertEquals(listOf("b", "c"), spill.takePage(2).map { it.id })
        assertEquals(listOf("a"), spill.takePage(2).map { it.id })
    }
}
