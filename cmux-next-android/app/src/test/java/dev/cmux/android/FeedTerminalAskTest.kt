package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class FeedTerminalAskTest {
    private fun questionEntry(harness: String = "claude") = JSONObject("""
      {"id":"n1","question":{"harness":"$harness","questions":[
        {"question":"Which branch?","header":"Branch","multiSelect":false,
         "options":[{"label":"main","description":"default"},{"label":"release"}]}
      ]}}
    """)

    private fun approvalEntry(command: String = "mkdir -p out && touch out/a.txt") = JSONObject("""
      {"id":"n2","approval":{"harness":"claude","tool":"Bash","command":${JSONObject.quote(command)},"description":"build output"}}
    """)

    @Test fun parsesQuestionAndRejectsUnsupportedHarness() {
        val row = feedTerminalAsk(questionEntry(), "term-mac-n1")
        assertNotNull(row)
        assertEquals(AgentRowKind.QUESTION, row!!.kind)
        assertEquals("Which branch?", row.questions.single().prompt)
        assertEquals(listOf("main", "release"), row.questions.single().choices.map { it.label })
        assertNull(feedTerminalAsk(questionEntry("codex"), "term-mac-n1"))
        assertNull(feedTerminalAsk(JSONObject("""{"question":{"questions":[]}}"""), "term-mac-n1"))
    }

    @Test fun parsesApprovalAndRejectsUnmatchableTarget() {
        val row = feedTerminalAsk(approvalEntry(), "term-mac-n2")
        assertNotNull(row)
        assertEquals(AgentRowKind.PERMISSION, row!!.kind)
        assertTrue(row.detail.contains("mkdir"))
        assertNull(feedTerminalAsk(JSONObject("""{"approval":{"harness":"claude","tool":"WebFetch","target":"https://example.com"}}"""), "term-mac-n2"))
        assertNull(feedTerminalAsk(JSONObject("""{"approval":{"harness":"codex","tool":"Bash","command":"ls"}}"""), "term-mac-n2"))
    }

    @Test fun questionScreenMatchesPromptAndEveryOption() {
        val row = feedTerminalAsk(questionEntry(), "term-mac-n1")!!
        assertTrue(terminalQuestionScreenShows("Which branch?\n❯ 1. main\n  2. release", row))
        assertFalse(terminalQuestionScreenShows("Which branch?\n❯ 1. main", row))
        assertFalse(terminalQuestionScreenShows("An older question\n1. main\n2. release", row))
    }

    @Test fun approvalScreenMustContainCurrentCommandAndPromptFooter() {
        val approval = approvalEntry().getJSONObject("approval")
        val screen = """
          ──────────────────────────────
          Bash command
          mkdir -p out && touch out/a.txt
          Do you want to proceed?
          ❯ 1. Yes
            2. Yes, and don't ask again for these commands
            3. No
          Esc to cancel · Tab to amend
        """.trimIndent()
        assertTrue(terminalApprovalScreenShows(screen, approval))
        assertTrue(terminalApprovalOffersAlways(screen))
        assertFalse(terminalApprovalScreenShows(screen.replace("touch out/a.txt", "touch out/b.txt"), approval))
        assertFalse(terminalApprovalScreenShows(screen.replace("Esc to cancel", "Press Enter"), approval))
        assertFalse(terminalApprovalOffersAlways(screen.replace("don't ask again", "switch to auto mode")))
        val target = JSONObject().put("target", "/tmp/folder/out.txt")
        assertFalse(terminalApprovalScreenShows(screen, target))
        assertTrue(terminalApprovalScreenShows(screen.replace("proceed", "create out.txt"), target))
    }

    @Test fun approvalKeysNeverGrantAlwaysWithoutVisibleOffer() {
        assertEquals("1", terminalApprovalKey(FeedAction.ALLOW, false))
        assertEquals("2", terminalApprovalKey(FeedAction.ALWAYS_ALLOW, true))
        assertNull(terminalApprovalKey(FeedAction.ALWAYS_ALLOW, false))
        assertEquals("\u001b", terminalApprovalKey(FeedAction.DENY, false))
        assertEquals("\u001b", terminalApprovalKey(FeedAction.DECLINE, false))
    }

    @Test fun questionKeysRejectIncompleteOrUnsafeAnswers() {
        val row = feedTerminalAsk(questionEntry(), "term-mac-n1")!!
        assertThrows(FeedRefusal::class.java) { terminalQuestionKeys(row, emptyMap()) }
        assertThrows(FeedRefusal::class.java) {
            terminalQuestionKeys(row, mapOf("terminal-question-0" to AgentAnswer(other = "bad\u001b")))
        }
        val keys = terminalQuestionKeys(row, mapOf("terminal-question-0" to AgentAnswer(setOf("terminal-0-1"))))
        assertEquals(listOf("2"), keys)
    }
}
