package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneOffset

class ChiefReplyThreadTest {
    private val root = ChiefBubble("root", "Parent")
    private val child = ChiefBubble("child", "Reply", mine = true, seq = 7, replyTo = root.id)
    private val sibling = ChiefBubble("second", "Reply 2", replyTo = root.id)
    private val nested = ChiefBubble("nested", "Reply 3", replyTo = child.id)
    private val other = ChiefBubble("other", "Unrelated")
    private val rows = listOf(root, child, other, sibling, nested)

    @Test fun replyToAChildKeepsTheWireTargetAndOnlyTheImmediateThread() {
        val target = requireNotNull(chiefReplyTarget(child.id, rows))
        assertEquals(root.id, target.rootID)
        assertEquals(child.id, ChiefDraft("Answer", null, target.id).pending().replyTo)
        assertEquals(listOf(root, child, sibling), rows.filter(target::contains))
        assertEquals(child.id, chiefReplyTarget(nested.id, rows)?.rootID)
    }

    @Test fun unloadedParentDoesNotPreventReplyingAndLoadingItDoesNotMoveTheThread() {
        val window = rows.drop(1)
        val target = requireNotNull(chiefReplyTarget(child.id, window))
        assertEquals(child.id, target.rootID)
        assertTrue(target.valid(rows.associateBy { it.id }))
        assertEquals(listOf(child, nested), rows.filter(target::contains))
    }

    @Test fun removalOrUnsendInvalidatesTheThreadWithoutKeepingTheOldBody() {
        val target = requireNotNull(chiefReplyTarget(child.id, rows))
        for (id in listOf(root.id, child.id)) {
            assertFalse(target.valid(rows.filterNot { it.id == id }.associateBy { it.id }))
            val unsent = rows.map { if (it.id == id) it.copy(retracted = true) else it }
            assertFalse(target.valid(unsent.associateBy { it.id }))
            assertNull(chiefReplyTarget(child.id, unsent))
        }
    }

    @Test fun consecutiveRepliesNeverRepeatTheInlineQuote() {
        val indexed = rows.associateBy { it.id }
        assertNull(chiefInlineQuote(child, root, indexed))
        assertNull(chiefInlineQuote(sibling, child, indexed))
        assertEquals("Parent", chiefInlineQuote(sibling, other, indexed))
    }

    @Test fun theReviewSceneUsesTheSameThreadAsASwipeOnTheBuildResult() {
        val samples = ChiefSamples.thread("chief-reply")
        val target = requireNotNull(chiefReplyTarget("finished", samples))
        val thread = samples.filter(target::contains)
        assertEquals(listOf("finished", "thanks"), thread.map { it.id })
        assertTrue(chiefShouldShowRead(thread.last(), thread.last(), 7))
        assertEquals("Today 5:54 AM", chiefReplyHeading(thread.first()))
    }

    @Test fun theHeadingUsesTheRootCalendarDay() {
        val row = root.copy(time = "11:50 PM", createdAtMs = Instant.parse("2026-12-15T23:50:00Z").toEpochMilli())
        assertEquals("Yesterday 11:50 PM", chiefReplyHeading(row, ZoneOffset.UTC, LocalDate.of(2026, 12, 16)))
        assertNull(chiefReplyHeading(root))
    }
}
