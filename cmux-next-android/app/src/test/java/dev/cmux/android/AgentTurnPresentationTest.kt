package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AgentTurnPresentationTest {
    private val prompt = AgentRow("p", AgentRowKind.PROMPT, "Check my changes", turnId = "t")
    private val answer = AgentRow("a", AgentRowKind.RESPONSE, "Done", turnId = "t", duration = "2.0s")
    private fun edit(id: String, path: String) = AgentRow(
        id, AgentRowKind.EDIT, path, detail = "-old\n+$id", inserted = 1, removed = 1, turnId = "t",
    )

    @Test fun oneCardPerTurnKeepsFirstPathOrderAndAllSnippets() {
        val input = listOf(prompt, edit("e1", "a/name.kt"), edit("e2", "b/name.kt"), edit("e3", "a/name.kt"), answer)
        val view = agentTurnPresentation(input)
        assertEquals(listOf("p", "a", "e3"), view.rows.map { it.id })
        assertEquals(5, input.size)
        assertSame(prompt, view.rows.first())
        assertEquals(listOf("2.0s"), view.rows.mapNotNull { it.duration })
        assertEquals("2.0s", view.rows.last().duration)
        assertSame(answer, view.answers["e3"])
        val files = view.files.getValue("e3")
        assertEquals(listOf("a/name.kt", "b/name.kt"), files.map { it.text })
        assertEquals("-old\n+e1\n \n-old\n+e3", files.first().detail)
        assertEquals(3, files.sumOf { it.inserted })
        assertEquals(3, files.sumOf { it.removed })
        assertSame(prompt, view.retryPrompt)
        assertEquals("e3", view.retryFooter)
    }

    @Test fun samePathOnDifferentTurnsNeverCollapsesAndFindUsesTheRenderedOrder() {
        val input = listOf(prompt, edit("one", "same.kt"), answer,
            prompt.copy(id = "p2", turnId = "u"), edit("two", "same.kt").copy(turnId = "u"),
            answer.copy(id = "a2", turnId = "u"))
        val view = agentTurnPresentation(input)
        assertEquals(setOf("one", "two"), view.files.keys)
        assertEquals("two", view.retryFooter)
        assertEquals("p2", view.retryPrompt?.id)
        assertEquals(listOf("a", "a2"), agentHits(view.rows, "done").map { it.row })
        assertEquals(listOf("p", "a", "one", "p2", "a2", "two"), view.rows.map { it.id })
    }

    @Test fun toolOnlyCompletionRetainsRepeatedPathBlocksAndNeedsNoTimingFields() {
        val records = AgentRecords()
        fun append(json: String) = records.append(JSONObject(json))
        append("""{"dir":"mux","kind":"user_message","msg":{"turnId":"t","text":"edit"}}""")
        append("""{"dir":"mux","kind":"turn_started","msg":{"turnId":"t"}}""")
        append("""{"dir":"in","msg":{"params":{"update":{"sessionUpdate":"tool_call","toolCallId":"e","content":[
            {"type":"diff","path":"A.kt","oldText":"one","newText":"two"},
            {"type":"diff","path":"A.kt","oldText":"three","newText":"four"},
            {"type":"diff","path":"B.kt","newText":"other"}
        ]}}}}""")
        assertNull(agentTurnPresentation(records.rows).retryFooter)
        append("""{"dir":"mux","kind":"turn_result","msg":{"turnId":"t","status":"completed"}}""")
        val view = agentTurnPresentation(records.rows)
        val files = view.files.getValue(requireNotNull(view.retryFooter))
        assertEquals(listOf("A.kt", "B.kt"), files.map { it.text })
        assertEquals(2, files.first().removed)
        assertEquals(2, files.first().inserted)
        assertTrue(view.rows.last().turnCompleted)
        assertNull(view.rows.last().duration)
        assertEquals(1, view.rows.count { it.turnCompleted })
    }

    @Test fun retryRequiresACurrentPersonalAnswer() {
        val view = agentTurnPresentation(listOf(prompt, answer.copy(turnCompleted = true, duration = null)))
        assertEquals("a", view.retryFooter)
        assertSame(prompt, view.retryPrompt)
        for (rows in listOf(
            listOf(answer),
            listOf(prompt, answer.copy(duration = null)),
            listOf(prompt, answer, AgentRow("f", AgentRowKind.FAILED, "Failed", turnId = "t")),
            listOf(prompt, answer, AgentRow("notice", AgentRowKind.NOTICE, "Stopped")),
            listOf(prompt, answer, AgentExamples.question),
            listOf(prompt, answer, AgentExamples.permission),
            listOf(prompt, answer, prompt.copy(id = "next", turnId = "u")),
            listOf(prompt.copy(sender = "Another agent"), answer),
            listOf(prompt.copy(chief = true), answer),
        )) assertNull(agentTurnPresentation(rows).retryFooter)
    }

    @Test fun retryNeverDropsUnavailableAttachmentsOrTreatsNamesAsPaths() {
        val attached = prompt.copy(attachments = listOf("notes.txt"), attachmentPaths = listOf("/work/notes.txt"))
        assertTrue(canReplayAgentPrompt(attached))
        assertTrue(canReplayAgentPrompt(attached.copy(text = "")))
        assertFalse(canReplayAgentPrompt(attached.copy(attachmentPaths = listOf("notes.txt"))))
        assertFalse(canReplayAgentPrompt(attached.copy(attachmentPaths = emptyList())))
        assertFalse(canReplayAgentPrompt(attached.copy(recordedImages = listOf(AgentRecordedImage(0, "id", "picture")))))
        assertTrue(canReplayAgentPrompt(attached, demoFiles = 1))
        assertFalse(canReplayAgentPrompt(attached, demoFiles = 0))
        assertFalse(canReplayAgentPrompt(prompt.copy(sender = "Chief")))
    }

    @Test fun idleDemoRetainsItsLastRowKeyAndWaitingDemoOffersNoRetry() {
        val idle = agentTurnPresentation(AgentExamples.rows("agent-markdown"))
        assertEquals("report-file", idle.retryFooter)
        assertEquals("report", idle.retryPrompt?.id)
        assertEquals("report-answer", idle.answers["report-file"]?.id)
        assertNull(agentTurnPresentation(AgentExamples.rows("agent")).retryPrompt)
        val long = agentTurnPresentation(AgentExamples.rows("agent-long").takeLast(40))
        assertEquals(40, long.rows.size)
        assertEquals("80-report-file", long.retryFooter)
    }
}
