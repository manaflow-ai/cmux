package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ChiefHistoryTest {
    @Test fun archiveProjectionDropsFilesQuestionsAndDelivery() {
        val source = ChiefBubble(
            id = "m1", body = "hello\n(turn failed: host:443 secret)", mine = true,
            time = "5:00 AM", stamp = "Today", seq = 4, clientId = "client",
            replyTo = "old", tapback = "👍", attachment = "content://private",
            files = listOf(JSONObject().put("hash", "digest")), delivery = "Not Delivered",
            retry = true,
        )
        assertNull(chiefHistoryEncode(source))
        val safe = source.copy(attachment = null, files = emptyList(), pendingQuestions = emptyList(), seq = 4)
        val encoded = requireNotNull(chiefHistoryEncode(safe))
        assertFalse(encoded.has("delivery"))
        assertFalse(encoded.has("files"))
        assertFalse(encoded.has("questions"))
        assertFalse(encoded.has("pendingQuestions"))
        assertFalse(encoded.getString("body").contains("host:443"))
        val decoded = requireNotNull(chiefHistoryDecode(encoded))
        assertEquals("m1", decoded.id)
        assertEquals("client", decoded.clientId)
        assertNull(decoded.delivery)
        assertTrue(decoded.files.isEmpty())
    }

    @Test fun pendingQuestionHistoryKeepsPromptAsPlainTranscriptText() {
        val pending = ChiefBubble("ask", "Pick one", seq = 8,
            pendingQuestions = listOf(ChiefQuestion(0, emptyList())))
        val encoded = requireNotNull(chiefHistoryEncode(pending))
        assertEquals("Pick one", encoded.getString("body"))
        val decoded = requireNotNull(chiefHistoryDecode(encoded))
        assertEquals("Pick one", decoded.body)
        assertTrue(decoded.pendingQuestions.isEmpty())
    }

    @Test fun pageRoundTripHandlesRetractionAndKeepsPendingQuestionText() {
        val retracted = ChiefBubble("gone", "Original body", mine = true, seq = 7, retracted = true)
        val pending = ChiefBubble(
            "ask", "Pick one", seq = 8, pendingQuestions = listOf(ChiefQuestion(0, emptyList())),
        )
        val page = ChiefHistoryPage("conversation", true, 42, listOf(retracted, pending))
        val decoded = requireNotNull(chiefHistoryPageDecode(chiefHistoryPageEncode(page)))
        assertEquals("conversation", decoded.id)
        assertEquals(2, decoded.rows.size)
        assertEquals("Message unsent", decoded.rows.first().body)
        assertEquals("Pick one", decoded.rows.last().body)
        assertTrue(decoded.rows.first().retracted)
        assertFalse(decoded.rows.last().retracted)
        assertFalse(chiefHistoryPageEncode(page).toString().contains("Original body"))
        val literal = ChiefBubble("literal", "Message unsent", seq = 8)
        val literalJson = requireNotNull(chiefHistoryEncode(literal))
        assertFalse(requireNotNull(chiefHistoryDecode(literalJson)).retracted)
    }

    @Test fun compactCountsUnicodeAndKeepsNewestRowsWithinBudget() {
        val body = "☀\n\"".repeat(12_000)
        val rows = (1L..40L).map { ChiefBubble("m$it", body, seq = it) }
        val owner = JSONObject().put("pending", "draft")
        val source = listOf(ChiefHistoryPage("primary", true, 1, rows))
        val compacted = chiefHistoryCompact(owner, "key", source)
        val kept = compacted.single().rows
        assertTrue(kept.size in 1 until rows.size)
        assertEquals(rows.takeLast(kept.size), kept)
        val bytes = JSONObject(owner.toString()).put("key", JSONArray(compacted.map(::chiefHistoryPageEncode)))
            .toString().toByteArray().size
        assertTrue(bytes <= 1_200_000)
        val full = JSONObject().put("pending", "x".repeat(1_200_000))
        assertTrue(chiefHistoryCompact(full, "key", source).isEmpty())
    }

    @Test fun compactKeepsNewestConversationAndRespectsBudget() {
        val huge = "x".repeat(64 * 1024)
        val pages = (0 until 4).map { index ->
            ChiefHistoryPage("c$index", index == 3, index.toLong(),
                (0 until 7).map { row -> ChiefBubble("$index-$row", huge, seq = row.toLong()) })
        }
        val owner = JSONObject().put("pending", JSONArray().put(JSONObject().put("body", "draft")))
        val compacted = chiefHistoryCompact(owner, chiefHistoryKey("mac"), pages)
        assertTrue(compacted.isNotEmpty())
        assertEquals("c3", compacted.last().id)
        val archive = JSONArray(compacted.map(::chiefHistoryPageEncode))
        val bytes = JSONObject(owner.toString()).put(chiefHistoryKey("mac"), archive)
            .toString().toByteArray().size
        assertTrue(bytes <= 1_200_000)
    }

    @Test fun keyIsScopedByMacAndNotConversationText() {
        assertNotEquals(chiefHistoryKey("mac-a"), chiefHistoryKey("mac-b"))
        assertTrue(chiefHistoryKey("mac-a").contains("history"))
    }
    @Test fun pageRoundTripPersistsLocalDeletesAndWriterRevision() {
        val page = ChiefHistoryPage(
            "conversation", true, 42,
            listOf(ChiefBubble("gone-1", "hidden", seq = 8), ChiefBubble("live", "kept", seq = 9)),
            deleted = setOf("gone-2", "gone-1"), revision = 17,
        )
        val json = chiefHistoryPageEncode(page)
        val decoded = requireNotNull(chiefHistoryPageDecode(json))
        assertEquals(setOf("gone-1", "gone-2"), decoded.deleted)
        assertEquals(17L, decoded.revision)
        assertEquals(listOf("live"), decoded.rows.map { it.id })
    }

    @Test fun oldDelayedWriterCannotWinAfterDeleteWriter() {
        assertTrue(chiefHistoryAcceptsRevision(4, 4))
        assertTrue(chiefHistoryAcceptsRevision(4, 5))
        assertFalse(chiefHistoryAcceptsRevision(5, 4))
    }

    @Test fun compactionRetainsTombstonesWhenRowsDoNotFit() {
        val huge = "x".repeat(64 * 1024)
        val page = ChiefHistoryPage(
            "conversation", true, 1,
            (1..40).map { ChiefBubble("m$it", huge, seq = it.toLong()) },
            deleted = setOf("deleted-before-restart"), revision = 3,
        )
        val compacted = chiefHistoryCompact(JSONObject(), "key", listOf(page))
        assertEquals(setOf("deleted-before-restart"), compacted.single().deleted)
    }

}
