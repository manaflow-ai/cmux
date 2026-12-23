package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class WorkspacePullRefreshTest {
    @Test fun cachedRowsKeepTheirIdentityAndReaderWhileRefreshing() {
        val rows = WorkspaceDemo.items.take(8)
        val current = WsSection("current", "Recent", rows)
        val pull = WorkspacePull()
        val reader = rows[4].listKey
        assertEquals(5, workspaceReaderIndex(listOf(current), emptySet(), reader))
        pull.drag(192f) {}
        pull.release { fail("Refresh should not invoke search") }
        for (elapsed in 0L..2300L step 16L) {
            pull.advance(elapsed, loading = elapsed < 1300L)
            val page = workspaceInbox(true, pull.armed, false, false, true, false, false)
            assertEquals(WorkspaceInbox.Rows, page)
            assertEquals(5, workspaceReaderIndex(listOf(current), emptySet(), reader))
        }
        assertEquals(WorkspacePullFrame(), pull.frame)
    }

    @Test fun wheelSettlesAboveTheFirstRowThenEasesOutAfterTheMinimumHold() {
        val pull = WorkspacePull()
        var refreshes = 0
        pull.drag(198f) { refreshes++ }
        pull.release { fail("search") }
        var previous = pull.frame.gap
        for (elapsed in 0L..980L step 5L) {
            pull.advance(elapsed, loading = false)
            val frame = pull.frame
            assertTrue("No jump at $elapsed", frame.gap <= previous + .01f)
            assertTrue("Wheel never covers content", frame.centerY + frame.diameter / 2 <= frame.gap)
            if (elapsed in 520L..700L) {
                assertEquals(60f, frame.gap, .6f)
                assertEquals(30f, frame.centerY, .01f)
                assertEquals(30f, frame.diameter, .01f)
            }
            if (elapsed == 840L) assertEquals(30f, frame.gap, .01f)
            previous = frame.gap
        }
        assertEquals(1, refreshes)
        assertFalse(pull.armed)
        assertEquals(WorkspacePullFrame(), pull.frame)
    }

    @Test fun anUnansweredPullEndsAtTwoSecondsAndLateCompletionCannotRestartIt() {
        val pull = WorkspacePull()
        var reads = 0
        pull.drag(186f) { reads++ }
        repeat(20) { pull.drag(2f) { reads++ } }
        pull.release {}
        pull.advance(1999, loading = true)
        assertTrue(pull.armed)
        assertEquals(60f, pull.frame.gap, .01f)
        assertFalse(pull.accessibleRefresh { reads++ })
        pull.advance(2140, loading = true)
        assertEquals(30f, pull.frame.gap, .01f)
        pull.advance(2280, loading = true)
        assertFalse(pull.armed)
        assertEquals(WorkspacePullFrame(), pull.frame)
        pull.advance(9000, loading = false)
        assertEquals(WorkspacePullFrame(), pull.frame)
        assertEquals(1, reads)
        assertTrue(pull.accessibleRefresh { reads++ })
        assertEquals(2, reads)
    }

    @Test fun onlyTheWheelTicksFillBeforeArmingAndCancellationLeavesNoSlot() {
        val pull = WorkspacePull()
        var actions = 0
        var searches = 0
        pull.drag(12f) { actions++ }
        assertEquals(0, pull.frame.ticks)
        pull.drag(1f) { actions++ }
        assertEquals(1, pull.frame.ticks)
        pull.drag(137f) { actions++ }
        assertEquals(8, pull.frame.ticks)
        pull.drag(35f) { actions++ }
        assertFalse(pull.armed)
        pull.release { searches++ }
        assertEquals(0, actions)
        assertEquals(1, searches)
        assertEquals(WorkspacePullFrame(), pull.frame)
        pull.drag(48f) { actions++ }
        pull.drag(-100f) { actions++ }
        pull.release { searches++ }
        assertEquals(1, searches)
        assertEquals(WorkspacePullFrame(), pull.frame)
    }
}
