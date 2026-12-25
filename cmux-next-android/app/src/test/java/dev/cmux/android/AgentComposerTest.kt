package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AgentComposerTest {
    private val commands = mapOf("compact" to "Summarize", "clear" to "Clear", "compare" to "Compare")

    @Test
    fun suggestionsBelongToTheCurrentSession() {
        assertTrue(agentSuggestions("/", emptyMap()).isEmpty())
        assertEquals(commands.keys.toList(), agentSuggestions("/", commands))
        assertEquals(listOf("compact", "compare"), agentSuggestions("/CoM", commands))
        assertEquals(listOf("clear"), agentSuggestions("/lea", commands))
    }

    @Test
    fun slashArgumentsAndPlainTextRemainUntouched() {
        for (draft in listOf("compact", "/compact ", "/clear arg", "/clear\n", "test /clear", "@name", "")) {
            assertTrue(draft, agentSuggestions(draft, commands).isEmpty())
        }
    }

    @Test
    fun blankModelDoesNotLeaveADeadPickerPill() {
        assertTrue(agentModelPickerVisible("claude-opus-5-5"))
        assertTrue(agentModelPickerVisible(" claude-opus-5-5 "))
        assertFalse(agentModelPickerVisible(""))
        assertFalse(agentModelPickerVisible("   "))
        assertFalse(agentModelPickerVisible("claude-opus-5-5", requested = false))
    }

    @Test
    fun demoPresetMatchesTheIOSFirstChatDefaultsAndHonorsStoredPicks() {
        assertEquals(AgentConfig("claude", "claude-opus-5-5", "medium", "default"),
            demoAgentPreset(null, null, null, null))
        assertEquals(AgentConfig("codex", "gpt-6-astra", "high", "ask"),
            demoAgentPreset(" codex ", " gpt-6-astra ", " high ", " ask "))
    }

    @Test
    fun transcriptionKeepsTheExistingDraftAndOnlyAddsWords() {
        assertEquals("Hello", appendDictation("", " Hello "))
        assertEquals("Hello world", appendDictation("Hello", "world"))
        assertEquals("Hello\nworld", appendDictation("Hello\n", " world "))
        assertEquals("Hello  ", appendDictation("Hello  ", "  "))
    }
}
