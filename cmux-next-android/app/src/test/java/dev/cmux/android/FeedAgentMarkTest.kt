package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class FeedAgentMarkTest {
    @Test fun feedUsesFamilyMarksForAgentAliasesAndLeavesOtherNamesAlone() {
        assertEquals(FeedAgentKind.CLAUDE, feedAgentKind("Claude"))
        assertEquals(FeedAgentKind.CLAUDE, feedAgentKind("Claude Code"))
        assertEquals(FeedAgentKind.CLAUDE, feedAgentKind("claude-sr2"))
        assertEquals(FeedAgentKind.CODEX, feedAgentKind("Codex"))
        assertEquals(FeedAgentKind.CODEX, feedAgentKind("codex-high"))
        assertNull(feedAgentKind("Gemini"))
        assertNull(feedAgentKind("Chief"))
    }
}
