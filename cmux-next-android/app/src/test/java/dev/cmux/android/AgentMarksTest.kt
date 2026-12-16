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
}
