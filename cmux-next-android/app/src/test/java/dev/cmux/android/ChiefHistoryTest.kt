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

    @Test fun pageRoundTripHandlesRetractionAndDropsPendingQuestion() {
        val retracted = ChiefBubble("gone", "Message unsent", mine = true, seq = 7)
        val pending = ChiefBubble(
            "ask", "Pick one", pendingQuestions = listOf(ChiefQuestion(0, emptyList())),
        )
        val page = ChiefHistoryPage("conversation", true, 42, listOf(retracted, pending))
        val decoded = requireNotNull(chiefHistoryPageDecode(chiefHistoryPageEncode(page)))
        assertEquals("conversation", decoded.id)
        assertEquals(1, decoded.rows.size)
        assertEquals("Message unsent", decoded.rows.single().body)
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
}
