package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class AgentDecisionTest {
    private val questions = AgentExamples.questions
    private val picks = mapOf(
        "default" to AgentAnswer(setOf("webrtc")),
        "surfaces" to AgentAnswer(setOf("debug", "connection"), "Toolbar"),
    )

    @Test
    fun claudeUsesQuestionTextAndOrderedLabels() {
        val reply = agentDecisionAnswers("claude", questions, picks)
        assertEquals("WebRTC", reply.getString(questions.first().prompt))
        assertEquals("Settings → Connection, Debug menu only, Toolbar", reply.getString(questions.last().prompt))
    }

    @Test
    fun codexUsesIdsAndStructuredChoices() {
        val reply = agentDecisionAnswers("codex", questions, picks)
        val values = reply.getJSONObject("surfaces").getJSONArray("answers")
        assertEquals(3, values.length())
        assertEquals("Settings → Connection", values.getString(0))
        assertEquals("Toolbar", values.getString(2))
    }

    @Test
    fun staleOrIncompleteDecisionsAreRejected() {
        listOf(
            picks - "surfaces",
            picks + ("default" to AgentAnswer(setOf("webrtc", "wireguard"))),
            picks + ("default" to AgentAnswer(setOf("stale"))),
            picks + ("default" to AgentAnswer(other = "  ")),
            picks + ("ghost" to AgentAnswer(other = "hidden")),
        ).forEach { invalid ->
            assertThrows(IllegalArgumentException::class.java) { agentDecisionAnswers("claude", questions, invalid) }
        }
    }

    private val info = JSONObject("""
        {"sessionId":"s","pending":[{"permissionId":"p","request":{
            "sessionId":"s","toolCall":{"toolCallId":"call","title":"Run tests"},
            "options":[{"kind":"allow_once","optionId":"yes"},{"kind":"reject_once","optionId":"no"}]
        }}]}
    """)
    private val request = info.getJSONArray("pending").getJSONObject(0).getJSONObject("request")
    private val row = agentPermissionRow("p", request)

    @Test
    fun onlyAnExplicitAllowNeedsAProof() {
        val approved = agentDecision("s", info, row, true)
        val rejected = agentDecision("s", info, row, false)
        assertEquals("yes", approved.params.getString("optionId"))
        assertEquals("no", rejected.params.getString("optionId"))
        assertEquals(true, approved.needsProof)
        assertEquals(false, rejected.needsProof)
    }

    @Test
    fun lastingChoicesMustBeOfferedAndAnApprovalAlwaysNeedsProof() {
        assertThrows(IllegalArgumentException::class.java) { agentDecision("s", info, row, true, lasting = true) }
        assertThrows(IllegalArgumentException::class.java) { agentDecision("s", info, row, false, lasting = true) }
        val options = request.getJSONArray("options")
        options.put(JSONObject().put("kind", "allow_always").put("optionId", "allow-session"))
        options.put(JSONObject().put("kind", "reject_always").put("optionId", "reject-session"))
        val current = agentPermissionRow("p", request)
        val allow = agentDecision("s", info, current, true, lasting = true)
        val deny = agentDecision("s", info, current, false, lasting = true)
        assertEquals("allow-session", allow.params.getString("optionId"))
        assertEquals(true, allow.needsProof)
        assertEquals("reject-session", deny.params.getString("optionId"))
        assertEquals(false, deny.needsProof)
        assertEquals("yes", agentDecision("s", info, current, true).params.getString("optionId"))
        options.getJSONObject(2).put("optionId", "changed")
        assertThrows(IllegalArgumentException::class.java) { agentDecision("s", info, current, true, lasting = true) }
    }

    @Test
    fun malformedOrAmbiguousLastingChoicesCannotAuthorizeARequest() {
        val options = request.getJSONArray("options")
        options.put(JSONObject().put("kind", "allow_always").put("optionId", "no"))
        options.put(JSONObject().put("kind", "reject_always").put("optionId", "a"))
        options.put(JSONObject().put("kind", "reject_always").put("optionId", "b"))
        options.put(JSONObject().put("kind", "allow_for_day").put("optionId", "day"))
        val current = agentPermissionRow("p", request)
        assertEquals(mapOf("allow_once" to "yes"), current.permissionOptions)
        assertThrows(IllegalArgumentException::class.java) { agentDecision("s", info, current, true, lasting = true) }
        assertThrows(IllegalArgumentException::class.java) { agentDecision("s", info, current, false, lasting = true) }
    }

    @Test
    fun sessionMismatchOrEditedToolRejectsAStaleTap() {
        assertThrows(IllegalArgumentException::class.java) { agentDecision("other", info, row, true) }
        request.getJSONObject("toolCall").put("toolCallId", "changed")
        assertThrows(IllegalArgumentException::class.java) { agentDecision("s", info, row, true) }
    }

    @Test
    fun refusalAndApprovalMustHaveDistinctIds() {
        request.getJSONArray("options").getJSONObject(1).put("optionId", "yes")
        val fresh = agentPermissionRow("p", request)
        assertThrows(IllegalArgumentException::class.java) { agentDecision("s", info, fresh, true) }
        assertThrows(IllegalArgumentException::class.java) { agentDecision("s", info, fresh, false) }
    }
}
