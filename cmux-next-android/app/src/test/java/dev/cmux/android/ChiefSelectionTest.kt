package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.json.JSONObject

class ChiefSelectionTest {
    @Test fun togglingIsSetBasedAndIndependentOfTapOrder() {
        val once = chiefSelectionToggle(emptySet(), "b")
        val twice = chiefSelectionToggle(chiefSelectionToggle(once, "a"), "b")
        assertEquals(setOf("a"), twice)
        assertEquals(emptySet<String>(), chiefSelectionToggle(twice, "a"))
    }

    @Test fun forwardingUsesTranscriptOrderAndDropsRetractedRows() {
        val rows = listOf(ChiefBubble("old", "old", seq = 1), ChiefBubble("mine", "mine", mine = true, seq = 2),
            ChiefBubble("gone", "secret", retracted = true, seq = 3), ChiefBubble("new", "new", seq = 4))
        val draft = chiefForwardDraft(rows, setOf("new", "gone", "old"))
        assertEquals(listOf("old", "new"), draft.messages.map { it.id })
        assertEquals("old\nnew", draft.text)
        assertTrue(draft.canForward)
    }

    @Test fun attachmentSelectionIsVisibleAndCannotBeFlattened() {
        val row = ChiefBubble("file", "", files = listOf(JSONObject().put("type", "attachment").put("hash", "a")))
        val draft = chiefForwardDraft(listOf(row), setOf(row.id))
        assertEquals(1, draft.attachmentCount)
        assertFalse(draft.canForward)
        assertTrue(draft.blockedReason!!.contains("attachments"))
    }

    @Test fun emptyOrOnlyRetractedSelectionCannotForward() {
        val row = ChiefBubble("gone", "secret", retracted = true)
        assertTrue(chiefForwardDraft(listOf(row), setOf(row.id)).isEmpty)
    }

    @Test fun anAttachmentWithoutAHashStillBlocksTextOnlyForwarding() {
        val file = JSONObject().put("type", "attachment")
        val row = ChiefBubble("file", "Caption", files = listOf(file))
        assertFalse(chiefForwardDraft(listOf(row), setOf("file")).canForward)
    }
}
