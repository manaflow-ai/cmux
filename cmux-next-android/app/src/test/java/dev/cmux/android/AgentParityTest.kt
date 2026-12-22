package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlinx.coroutines.runBlocking

class AgentParityTest {
    @Test fun permissionGroupsCountOnlyOpenGroupsAndRequireActiveGrant() {
        val reply = JSONObject().put("chatAllowance", JSONObject().put("active", true)).put("groups", JSONArray()
            .put(JSONObject().put("state", "pending"))
            .put(JSONObject().put("state", "resolved"))
            .put(JSONObject().put("state", "cancelled"))
            .put(JSONObject().put("state", "running")))
        assertEquals(AgentChatPermissions(true, 2), agentChatPermissions(reply))
        assertFalse(agentChatPermissions(JSONObject()).allowedForChat)
        assertFalse(agentChatPermissions(JSONObject().put("chatAllowance", JSONObject().put("active", "true"))).allowedForChat)
    }

    @Test fun handoffTargetsExcludeCurrentAndKeepAvailabilityReasons() {
        val reply = JSONObject().put("harnesses", JSONObject()
            .put("claude", JSONObject().put("displayName", "Claude Code"))
            .put("codex", JSONObject().put("title", "Codex").put("family", "openai"))
            .put("gemini", JSONObject().put("name", "Gemini").put("unavailable", JSONObject().put("reason", "signed out"))))
        val targets = agentHandoffTargets(reply, "claude")
        assertEquals(listOf("codex", "gemini"), targets.map { it.id })
        assertEquals("signed out", targets.last().unavailableReason)
        assertEquals("openai", targets.first().family)
    }

    @Test fun malformedHandoffDraftIsUnavailableAndValidDraftKeepsCoverage() {
        val target = AgentHandoffTarget("codex", "Codex", "openai", null)
        assertNull(agentHandoffDraft(JSONObject().put("capsule", JSONObject()), target))
        val reply = JSONObject().put("handoffId", "h1").put("revision", 3).put("promptId", "p1")
            .put("capsule", JSONObject().put("text", "continue").put("maxBytes", 1024)
                .put("checkpoint", JSONObject().put("ref", "abc")))
            .put("target", JSONObject().put("coverage", JSONArray()
                .put(JSONObject().put("item", "transcript").put("status", "summarized").put("detail", "tail"))))
        val draft = requireNotNull(agentHandoffDraft(reply, target))
        assertEquals("h1", draft.id)
        assertEquals(3, draft.revision)
        assertEquals("continue", draft.capsule)
        assertEquals("abc", draft.checkpointReference)
        assertEquals(AgentHandoffCoverage.Status.SUMMARIZED, draft.coverage.single().status)
    }

    @Test fun handoffStartRequiresReviewAttestationCheckpointAndByteBudget() {
        val target = AgentHandoffTarget("codex", "Codex", "openai", null)
        val draft = AgentHandoffDraft("h1", 1, target, "old", 4, emptyList(), "cp", null)
        assertFalse(agentHandoffCanStart(draft, "", "cp", true, false))
        assertFalse(agentHandoffCanStart(draft, "1234", "", true, false))
        assertFalse(agentHandoffCanStart(draft, "1234", "cp", false, false))
        assertFalse(agentHandoffCanStart(draft, "12345", "cp", true, false))
        assertFalse(agentHandoffCanStart(draft, "1234", "cp", true, true))
        assertFalse(agentHandoffCanStart(draft.copy(maxBytes = 0), "1", "cp", true, false))
        assertTrue(agentHandoffCanStart(draft, "éé", "cp", true, false))
        assertEquals(4, agentHandoffByteCount("éé"))
    }

    @Test fun handoffRefusalReasonsUseSafeUserFacingSentences() {
        assertTrue(agentRefusalMessage("source_busy").startsWith("Wait for the agent"))
        assertEquals("Save a repository checkpoint first.", agentRefusalMessage("checkpoint_required"))
        assertEquals("Confirm this on your Mac to continue.", agentRefusalMessage("permission.person_required"))
        assertEquals("The Mac refused the request.", agentRefusalMessage("unknown"))
    }

    @Test fun demoGrantsAndDraftsAreIsolatedToOneChat() = runBlocking {
        val first = AgentDemoSession("agent-permissions-sheet", this, emptyList())
        val second = AgentDemoSession("agent-handoff-sheet", this, emptyList())
        first.revokeChatPermission()
        assertFalse(first.chatPermissions().allowedForChat)
        assertTrue(second.chatPermissions().allowedForChat)
        val targets = first.handoffTargets()
        assertTrue(targets.any { it.unavailableReason != null })
        val target = targets.first { it.unavailableReason == null }
        val review = first.prepareHandoff(target).copy(checkpointReference = "stash@{0}")
        assertTrue(runCatching { second.startHandoff(review) }.exceptionOrNull() is AgentFeatureUnavailable)
        first.discardHandoff(review)
        assertTrue(runCatching { first.startHandoff(review) }.exceptionOrNull() is AgentFeatureUnavailable)
        val next = first.prepareHandoff(target).copy(checkpointReference = "stash@{1}")
        assertEquals("Codex", first.startHandoff(next).targetName)
        assertTrue(runCatching { first.startHandoff(next) }.exceptionOrNull() is AgentFeatureUnavailable)
    }
}
