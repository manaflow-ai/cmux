package dev.cmux.android

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AgentTranscriptTest {
    @Test
    fun incomingDemoReplaysThreeCompleteAgentTurnsBeforeThePhotoPrompt() {
        val rows = AgentExamples.rows("agent-incoming")
        assertEquals(7, rows.size)
        for (index in 0..2) {
            val prompt = rows[2 * index]
            val answer = rows[2 * index + 1]
            assertEquals(AgentRowKind.PROMPT, prompt.kind)
            assertTrue(prompt.attachments.isEmpty())
            assertTrue(prompt.attachmentPaths.isEmpty())
            assertNull(prompt.promptImage)
            assertFalse(prompt.text.contains("[end of message"))
            assertEquals(AgentRowKind.RESPONSE, answer.kind)
            assertEquals(prompt.turnId, answer.turnId)
            assertEquals("8.0s", answer.duration)
        }
        assertEquals("build-box/lane-3", rows[0].sender)
        assertTrue(rows.first().text.startsWith("**#36125 is green**"))
        assertEquals("Noted: #36125 lands once its base-only reds are confirmed.", rows[1].text)
        assertEquals(listOf(
            "build-box/lane-3" to "Rebased on `feat-cmux-next`; CI is running.",
            "coordinator" to "Take the iOS half next; the parser is shared.",
            "studio-mac/codex-1" to "**Review:** SHIP at `64d6b1b`.",
        ), rows[2].incomingParts)
        assertEquals("Taking the iOS half; the review's SHIP is at the head.", rows[3].text)
        assertEquals("Chief", rows.single { it.chief }.sender)
        assertEquals("Please rebase **#36125** on `feat-cmux-next` and post the exact-head build.", rows[4].text)
        assertEquals("Rebasing now; I'll post the build when it is green.", rows[5].text)
        assertNull(rows.last().sender)
        assertEquals(listOf("connection-settings.png"), rows.last().attachments)
        assertEquals("image/png", rows.last().promptImage?.mimeType)
        assertTrue(rows.last().attachmentPaths.isEmpty())
    }

    @Test
    fun onlyStampedAgentAndSessionMessagesGetChiefAttribution() {
        fun isChief(kind: String, id: String, from: String = "source"): Boolean {
            val records = AgentRecords()
            val provenance = JSONObject().put("kind", kind).put("fromName", "Chief")
                .put("fromChief", id).put("from", from)
            val msg = JSONObject().put("turnId", "example").put("text", "Hello")
                .put("_meta", JSONObject().put("provenance", provenance))
            records.append(JSONObject().put("dir", "mux").put("kind", "user_message").put("msg", msg))
            return records.rows.single().chief
        }
        assertTrue(isChief("session_message", "agent_mux"))
        assertTrue(isChief("agent_message", "agent_a-B_123"))
        for (kind in listOf("person_message", "task_result", "unverified", "agent_message_extra")) {
            assertFalse(isChief(kind, "agent_mux"))
        }
        assertFalse(isChief("session_message", "agent_mux", ""))
        for (id in listOf("", "Chief", "agent_", "agent_bad.", "agent_" + "a".repeat(59))) {
            assertFalse(isChief("agent_message", id))
        }
    }

    @Test
    fun incomingHeaderTagsDoNotRepeatClaimsAndKeepEditedOrUnverifiedState() {
        fun row(provenance: JSONObject, text: String = "hello"): AgentRow {
            val records = AgentRecords()
            records.append(JSONObject().put("dir", "mux").put("kind", "user_message").put("at", 1L)
                .put("msg", JSONObject().put("turnId", "t").put("promptId", "p").put("text", text)
                    .put("_meta", JSONObject().put("provenance", provenance))))
            return records.rows.single()
        }
        val named = row(JSONObject().put("kind", "agent_message").put("from", "fromAgent")
            .put("fromName", "lane-a").put("editedBy", JSONObject().put("actor", "owner")))
        assertEquals("lane-a", named.sender)
        assertFalse(named.incomingUnverified)
        assertTrue(named.incomingEdited)
        val chief = row(JSONObject().put("kind", "session_message").put("from", "acp:chief")
            .put("fromName", "Ops Chief").put("fromChief", "agent_ops"))
        assertTrue(chief.chief)
        val unverified = row(JSONObject().put("kind", "unverified"), "[coord-deputy] merged the fix")
        assertEquals("coord-deputy", unverified.sender)
        assertEquals("merged the fix", unverified.text)
        assertTrue(unverified.incomingUnverified)
        fun claim(words: String) = row(JSONObject().put("kind", "unverified"), words)
        listOf("[someone!] keep this", "[Avery] hello", "[Request interrupted] pending", "[lane-a]  ").forEach { message ->
            val card = claim(message)
            assertEquals("Unverified sender", card.sender)
            assertEquals(message.trim(), card.text)
            assertFalse(card.chief)
            assertTrue(card.incomingUnverified)
        }
        assertEquals("Ops · Build", claim("[from Ops › Build] hello").sender)
        assertEquals("build/lane-3", claim("From build/lane-3: hello").sender)
        val source = JSONObject().put("kind", "session_message").put("from", "studio/lane-a")
        assertEquals("studio/lane-a", row(source, "[lane-a] go").sender)
        assertEquals("go", row(source, "[lane-a] go").text)
        val person = row(JSONObject().put("kind", "person_message"), "[lane-a] hello")
        assertNull(person.sender)
        assertEquals("[lane-a] hello", person.text)
    }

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
        listOf("agent", "agent-long", "agent-permission", "agent-tools", "agent-subagent", "agent-incoming").forEach { scene ->
            val rows = AgentExamples.rows(scene)
            assertTrue(rows.isNotEmpty())
            assertEquals(rows.size, rows.map { it.id }.toSet().size)
        }
    }
}
