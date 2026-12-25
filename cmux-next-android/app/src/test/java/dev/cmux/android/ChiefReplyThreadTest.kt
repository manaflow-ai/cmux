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

    @Test fun replyToAChildKeepsTheWireTargetAndShowsTheReply() {
        val target = requireNotNull(chiefReplyTarget(child.id, rows))
        assertEquals(root.id, target.rootID)
        assertEquals(child.id, ChiefDraft("Answer", null, target.id).pending().replyTo)
        assertEquals(listOf(root, child, sibling, nested), rows.thread(target))
        assertEquals(root.id, chiefReplyTarget(nested.id, rows)?.rootID)
    }

    @Test fun deepRepliesKeepTheOldestLoadedRootAndExcludeOtherConversations() {
        val leaf = ChiefBubble("leaf", "Last", replyTo = nested.id)
        val window = rows.drop(1) + leaf + ChiefBubble("outside", "Other", replyTo = other.id)
        val target = requireNotNull(chiefReplyTarget(leaf.id, window))
        assertEquals(child.id, target.rootID)
        assertEquals(listOf(child, nested, leaf), window.thread(target))
        assertEquals(root.id, chiefReplyTarget(leaf.id, rows + leaf)?.rootID)
    }

    @Test fun losingAnIntermediateReplyInvalidatesTheOpenThread() {
        val target = requireNotNull(chiefReplyTarget(nested.id, rows))
        val indexed = rows.associateBy { it.id }
        assertTrue(target.valid(indexed))
        assertFalse(target.valid(indexed - child.id))
        assertFalse(target.valid(indexed + (child.id to child.copy(retracted = true))))
        assertFalse(target.valid(indexed + (child.id to child.copy(replyTo = other.id))))
    }

    @Test fun circularRepliesDoNotJoinAnotherThreadOrLoop() {
        val cyclic = listOf(root.copy(replyTo = child.id), child, other)
        val target = requireNotNull(chiefReplyTarget(child.id, cyclic))
        assertEquals(child.id, target.rootID)
        assertEquals(listOf(other), cyclic.thread(requireNotNull(chiefReplyTarget(other.id, cyclic))))
    }

    private fun List<ChiefBubble>.thread(target: ChiefReplyTarget): List<ChiefBubble> {
        val indexed = associateBy { it.id }
        return filter { target.contains(it, indexed) }
    }

    @Test fun unloadedParentDoesNotPreventReplyingAndLoadingItDoesNotMoveTheThread() {
        val window = rows.drop(1)
        val target = requireNotNull(chiefReplyTarget(child.id, window))
        assertEquals(child.id, target.rootID)
        assertTrue(target.valid(rows.associateBy { it.id }))
        assertEquals(listOf(child, nested), rows.thread(target))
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
        assertEquals(root, chiefInlineQuote(sibling, other, indexed))
        assertNull(chiefInlineQuote(nested, sibling, indexed))
        assertEquals(root, chiefInlineQuote(nested, other, indexed))
        assertNull(chiefInlineQuote(nested, other, indexed - root.id))
        assertNull(chiefInlineQuote(nested, other, indexed + (root.id to root.copy(retracted = true))))
        assertNull(chiefInlineQuote(nested, other, indexed + (root.id to root.copy(replyTo = child.id))))
    }

    @Test fun replyCountIncludesNestedAnswersAndExcludesOtherThreads() {
        val outside = ChiefBubble("outside", "Elsewhere", replyTo = other.id, seq = 10)
        val removed = sibling.copy(id = "unsent", retracted = true, seq = 11)
        val notice = sibling.copy(id = "notice", isNotice = true, seq = 12)
        val thread = listOf(root, child, other, sibling.copy(seq = 8), nested.copy(seq = 9))
        val transcript = thread + listOf(outside, removed, notice)
        fun count(rows: List<ChiefBubble>) = chiefReplyCounts(rows.associateBy { it.id })
        assertEquals(mapOf(root.id to 1), count(listOf(root, other, child)))
        assertEquals(mapOf(root.id to 3, other.id to 1), count(transcript))
        assertEquals(2, count(transcript.filterNot { it.id == nested.id })[root.id])
        assertTrue(count(listOf(child, nested)).isEmpty())
        assertTrue(count(listOf(child.copy(replyTo = nested.id), nested)).isEmpty())
    }

    @Test fun theReviewSceneUsesTheSameThreadAsASwipeOnTheBuildResult() {
        val samples = ChiefSamples.thread("chief-reply")
        val target = requireNotNull(chiefReplyTarget("finished", samples))
        val thread = samples.thread(target)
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
