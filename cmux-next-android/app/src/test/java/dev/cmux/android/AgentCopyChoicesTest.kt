package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AgentCopyChoicesTest {
    @Test fun conversationUsesIosMarkdownEnvelopeAndSkipsNonConversationRows() {
        val rows = listOf(
            AgentRow("p", AgentRowKind.PROMPT, "Run tests", attachments = listOf("log.txt")),
            AgentRow("t", AgentRowKind.TOOL, "Run swift test", detail = "private output"),
            AgentRow("r", AgentRowKind.RESPONSE, "All **14** pass."),
            AgentRow("notice", AgentRowKind.NOTICE, "Compacted"),
            AgentRow("empty", AgentRowKind.PROMPT, "", attachments = listOf("photo.png")),
        )
        assertEquals(
            "**User:**\nRun tests\n\n- Tool: Run swift test\n\n**Assistant:**\nAll **14** pass.\n\n**User:**\n(attachment)",
            agentConversationMarkdown(rows),
        )
    }

    @Test fun toolTitlesAreFlattenedAndBoundedWithoutCopyingOutput() {
        val title = "word ".repeat(80)
        val result = agentConversationMarkdown(listOf(AgentRow("t", AgentRowKind.TOOL, title, detail = "secret output")))
        assertTrue(result.startsWith("- Tool: word word"))
        assertEquals("- Tool: " + title.take(157) + "…", result)
        assertTrue("secret output" !in result)
    }

    @Test fun detailsOmitMissingFactsAndNeverInventPlaceholders() {
        assertEquals("Agent identifier: acp:123\nHost: Studio Mac", agentSessionDetails("acp:123", null, "", "Studio Mac"))
        assertEquals("", agentSessionDetails(null, null, null, null))
    }

    @Test fun copyUsesAgentNameAndRemoteHostInsteadOfUserPromptAndConnectedMac() {
        val detail = org.json.JSONObject().put("title", "title").put("lastPrompt", "prompt")
            .put("machine", "Mac").put("peer", "peer").put("agent_session_id", "h1")
        assertNull(AgentCopyInfo(detail, "s1").name)
        val info = AgentCopyInfo(detail.put("name", " Builder "), "s1")
        assertEquals("Builder", info.name)
        assertEquals("peer", info.host)
        assertEquals("h1", info.harnessId)
        assertEquals("Agent name: Builder\nAgent identifier: s1\nHarness session ID: h1\nCWD: /work\nHost: peer",
            agentSessionDetails(info.sessionId, info.harnessId, "/work", info.host, info.name))
    }

    @Test fun recordedImageOnlyPromptsKeepTheAttachmentMarker() {
        val row = AgentRow("photo", AgentRowKind.PROMPT, "",
            recordedImages = listOf(AgentRecordedImage(0, "image", "photo.png")))
        assertEquals("**User:**\n(attachment)", agentConversationMarkdown(listOf(row)))
    }

    @Test fun valuesStayUnavailableUntilTheLiveSessionSuppliesThem() {
        val rows = listOf(AgentRow("r", AgentRowKind.RESPONSE, "answer"))
        assertNull(AgentCopyChoice.AGENT_NAME.value(rows, null, null))
        assertEquals("**Assistant:**\nanswer", AgentCopyChoice.CONVERSATION.value(rows, null, null))
        assertNull(AgentCopyChoice.HOST.value(rows, null, " "))
    }
}
