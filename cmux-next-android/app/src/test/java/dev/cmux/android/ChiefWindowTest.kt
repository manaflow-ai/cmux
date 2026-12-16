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
}
