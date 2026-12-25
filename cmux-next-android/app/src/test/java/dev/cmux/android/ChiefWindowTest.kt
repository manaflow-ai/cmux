package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class ChiefWindowTest {
    private fun rows(first: Long, last: Long) = (first..last).map { ChiefBubble("m$it", "Message $it", seq = it) }

    @Test fun historyRemainsBoundedWhileReaderAndPendingSendsStayPut() {
        val sending = ChiefBubble("waiting", "In flight", true, clientId = "waiting")
        val source = rows(1, 500) + sending
        val newest = chiefWindow(source, null)
        assertEquals(CHIEF_WINDOW_ROWS + 1, newest.size)
        assertEquals(301L, newest.first().seq)
        assertEquals(sending, newest.last())
        val reading = chiefWindow(source, 162)
        val after = chiefWindow(rows(1, 600) + sending, 162)
        assertEquals(reading, after)
        assertTrue(after.any { it.seq == 162L })
        assertEquals(sending, after.last())
    }

    @Test fun pagingOlderKeepsTheReaderCloseToTheNewPage() {
        val current = rows(301, 500)
        val paged = chiefWindow(rows(251, 300) + current, 302, older = true)
        assertEquals(251L, paged.first().seq)
        assertEquals(450L, paged.last().seq)
        assertEquals(CHIEF_PAGE_ROWS + 1, paged.indexOfFirst { it.seq == 302L })
        assertEquals(301L, chiefWindow(paged + rows(451, 500), null).first().seq)
    }

    @Test fun thumbShrinksOnlyAsTheReaderReachesEarlierPages() {
        val open = ChiefExtent().include(rows(451, 500))
        val first = open.thumb(451, 455)
        val extended = open.include(rows(401, 450))
        val sameVisibleRows = extended.thumb(451, 455)
        assertEquals(0f, first.start, .001f)
        assertEquals(.10f, first.endInclusive, .001f)
        assertEquals(.50f, sameVisibleRows.start, .001f)
        assertEquals(.55f, sameVisibleRows.endInclusive, .001f)
    }

    @Test fun thumbKeepsWholeReachedHistoryAfterWindowEviction() {
        val session = ChiefExtent().include(rows(1, 500))
        val before = session.thumb(305, 310)
        val after = session.include(chiefWindow(rows(1, 500), null)).thumb(305, 310)
        assertEquals(before, after)
        assertTrue(session.thumb(305, 310).start > session.thumb(101, 106).start)
        assertEquals(1f, session.thumb(496, 500).endInclusive, .001f)
        assertEquals(0f, session.thumb(1, 5).start, .001f)
    }

    @Test fun selectedWordsAreQuotedBeforeExistingDraft() {
        assertEquals("> First line\n> Next\n\nMy draft", chiefQuote(" First line\nNext ", "My draft"))
        assertEquals("Keep this", chiefQuote("   ", "Keep this"))
    }

    @Test fun cachedPagesCountOnlyTheContiguousRowsImmediatelyAboveTheReader() {
        val prior = rows(1, 127)
        assertEquals(rows(66, 115), chiefCachedOlder(prior, 116L))
        assertEquals(rows(1, 6), chiefCachedOlder(prior, 7L))
        assertEquals(emptyList<ChiefBubble>(), chiefCachedOlder(prior, 1L))
        assertNull(chiefCachedOlder(prior.filterNot { it.seq == 93L }, 116L))
        assertNull(chiefCachedOlder(prior.drop(75), 116L))
        assertNull(chiefCachedOlder(prior.reversed(), 116L))
    }

    @Test fun reconnectPreservesAdjacentHistoryButNeverBridgesAnOfflineGap() {
        val waiting = ChiefBubble("pending", "draft", mine = true)
        val previous = rows(1, 50) + waiting
        assertEquals(previous, chiefSnapshotRows(previous, rows(51, 100)))
        assertEquals(rows(1, 40) + waiting, chiefSnapshotRows(previous, rows(41, 90)))
        assertEquals(listOf(waiting), chiefSnapshotRows(previous, rows(72, 121)))
        assertEquals(listOf(waiting), chiefSnapshotRows(previous, emptyList()))
    }

    @Test fun chiefReturnKeepsTheReaderAnchorThroughAReconnectedSnapshot() {
        val before = rows(1, 120)
        val anchor = before.first { it.seq == 73L }
        val retained = chiefSnapshotRows(before, rows(121, 180))
        assertEquals(anchor, retained.first { it.seq == anchor.seq })
        assertEquals(1L, retained.first().seq)
        assertEquals(120L, retained.last().seq)
    }

    @Test fun replyPanStartsInsideTheBalloonAreaAndWithinEighteenDegrees() {
        assertFalse(chiefReplyStarts(false, 27f, 220f, 40f, 0f))
        assertTrue(chiefReplyStarts(false, 28f, 220f, 40f, 0f))
        assertTrue(chiefReplyStarts(false, 183f, 96f, 40f, 0f))
        assertFalse(chiefReplyStarts(false, 184f, 96f, 40f, 0f))
        assertTrue(chiefReplyStarts(true, -60f, 96f, 40f, 0f))
        assertFalse(chiefReplyStarts(true, 96f, 96f, 40f, 0f))
        assertFalse(chiefReplyStarts(true, 50f, 180f, -60f, 0f))
        assertFalse(chiefReplyStarts(true, 50f, 180f, 0f, 0f))
        for (sign in listOf(-1f, 1f)) {
            assertTrue(chiefReplyStarts(false, 32f, 180f, 100f, sign * 32f))
            assertFalse(chiefReplyStarts(false, 32f, 180f, 100f, sign * 33f))
        }
    }

    @Test fun horizontalBubbleGestureLocksItsFirstDirectionAfterSlop() {
        assertEquals(ChiefHorizontalOwner.UNDECIDED, chiefHorizontalOwner(8f, 0f, 12f))
        assertEquals(ChiefHorizontalOwner.LEFT, chiefHorizontalOwner(-13f, 0f, 12f))
        assertEquals(ChiefHorizontalOwner.RIGHT, chiefHorizontalOwner(13f, 0f, 12f))
        assertEquals(ChiefHorizontalOwner.UNDECIDED, chiefHorizontalOwner(20f, 21f, 12f))
    }

    @Test fun replyMotionOnlyCrossesTheCommitThresholdForDeliveredMessages() {
        assertEquals(0f, chiefReplyOffset(-40f, true), .001f)
        assertEquals(22f, chiefReplyOffset(22f, true), .001f)
        assertEquals(40f, chiefReplyOffset(40f, true), .001f)
        assertEquals(68f, chiefReplyOffset(400f, true), .001f)
        assertTrue(chiefReplyOffset(400f, false) in 0f..14f)
    }
}
