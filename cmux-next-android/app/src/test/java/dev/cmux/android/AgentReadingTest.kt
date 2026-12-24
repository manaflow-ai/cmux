package dev.cmux.android

import java.io.IOException
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AgentReadingTest {
    private val reading = AgentReading(true, true, true, true, 42L)

    @Test fun hiddenPausedScrolledAndDisconnectedFacesDoNotAcknowledge() = runBlocking {
        val gate = AgentSeen()
        val calls = mutableListOf<Long>()
        listOf(
            reading.copy(visible = false),
            reading.copy(foreground = false),
            reading.copy(newest = false),
            reading.copy(online = false),
            reading.copy(sequence = -1),
        ).forEach { state -> gate.accept(state) { calls.add(it) } }
        assertTrue(calls.isEmpty())
        listOf(42L, 42L, 41L, 79L).forEach { seq -> gate.accept(reading.copy(sequence = seq)) { calls.add(it) } }
        assertEquals(listOf(42L, 79L), calls)
    }

    @Test fun disconnectionRetriesTheSameSequenceButThreeRefusalsStopReads() = runBlocking {
        val gate = AgentSeen()
        val calls = mutableListOf<Long>()
        gate.accept(reading) { calls.add(it); throw IOException() }
        for (value in 42L..46L) gate.accept(reading.copy(sequence = value)) {
            calls.add(it)
            throw AgentRefusal()
        }
        assertEquals(listOf(42L, 42L, 43L, 44L), calls)
    }

    @Test fun seekRangeStopsAtTheOldestTraversedTurn() {
        val events = (61L..120L).map { seq ->
            JSONObject().put("seq", seq).put("dir", "mux").put("kind", "user_message")
                .put("msg", JSONObject().put("turnId", "t$seq").put("text", "Turn $seq"))
        }
        val history = AgentHistory("s", AgentPage(events, 61L))
        val shown = history.rows().asReversed()
        val top = agentSeekIndex(shown.size, fraction = 0f)
        assertEquals("Turn 61", shown[top].text)
        assertTrue(history.hasEarlier)
        assertEquals(60, history.rows().size)
        assertEquals("Turn 120", shown[agentSeekIndex(shown.size, 1f)].text)
        assertEquals(-1L, AgentHistory("s", AgentPage(events, 61L), canMarkSeen = false).through)
    }

    @Test fun indicatorTraversesAllRowsAndTracksTheComposerViewport() {
        val top = AgentScrollGuide.forRows(100, 10, 90, 0f)
        val mid = AgentScrollGuide.forRows(100, 10, 45, 0f)
        val bottom = AgentScrollGuide.forRows(100, 10, 0, 0f)
        assertEquals(0f, top.fraction, .001f)
        assertEquals(.5f, mid.fraction, .001f)
        assertEquals(1f, bottom.fraction, .001f)
        assertEquals(.1f, top.extent, .001f)
        val smaller = AgentScrollGuide.forRows(100, 3, 0, 0f)
        assertEquals(.03f, smaller.extent, .001f)
        assertTrue(smaller.extent < bottom.extent)
        val indices = (0..100).map { agentSeekIndex(120, it / 100f) }
        assertEquals(indices.sortedDescending(), indices)
        assertEquals(119, indices.first())
        assertEquals(0, indices.last())
    }
}
