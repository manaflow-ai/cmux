package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AgentEventJournalTest {
    private fun event(seq: Int, text: String = "Build finished", session: String = "a"): JSONObject =
        JSONObject().put("seq", seq).put("sessionId", session).put("dir", "in").put("kind", "notification")
            .put("msg", JSONObject().put("method", "session/update").put("params",
                JSONObject().put("update", JSONObject().put("sessionUpdate", "agent_message_chunk").put("text", text))))

    @Test fun acceptsOnlyThisChatOnceAndClearSurvivesReconnect() {
        val journal = AgentEventJournal("a")
        journal.record(event(1))
        journal.record(event(10, session = "other"))
        journal.record(event(2))
        journal.record(event(1))
        assertEquals(listOf(1L, 2L), journal.snapshot().events.map { it.sequence })
        journal.clear()
        journal.record(event(2))
        assertTrue(journal.snapshot().events.isEmpty())
        journal.record(event(3))
        assertEquals(3L, journal.snapshot().events.single().sequence)
    }

    @Test fun filtersOnTitleBodyAndKindAndExportsInArrivalOrder() {
        val journal = AgentEventJournal("a")
        val first = event(1, "Needle\nfirst")
        journal.record(first)
        first.remove("msg")
        journal.record(event(2))
        journal.record(event(3, "another needle"))
        val rows = journal.snapshot()
        assertEquals("session/update agent_message_chunk · seq 1", rows.events.first().title)
        assertEquals(3, rows.matching("AGENT_MESSAGE").size)
        assertEquals(3, rows.matching("NOTIFICATION").size)
        assertEquals(listOf(1, 3), rows.jsonLines("  nEEdLe ").lines().map { JSONObject(it).getInt("seq") })
        assertEquals("", rows.jsonLines("missing"))
        assertNull(rows.events.first().detail().second)
    }

    @Test fun keepsOnlyTheNewestFiveHundredAndStaysWithinFourMiB() {
        val journal = AgentEventJournal("a")
        repeat(525) { journal.record(event(it)) }
        val rows = journal.snapshot()
        assertEquals(500, rows.events.size)
        assertEquals(25, rows.dropped)
        assertEquals(25L, rows.events.first().sequence)
        journal.clear()
        val body = "z".repeat(225_000)
        repeat(20) { journal.record(event(525 + it, body)) }
        val big = journal.snapshot()
        assertTrue(big.events.sumOf { it.bytes } <= 4 * 1024 * 1024)
        assertTrue(big.dropped > 0)
        assertEquals(20, big.events.size + big.dropped)
        assertEquals(544L, big.events.last().sequence)
    }

    @Test fun cutsOversizeUtf8AndKeepsSelectableDetailAtTwentyThousandCharacters() {
        val journal = AgentEventJournal("a")
        journal.record(event(1, "🌿".repeat(70_000)))
        journal.record(event(2, "🌿".repeat(21_000)))
        val events = journal.snapshot().events
        val cut = JSONObject(events.first().line)
        assertEquals("Record exceeds 256 KiB", cut.getString("cut"))
        assertFalse(cut.has("msg"))
        val (shown, total) = events.last().detail()
        assertEquals(20_000, shown.codePointCount(0, shown.length))
        assertFalse(shown.last().isHighSurrogate())
        assertTrue(requireNotNull(total) > 20_000)
        assertFalse(JSONObject(events.last().line).has("cut"))
    }

    @Test fun privateRequestsAndImagesKeepOnlyTheEventEnvelope() {
        val journal = AgentEventJournal("a")
        journal.record(event(1, "private").put("kind", "permission_request"))
        journal.record(event(2, "private").put("kind", "elevation_decision"))
        journal.record(event(3).put("msg", JSONObject().put("nested", JSONObject().put("signature", "private"))))
        journal.record(event(4).put("msg", JSONArray().put(JSONObject().put("type", "image").put("data", "private"))))
        assertEquals(4, journal.snapshot().events.size)
        for (row in journal.snapshot().events) {
            assertFalse(row.line.contains("private"))
            assertFalse(JSONObject(row.line).has("msg"))
            assertTrue(JSONObject(row.line).has("cut"))
        }
    }
}
