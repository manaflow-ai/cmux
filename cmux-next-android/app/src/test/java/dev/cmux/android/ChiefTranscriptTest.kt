package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ChiefTranscriptTest {
    @Test fun demoReceiptIsDatedAndOnlyNewestOutgoingRowShowsRead() {
        val old = ChiefBubble("old", "old", mine = true, seq = 7, clientId = "old")
        val latest = ChiefBubble("latest", "Status?", mine = true, seq = 9, clientId = "latest")
        val marked = chiefDemoMarkRead(listOf(old, latest), "latest", "5:56 AM")
        assertNull(marked.first().readAt)
        assertEquals("5:56 AM", marked.last().readAt)
        assertTrue(chiefShouldShowRead(marked.last(), marked.last(), 0))
        assertFalse(chiefShouldShowRead(marked.first(), marked.last(), 99))
    }

    @Test fun liveReceiptUsesUndatedRustCursor() {
        val row = ChiefBubble("live", "Status?", mine = true, seq = 9)
        assertTrue(chiefShouldShowRead(row, row, 9))
        assertNull(row.readAt)
    }

    @Test fun ownerSelectsOldestChiefAndRequiresBothParticipants() {
        fun summary(id: String, date: String, participant: String = "agent_mux") = JSONObject()
            .put("id", id).put("created_at", date).put("participants", JSONArray()
                .put(JSONObject().put("id", participant)).put(JSONObject().put("id", "user_local")))
        val inbox = JSONArray().put(summary("other", "2025", "agent_other"))
            .put(summary("newer", "2027")).put(summary("b", "2026")).put(summary("a", "2026"))
        assertEquals("a", chiefId(inbox))
        assertNull(chiefId(JSONArray().put(summary("other", "2025", "agent_other"))))
    }

    @Test fun commandRankingAndCursorFollowSlashRules() {
        val skills = listOf(
            ChiefSkill("details", "Review tools"),
            ChiefSkill("codereview", "Inline comments"),
            ChiefSkill("git-review", "Check a patch"),
            ChiefSkill("review", "See changes"),
        )
        assertEquals(skills.reversed(), chiefSkills("/rev text", 4, skills))
        assertTrue(chiefSkills("/tmp/path", 3, skills).isEmpty())
        assertTrue(chiefSkills("/review text", 10, skills).isEmpty())
        assertTrue(chiefSkills("review", 3, skills).isEmpty())
    }

    @Test fun agreementDoesNotCarryAcrossProviders() {
        val local = ChiefEngine("claude")
        val second = ChiefEngine("codex")
        assertNotEquals(local.consentKey, second.consentKey)
        assertTrue(second.providerLabel.contains("OpenAI"))
        assertTrue(second.providerLabel.contains("Anthropic"))
        assertNotEquals(ChiefEngine().consentKey, ChiefEngine("custom").consentKey)
        assertNotEquals(local.consentKey, local.copy(classifier = "gemini").consentKey)
        assertFalse(local.copy(classifier = "custom").providerLabel.contains("Anthropic"))
    }

    @Test fun uncommittedAttachmentsNeverSendTextAlone() {
        val draft = ChiefDraft("Please review", "content://selection", "parent")
        assertTrue(runCatching { draft.operation(null) }.isFailure)
        val file = JSONObject().put("type", "attachment").put("hash", "digest")
        val first = draft.operation(file)
        assertEquals(draft.client, first.getString("client_msg_id"))
        assertEquals(first.getString("client_msg_id"), draft.operation(file).getString("client_msg_id"))
        assertEquals("parent", first.getJSONObject("reply_to").getString("message_id"))
        assertEquals("attachment", first.getJSONArray("parts").getJSONObject(0).getString("type"))
        assertEquals("Please review", first.getJSONArray("parts").getJSONObject(1).getString("text"))
        assertTrue(runCatching { ChiefDraft(" ", null, null).operation(null) }.isFailure)
    }

    @Test fun multiPhotoDraftPreservesPickerOrderAndWireParts() {
        val draft = ChiefDraft(
            "Compare these",
            "content://photos/one",
            null,
            uris = listOf("content://photos/one", "content://photos/two", "content://photos/one"),
        )
        val first = JSONObject().put("type", "attachment").put("hash", "a")
        val second = JSONObject().put("type", "attachment").put("hash", "b")
        val operation = draft.operation(first, listOf(second))
        val parts = operation.getJSONArray("parts")
        assertEquals(3, parts.length())
        assertEquals("a", parts.getJSONObject(0).getString("hash"))
        assertEquals("b", parts.getJSONObject(1).getString("hash"))
        assertEquals("Compare these", parts.getJSONObject(2).getString("text"))
        assertEquals(listOf("content://photos/one", "content://photos/two"), draft.localUris)
    }

    @Test fun multiPhotoPendingRoundTripKeepsAllLocalUris() {
        val draft = ChiefDraft(
            "two photos", "content://photos/one", null,
            uris = listOf("content://photos/one", "content://photos/two"),
        )
        val restored = requireNotNull(ChiefPending.read(ChiefPending(draft, "provider", false).encode()))
        assertEquals(draft.localUris, restored.draft.localUris)
        assertEquals(draft.text, restored.draft.text)
        assertEquals(draft.localUris, draft.pending().localAttachments)
    }

    @Test fun retractedMessagesCannotRevealTheirBodiesOrFiles() {
        val input = JSONObject("""{
            "id": "m1", "seq": 9, "author": "user_local", "client_msg_id": "abc",
            "parts": [{"type":"text","text":"hello"}, {"type":"attachment","hash":"digest"}],
            "reactions": [{"kind":{"tapback":"like"}}], "reply_to":{"message_id":"p"}
        }""")
        val bubble = requireNotNull(chiefBubble(input))
        assertTrue(bubble.mine)
        assertEquals("abc", bubble.clientId)
        assertEquals("hello", bubble.body)
        assertEquals("👍", bubble.tapback)
        assertEquals("p", bubble.replyTo)
        assertEquals(1, bubble.files.size)
        val recalled = requireNotNull(chiefBubble(input.put("retracted_at", "2026-01-01T12:00Z")))
        assertFalse(recalled.body.contains("hello"))
        assertTrue(recalled.files.isEmpty())
        assertNull(chiefBubble(JSONObject()))
    }

    @Test fun pendingRoundTripKeepsIdentityTargetAndTime() {
        val draft = ChiefDraft("hello", "content://picked/media", "reply-id")
        val entry = ChiefPending(draft, ChiefEngine("codex").consentKey, false, 12345)
        assertEquals(entry, ChiefPending.read(JSONObject(entry.encode().toString())))
        assertEquals(entry.copy(failed = true), ChiefPending.read(entry.copy(failed = true).encode()))
        assertTrue(requireNotNull(ChiefPending.read(entry.encode().put("sent_at", 0))).failed)
        assertNull(ChiefPending.read(entry.encode().put("provider", "")))
        assertNull(ChiefPending.read(entry.encode().put("client", "")))
        assertNull(ChiefPending.read(entry.encode().put("uri", "")))
        assertNull(ChiefPending.read(entry.encode().put("body", JSONObject.NULL)))
        val plain = ChiefPending(ChiefDraft("hello", null, null), "provider", false)
        assertEquals(plain, ChiefPending.read(plain.encode()))
    }

    @Test fun engineSwitchDoesNotRetainAgreementForUnnamedService() {
        val named = ChiefEngine("codex")
        val mixed = ChiefEngine("codex", classifier = "custom")
        assertTrue(named.consentScope.containsAll(ChiefEngine("claude").consentScope))
        assertTrue(named.consentScope.intersect(mixed.consentScope).isEmpty())
        assertFalse(mixed.providerLabel.contains("OpenAI"))
        assertEquals("C", chiefAvatar("cat.PNG"))
        assertEquals("C", chiefAvatar("../profile"))
        assertEquals("C", chiefAvatar("x\\profile"))
        assertEquals("AZ", chiefAvatar(" AZ Team "))
        assertEquals("🍋", chiefAvatar("🍋"))
    }

    @Test fun harnessFailuresDoNotExposeMachineDetails() {
        val reason = "diagnostic.example:443"
        assertFalse(safeChiefBody("(turn failed on model: $reason)").contains(reason))
        assertFalse(safeChiefBody("  (turn refused: $reason)").contains(reason))
        val partial = safeChiefBody("Started.\n\n(turn failed: $reason\nmore)")
        assertTrue(partial.startsWith("Started."))
        assertFalse(partial.contains(reason))
        assertFalse(partial.contains("more"))
        assertEquals("No turn failed.", safeChiefBody("No turn failed."))
    }

    private fun questionPart() = JSONObject("""{
        "type":"question", "session":"s", "state":{"kind":"pending"},
        "items":[{"id":"a","prompt":"Pick a target","allows_other":false,
          "options":[{"id":"mobile","label":"Mobile"},{"id":"desktop","label":"Desktop"}]}]
    }""")

    @Test fun chiefPromptsAreMessageTextInWireOrderAcrossStates() {
        val pending = questionPart()
        pending.getJSONArray("items").put(JSONObject().put("id", "b").put("prompt", "Which team?"))
        val parts = JSONArray().put(JSONObject().put("type", "work"))
            .put(JSONObject().put("type", "question").put("items", JSONArray()))
            .put(pending)
            .put(JSONObject().put("type", "text").put("text", "One more thing."))
            .put(JSONObject().put("type", "work").put("preview", "Checked").put("status", "done"))
        val message = JSONObject().put("id", "msg").put("author", "agent_mux").put("seq", 5).put("parts", parts)
        for (state in listOf("pending", "answered", "cancelled")) {
            pending.getJSONObject("state").put("kind", state)
            val row = requireNotNull(chiefBubble(message))
            assertEquals("Working (running)\nPick a target\nWhich team?\nOne more thing.\nChecked (done)", row.body)
            assertEquals(if (state == "pending") listOf(2) else emptyList<Int>(), row.pendingQuestions.map { it.index })
            val cached = requireNotNull(chiefHistoryDecode(requireNotNull(chiefHistoryEncode(row))))
            assertEquals(row.body, cached.body)
            assertTrue(cached.pendingQuestions.isEmpty())
            assertEquals("message.send", ChiefDraft("Mobile", null, row.id).operation(null).getString("kind"))
        }
    }

    @Test fun galleryUsesTheLiveQuestionProjection() {
        val row = ChiefSamples.thread("chief-question").last()
        assertEquals("Allow Claude in cmux to run cargo test -p cmux-mobile-link?", row.body)
        assertEquals(row.body, row.pendingQuestions.single().items.single().prompt)
        assertFalse(row.mine)
    }

    @Test fun failedReplyRetryReusesTheAnsweredPromptParts() {
        val rows = ChiefSamples.thread("chief-turn-failed")
        val retry = requireNotNull(chiefRetryTurn(rows))
        assertEquals("Failure retry check light", retry.text)
        assertEquals(1, retry.retryParts?.length())
        assertEquals("text", retry.retryParts?.getJSONObject(0)?.getString("type"))
        assertNotEquals(rows.first { it.mine }.clientId, retry.client)
    }

    @Test fun questionAcceptsOnlyTheOfferedAnswer() {
        val question = requireNotNull(chiefQuestion(4, questionPart()))
        assertEquals(4, question.index)
        val answer = question.answer(mapOf("a" to AgentAnswer(setOf("mobile"))))
        val selection = answer.getJSONObject("selections").getJSONObject("a")
        assertEquals("mobile", selection.getJSONArray("option_ids").getString(0))
        assertFalse(selection.has("other"))
        assertTrue(runCatching { question.answer(emptyMap()) }.isFailure)
        assertTrue(runCatching { question.answer(mapOf("a" to AgentAnswer(setOf("admin")))) }.isFailure)
        assertTrue(runCatching { question.answer(mapOf("a" to AgentAnswer(setOf("desktop", "mobile")))) }.isFailure)
        assertTrue(runCatching { question.answer(mapOf("a" to AgentAnswer(other = "web"))) }.isFailure)
    }

    @Test fun localInvalidClosedAndRetractedQuestionsCannotBeSigned() {
        val local = questionPart()
        local.getJSONArray("items").getJSONObject(0).put("id", "approval:only-on-mac")
        assertNull(chiefQuestion(0, local))
        val duplicate = questionPart()
        val choices = duplicate.getJSONArray("items").getJSONObject(0).getJSONArray("options")
        choices.put(choices.getJSONObject(0))
        assertNull(chiefQuestion(0, duplicate))
        val malformed = questionPart()
        malformed.getJSONArray("items").getJSONObject(0).getJSONArray("options").put("invalid")
        assertNull(chiefQuestion(0, malformed))
        assertNull(chiefQuestion(0, questionPart().put("state", JSONObject().put("kind", "answered"))))
        assertNull(chiefQuestion(0, questionPart().put("session", "")))
        val message = JSONObject().put("id", "id").put("author", "agent_mux").put("seq", 12)
            .put("parts", JSONArray().put(JSONObject().put("type", "text")).put(questionPart()))
        assertEquals(1, requireNotNull(chiefBubble(message)).pendingQuestions.single().index)
        assertTrue(requireNotNull(chiefBubble(message.put("author", "user_local"))).pendingQuestions.isEmpty())
        message.put("author", "agent_mux").put("retracted_at", "2026-01-01T00:00Z")
        assertTrue(requireNotNull(chiefBubble(message)).pendingQuestions.isEmpty())
    }

    @Test fun retryACompletedTurnPreservesPartsAndGetsFreshId() {
        val parts = JSONArray().put(JSONObject().put("type", "attachment").put("hash", "1".repeat(64)))
            .put(JSONObject().put("type", "text").put("text", "Look at this"))
        val asked = ChiefBubble("m1", "Look at this", true, seq = 1, clientId = "old",
            replyTo = "m0", originalParts = parts)
        val failure = ChiefBubble("m2", "Model busy", seq = 2, failedTurn = "Model busy")
        val retry = requireNotNull(chiefRetryTurn(listOf(asked, failure)))
        assertNotEquals(asked.clientId, retry.client)
        assertEquals("m0", retry.reply)
        assertEquals(parts.toString(), retry.operation(null).getJSONArray("parts").toString())
        val kept = requireNotNull(ChiefPending.read(ChiefPending(retry, "claude", false).encode()))
        assertEquals(parts.toString(), kept.draft.operation(null).getJSONArray("parts").toString())
        assertNull(chiefRetryTurn(listOf(asked)))
        assertNull(chiefRetryTurn(listOf(asked.copy(retracted = true), failure)))
        assertNull(chiefRetryTurn(listOf(asked.copy(originalParts = null), failure)))
        assertFalse(chiefCanReplay(JSONArray().put(questionPart())))
        assertFalse(chiefCanReplay(JSONArray().put(JSONObject().put("type", "attachment"))))
    }

    @Test fun failureTypesKeepStatusAndProtectDetails() {
        assertTrue(requireNotNull(chiefFailure("(turn failed: HTTP 429)")).contains("busy"))
        assertTrue(requireNotNull(chiefFailure("(turn failed: HTTP 503)")).contains("reach"))
        assertTrue(requireNotNull(chiefFailure("(turn failed: unauthorized)")).contains("Sign in"))
        assertNull(chiefFailure("No turn failed."))
    }

    @Test fun colorStorageKeepsRolesIndependentAndRejectsInvalidHex() {
        assertEquals(ChiefColors(), ChiefColors.read("bad"))
        val colors = ChiefColors("AF52DE", "ffffff".uppercase(), "D6EAFF", "000000")
        assertEquals(colors, ChiefColors.read(colors.encode()))
        val fields = JSONObject(colors.encode()).put("sent", "bad").put("receivedText", "#Ff00ff")
        assertEquals(colors.copy(sent = null, receivedText = "FF00FF"), ChiefColors.read(fields.toString()))
    }

    @Test fun reactionOnlyTogglesLocalUsersMark() {
        val marks = JSONArray().put(JSONObject().put("author", "agent_mux")
            .put("kind", JSONObject().put("tapback", "love"))).put(JSONObject().put("author", "user_local")
            .put("kind", JSONObject().put("tapback", "like")))
        val input = JSONObject().put("id", "m1").put("author", "agent_mux").put("seq", 9).put("reactions", marks)
        val row = requireNotNull(chiefBubble(input))
        assertEquals("like", row.myReaction)
        assertEquals("❤️👍", row.tapback)
        assertTrue(requireNotNull(chiefBubble(input.put("retracted_at", "now"))).retracted)
    }

    @Test fun failureProjectionIsPerMessageAndSurvivesUnrelatedStoreEvents() {
        fun message(id: String, author: String, seq: Int, text: String) = JSONObject().put("id", id)
            .put("author", author).put("seq", seq)
            .put("parts", JSONArray().put(JSONObject().put("type", "text").put("text", text)))
        val asked = requireNotNull(chiefBubble(message("q", "user_local", 1, "Check this")))
        val source = message("a", "agent_mux", 2, "(turn failed: HTTP 429)")
        val failed = requireNotNull(chiefBubble(source))
        // Android projects the failure as the row arrives. Read, reaction and redraw
        // events read that projection without needing to read the backend again.
        source.remove("parts")
        repeat(10) {
            val visible = failed.copy(tapback = if (it % 2 == 0) "❤️" else null)
            assertEquals("Chief’s model is busy.", visible.failedTurn)
            assertEquals("Check this", requireNotNull(chiefRetryTurn(listOf(asked, visible))).text)
        }
        val next = requireNotNull(chiefBubble(message("a", "agent_mux", 2, "Completed")))
        assertNull(next.failedTurn)
        assertNull(chiefRetryTurn(listOf(asked, next)))
    }
}
