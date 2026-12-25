package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.json.JSONObject

class AgentQuestionDraftTest {
    private fun row(fingerprint: String = "request-hash") = AgentRow(
        id = "permission:ask-1", kind = AgentRowKind.QUESTION, text = "Pick a channel",
        permissionId = "ask-1", permissionFingerprint = fingerprint, questions = listOf(
            AgentAsk("channel", "Release", "Which channel?", listOf(
                AgentChoice("nightly", "Nightly"), AgentChoice("rc", "Release candidate"),
                AgentChoice("testflight", "TestFlight only"),
            )),
            AgentAsk("notify", "Notify", "Post it?", listOf(
                AgentChoice("yes", "Yes"), AgentChoice("no", "No"),
            )),
        ),
    )

    @Test fun encodedDraftStoresIndicesAndOmitsLabelsAndOtherText() {
        val value = encodeAgentQuestionDraft(row(), 1, mapOf(
            "channel" to AgentAnswer(setOf("rc")),
            "notify" to AgentAnswer(setOf("no"), "secret sentence"),
        ))
        requireNotNull(value)
        val items = JSONObject(value).getJSONArray("items")
        assertEquals(2, items.length())
        for (index in 0..1) assertEquals("[1]", items.getJSONObject(index).getJSONArray("choices").toString())
        assertFalse(value.contains("request-hash"))
        assertFalse(value.contains("Release candidate"))
        assertFalse(value.contains("secret sentence"))
        assertFalse(value.contains("\"rc\""))
    }

    @Test fun encodedSchemaUsesDigestValuesWhileRetainingStableFieldNames() {
        val value = requireNotNull(encodeAgentQuestionDraft(row(), 1, emptyMap()))
        val payload = JSONObject(value)
        assertEquals(setOf("fingerprint", "activeItem", "items"), payload.keys().asSequence().toSet())
        assertTrue(payload.getString("fingerprint").matches(Regex("[0-9a-f]{64}")))
        assertFalse(payload.getString("fingerprint") == "request-hash")
    }

    @Test fun restoredDraftUsesOnlyTheExactQuestionFingerprintAndPositions() {
        val source = row()
        val encoded = requireNotNull(encodeAgentQuestionDraft(source, 1, mapOf(
            "channel" to AgentAnswer(setOf("rc")), "notify" to AgentAnswer(setOf("no")),
        )))
        val restored = requireNotNull(decodeAgentQuestionDraft(source, encoded))
        assertEquals(1, restored.activeItem)
        assertEquals(setOf("rc"), restored.answers.getValue("channel").choices)
        assertEquals(setOf("no"), restored.answers.getValue("notify").choices)
        assertTrue(restored.answers.getValue("notify").other.isEmpty())
        assertNull(decodeAgentQuestionDraft(source.copy(permissionFingerprint = "new"), encoded))
    }

    @Test fun malformedOrReorderedOptionsInvalidateTheWholeDraft() {
        val source = row()
        val encoded = requireNotNull(encodeAgentQuestionDraft(source, 0, mapOf(
            "channel" to AgentAnswer(setOf("nightly")),
        )))
        val reordered = source.copy(questions = source.questions.map { question ->
            if (question.id == "channel") question.copy(choices = question.choices.reversed()) else question
        })
        assertNull(decodeAgentQuestionDraft(reordered, encoded))
        assertNull(decodeAgentQuestionDraft(source.copy(questions = source.questions.reversed()), encoded))
        assertNull(decodeAgentQuestionDraft(source, encoded.replace("[0]", "[99]")))
    }

    @Test fun invalidActivePageAndUnknownAnswerPositionAreRejected() {
        val source = row()
        val encoded = requireNotNull(encodeAgentQuestionDraft(source, 0, emptyMap()))
        assertNull(decodeAgentQuestionDraft(source, encoded.replace("\"activeItem\":0", "\"activeItem\":9")))
        assertNull(decodeAgentQuestionDraft(source, encoded.replace("\"choices\":[]", "\"choices\":[99]")))
    }

    @Test fun draftScopeRequiresTeamMacAndSession() {
        val owner = requireNotNull(questionOwner("team", "mac", "chat"))
        assertFalse(owner.contains("chat"))
        assertNull(questionOwner(null, "mac", "chat"))
        assertNull(questionOwner("team", "", "chat"))
        assertNull(questionOwner("team", "mac", " "))
        assertFalse(owner == questionOwner("other", "mac", "chat"))
        assertFalse(owner == questionOwner("team", "other", "chat"))
        assertFalse(owner == questionOwner("team", "mac", "other"))
        assertFalse(questionOwner("t", "a:b", "c") == questionOwner("t", "a", "b:c"))
    }

    @Test fun freshDemoDraftsAreNotEncoded() {
        val noFingerprint = row(fingerprint = "")
        assertNull(encodeAgentQuestionDraft(noFingerprint, 0, emptyMap()))
    }
}
