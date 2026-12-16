package dev.cmux.android

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import org.junit.Assert.*
import org.junit.Test

class AgentTranscriptTest {
    @Test
    fun answersRequireEveryItemAndKeepOptionOrder() {
        val items = AgentExamples.questions
        val first = AgentAnswer().toggle(items[0], "webrtc")
        val answers = mapOf("default" to first)
        assertEquals(1, items.nextUnanswered(0, answers))
        val second = AgentAnswer().toggle(items[1], "debug").toggle(items[1], "connection")
        assertEquals(listOf("Settings → Connection", "Debug menu only"), second.labels(items[1]))
        assertNull(items.nextUnanswered(1, answers + ("surfaces" to second)))
        assertEquals(listOf("Settings → Connection"), second.toggle(items[1], "debug").labels(items[1]))
    }

    @Test
    fun customSingleAnswerReplacesChoiceAndDoesNotAcceptBlank() {
        val question = AgentExamples.questions.first()
        val single = AgentAnswer().toggle(question, "webrtc").custom(question, "  Wi-Fi only ")
        assertTrue(single.choices.isEmpty())
        assertEquals(listOf("Wi-Fi only"), single.labels(question))
        assertEquals(emptyList<String>(), single.custom(question, " ").labels(question))
        assertEquals("", single.toggle(question, "wireguard").other)
        assertEquals(single, single.toggle(question, "stale-id"))
        assertEquals(single, single.custom(question.copy(allowsOther = false), "unsupported"))
    }

    @Test
    fun chatSearchCountsNonOverlappingMatchesInVisibleTextOnly() {
        val rows = listOf(
            AgentRow("a", AgentRowKind.PROMPT, "Résumé résumé"),
            AgentRow("b", AgentRowKind.TOOL, "resume"),
            AgentRow("c", AgentRowKind.RESPONSE, "Resume"),
        )
        assertEquals(listOf("a", "a", "c"), agentHits(rows, " resumé ").map { it.row })
        assertTrue(agentHits(rows, " ").isEmpty())
        assertTrue(agentHits(rows, "\u0301").isEmpty())
        assertEquals(1, agentHits(listOf(AgentRow("d", AgentRowKind.PROMPT, "aaa")), "aa").size)
    }

    @Test
    fun pendingRequestsIgnoreStaleAnswersAndStopRetainsWaitingDrafts() {
        val sample = AgentDemoSession("agent-permission", CoroutineScope(Dispatchers.Unconfined))
        val request = requireNotNull(sample.pending)
        sample.resolve(request.copy(id = "different-id"), "Denied")
        assertEquals(request, sample.pending)
        sample.send(AgentDraft("one"))
        sample.send(AgentDraft("two"))
        sample.move(1, -1)
        assertEquals(listOf("two", "one"), sample.queue.map { it.text })
        sample.stop()
        assertFalse(sample.busy)
        assertNull(sample.pending)
        assertEquals(2, sample.queue.size)
        sample.resume()
        assertTrue(sample.busy)
        assertEquals("one", sample.queue.single().text)
    }

    @Test
    fun allDemoRoutesHaveStableUniqueKeys() {
        listOf("agent", "agent-long", "agent-permission", "agent-tools", "agent-subagent").forEach { scene ->
            val rows = AgentExamples.rows(scene)
            assertTrue(rows.isNotEmpty())
            assertEquals(rows.size, rows.map { it.id }.toSet().size)
        }
    }
}
