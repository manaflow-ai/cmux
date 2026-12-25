package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Test

class AgentMarksTest {
    @Test fun familyAliasesAndUtf16ToneMatchIosRules() {
        assertEquals("claude", agentFamily("claude-sr2"))
        assertEquals("codex", agentFamily("codex"))
        assertEquals("terminal", agentFamily("terminal"))
        assertNull(agentMarkSpec("terminal"))
        assertEquals(0, agentTone("a"))
        assertNotEquals(agentTone("session-2"), agentTone("session-3"))
    }

    @Test fun dollarMathKeepsPricesAndCodeLiteral() {
        val marked = agentInline("Price ${'$'}5 and ${'$'}6, formula ${'$'}x^2${'$'} and `a ${'$'}b${'$'}`", "", androidx.compose.ui.graphics.Color.Transparent)
        assertEquals("Price ${'$'}5 and ${'$'}6, formula x2 and a ${'$'}b${'$'}", marked.text)
    }

    @Test fun agentTrioUsesIosOverlapDropAndOpticalMargin() {
        val (width, height) = agentTrioPlacements(listOf("claude", "codex", "gemini"), 30f)
        // iOS AgentTrio.sideScale=.86, tuck=.16 and drop=.10.
        assertEquals(79.02f, width, .01f)
        assertEquals(38.676f, height, .01f)
        val two = agentTrioPlacements(listOf("claude", "codex"), 30f)
        assertEquals(51.672f, two.first, .01f)
        assertEquals(31.5f, two.second, .01f)
    }

    @Test fun emptyAgentTrioHasNoPlaceholderGeometry() {
        assertEquals(0f to 0f, agentTrioPlacements(emptyList(), 16f))
        assertEquals(0f to 0f, agentTrioPlacements(listOf("unknown-provider"), 16f))
    }
}
