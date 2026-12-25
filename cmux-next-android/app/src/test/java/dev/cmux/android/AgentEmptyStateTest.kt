package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class AgentEmptyStateTest {
    @Test fun promptRequiresRoomOnBothSidesAtEachDensity() {
        for (scale in 1..4) {
            val margin = 8 * scale
            val body = 57 * scale
            assertTrue(emptyPromptFits(body, body + 2 * margin, margin))
            assertFalse(emptyPromptFits(body, body + 2 * margin - 1, margin))
            assertFalse(emptyPromptFits(0, 1000, margin))
            assertFalse(emptyPromptFits(body, 0, margin))
        }
    }

    @Test fun selectedAgentNamesRemainReadable() {
        assertEquals("Claude", emptyAgentName(""))
        assertEquals("Claude", emptyAgentName("claude-code"))
        assertEquals("Codex", emptyAgentName("codex"))
        assertEquals("Remote Tool", emptyAgentName(" Remote Tool "))
    }

    @Test fun emptyPromptUsesTheOriginAgentBeforeTheDemoFallback() {
        assertEquals("Codex", displayAgentName("codex", "", demo = true))
        assertEquals("Gemini", displayAgentName(" Gemini ", "", demo = false))
        assertEquals("Claude", displayAgentName(null, "", demo = true))
        assertEquals("Agent", displayAgentName(null, "", demo = false))
        assertEquals("Codex", displayAgentName("claude", "codex", demo = true))
    }
}
