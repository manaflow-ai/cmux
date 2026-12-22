package dev.cmux.android

import androidx.compose.foundation.lazy.LazyListState
import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.cmux_mobile_link_ffi.TabFace
import uniffi.cmux_mobile_link_ffi.TerminalChatCandidate
import uniffi.cmux_mobile_link_ffi.TerminalChatFacts
import uniffi.cmux_mobile_link_ffi.TerminalChatSwap
import uniffi.cmux_mobile_link_ffi.terminalChatFaces
import uniffi.cmux_mobile_link_ffi.terminalChatPairing
import uniffi.cmux_mobile_link_ffi.terminalChatSwap

@RunWith(AndroidJUnit4::class)
class TerminalChatDeviceTest {
    @Test fun nativeRulesSwapInPlaceAndHideRefusedOrUnsupportedChats() {
        val terminal = TerminalChatFacts(true, true, false, "claude-code", "h-1", false, false)
        val faces = terminalChatFaces(terminal)
        assertEquals(TabFace.TERMINAL, faces.defaultFace)
        assertEquals("claude", faces.harness)
        for (to in listOf(TabFace.CHAT, TabFace.TERMINAL)) {
            val from = if (to == TabFace.CHAT) TabFace.TERMINAL else TabFace.CHAT
            val change = terminalChatSwap(terminal, from, to) as TerminalChatSwap.Show
            assertEquals(to, change.face)
        }
        assertFalse(terminalChatFaces(terminal.copy(toggleOn = false)).offered)
        assertFalse(terminalChatFaces(terminal.copy(chatRefused = true)).offered)
        assertFalse(terminalChatFaces(terminal.copy(agent = "unknown")).offered)
    }

    @Test fun selectingShowTerminalRevealsOnlyTheMatchingHarnessAndSession() {
        val reports = listOf(
            TerminalChatReport(11, "claude-code", "h-1"),
            TerminalChatReport(12, "codex", "h-1"),
            TerminalChatReport(13, "codex", "h-2"),
        )
        assertEquals(11, terminalChatRevealTarget(reports, "claude-cr", "h-1"))
        assertEquals(12, terminalChatRevealTarget(reports, "Codex", "h-1"))
        assertNull(terminalChatRevealTarget(reports, "claude", "h-2"))
        assertNull(terminalChatRevealTarget(reports, "unknown", "h-1"))
    }

    @Test fun twoIndependentFaceSelectionsSurviveRestorationWithTheirOfflineTranscripts() {
        fun restored(saved: KeptTerminalChat, revealTerminal: Boolean = false): TerminalChatPair {
            val pair = TerminalChatPair(null, null, LazyListState(), false)
            pair.restore(requireNotNull(KeptTerminalChat.read(saved.json())), revealTerminal)
            return pair
        }
        val claude = restored(KeptTerminalChat("claude", "c", "watch-c", false, listOf(
            AgentRow("a", AgentRowKind.RESPONSE, "First transcript"),
        )))
        val codex = restored(KeptTerminalChat("codex", "x", "watch-x", false, listOf(
            AgentRow("b", AgentRowKind.RESPONSE, "Second transcript"),
        )))
        assertFalse(claude.shown)
        claude.swap()
        codex.swap()
        assertTrue(codex.shown)
        codex.swap()
        val first = requireNotNull(claude.snapshot())
        val second = requireNotNull(codex.snapshot())
        assertTrue(restored(first).shown)
        assertFalse(restored(second).shown)
        assertFalse(restored(first, revealTerminal = true).shown)
        assertEquals("First transcript", restored(first).rows.single().text)
        assertEquals("Second transcript", restored(second).rows.single().text)
    }

    @Test fun nativePairingPrefersWatchersAndKeepsOfflineHistoryUntilConfirmedStale() {
        val resumed = TerminalChatCandidate("active", "claude", "h-1", false, "idle")
        val watched = TerminalChatCandidate("view", "claude-cr", "h-1", true, "idle")
        val online = terminalChatPairing(listOf(resumed, watched), true, "claude", "h-1", null, "old")
        assertEquals("view", online.chat)
        assertTrue(online.keep)
        val offline = terminalChatPairing(emptyList(), false, "claude", "h-1", null, online.chat)
        assertEquals("view", offline.chat)
        assertFalse(offline.forget)
        val stale = terminalChatPairing(emptyList(), true, "claude", "h-1", null, offline.chat)
        assertNull(stale.chat)
        assertTrue(stale.forget)
    }
}
