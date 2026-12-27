package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class TerminalChatTest {
    private val place = TerminalPlace("mac", 7, "gen", "term_stable", "/work")

    @Test fun offlineCacheFollowsStableTerminalsAndNeverReusesSurfaceNumbersAlone() {
        val key = place.chatKey("team")
        assertNotNull(key)
        assertEquals(key, place.copy(surface = 8, generation = "next", cwd = "/new").chatKey("team"))
        assertNotEquals(key, place.copy(mac = "other").chatKey("team"))
        assertNotEquals(key, place.chatKey("other"))
        assertNotEquals(key, place.copy(terminal = "term_new").chatKey("team"))
        val surface = place.copy(terminal = null)
        assertNotNull(surface.chatKey("team"))
        assertNotEquals(surface.chatKey("team"), surface.copy(generation = "next").chatKey("team"))
        assertNotEquals(surface.chatKey("team"), surface.copy(surface = 8).chatKey("team"))
        assertNull(surface.copy(generation = null).chatKey("team"))
    }

    @Test fun onlyInertTurnsSurviveAnOfflineRelaunch() {
        val original = KeptTerminalChat("claude", "agent", "chat", true, listOf(
            AgentRow("1", AgentRowKind.PROMPT, "What changed?"),
            AgentRow("2", AgentRowKind.PERMISSION, "approve action"),
            AgentRow("3", AgentRowKind.QUESTION, "choose option"),
            AgentRow("4", AgentRowKind.TOOL, "shell command"),
            AgentRow("5", AgentRowKind.RESPONSE, "Ready for review."),
        ))
        val value = original.json()
        for (secret in listOf("approve action", "choose option", "shell command")) {
            assertFalse(value.toString().contains(secret))
        }
        val kept = requireNotNull(KeptTerminalChat.read(JSONObject(value.toString())))
        assertEquals("agent", kept.agent)
        assertEquals("chat", kept.chat)
        assertTrue(kept.shown)
        assertEquals(listOf("What changed?", "Ready for review."), kept.rows.map { it.text })
        assertEquals(listOf(AgentRowKind.PROMPT, AgentRowKind.RESPONSE), kept.rows.map { it.kind })
        value.remove("agent")
        assertNull(KeptTerminalChat.read(value))
    }

    @Test fun transcriptBudgetKeepsRecentRowsAndWholeUnicodeCharacters() {
        fun cached(messages: List<String>): List<String> {
            val rows = messages.mapIndexed { i, message -> AgentRow(i.toString(), AgentRowKind.RESPONSE, message) }
            val archive = KeptTerminalChat("codex", "agent", "chat", false, rows)
            return requireNotNull(KeptTerminalChat.read(archive.json())).rows.map { it.text }
        }
        val messages = List(60) { "message $it" }
        assertEquals(messages.takeLast(32), cached(messages))
        val text = "a".repeat(16_383)
        assertEquals(listOf(text), cached(listOf("$text🚀")))
        assertEquals(listOf("a".repeat(16_378), "latest"), cached(listOf("a".repeat(20_000), "latest")))
    }

    @Test fun adoptRequestsOnlyViewAccessForTheReportedSession() {
        for (cwd in listOf(null, "relative", "/work")) {
            val request = terminalAdoptParams("codex", "harness-session", cwd)
            assertEquals(cwd == "/work", request.has("cwd"))
            assertEquals(0, request.getJSONArray("mcpServers").length())
            val meta = request.getJSONObject("_meta").getJSONObject("acpmux")
            assertEquals(1, meta.length())
            val adopt = meta.getJSONObject("adopt")
            assertEquals(3, adopt.length())
            assertEquals("codex", adopt.getString("harness"))
            assertEquals("harness-session", adopt.getString("agentSessionId"))
            assertTrue(adopt.getBoolean("watch"))
        }
    }

    @Test fun sessionListOnlyPassesLocalCandidatesToRust() {
        val row = JSONObject("""{"sessionId":"watch","harness":"codex","agentSessionId":"session"}""")
        assertFalse(requireNotNull(terminalChatCandidate(row)).watching)
        for (watch in listOf("path", true)) {
            val candidate = requireNotNull(terminalChatCandidate(row.put("watching", watch)))
            assertTrue(candidate.watching)
            assertEquals("session", candidate.agentSessionId)
        }
        assertFalse(requireNotNull(terminalChatCandidate(row.put("watching", false))).watching)
        assertNull(terminalChatCandidate(row.put("peer", "remote")))
        assertNull(terminalChatCandidate(JSONObject()))
    }

    @Test fun terminalReportsExcludeOtherMacsClosedTabsAndNonTerminalSurfaces() {
        fun workspace(mac: String) = JSONObject("""
            {"macId":"$mac","screens":[{"panes":[{"tabs":[
              {"kind":"pty","surface":7,"agent_name":"claude","agent_session_id":"s1"},
              {"kind":"pty","surface":8,"agent_name":"codex","agent_session_id":"s2","dead":true},
              {"kind":"browser","surface":9,"agent_name":"codex","agent_session_id":"s3"},
              {"kind":"pty","surface":10,"agent_name":"codex"}
            ]}]}]}
        """)
        val rows = listOf(workspace("mac"), workspace("other"))
        assertEquals(listOf(TerminalChatReport(7, "claude", "s1")), terminalChatReports(rows, "mac"))
        assertTrue(terminalChatReports(rows, "missing").isEmpty())
    }

    @Test fun twoTerminalsReopenOnTheLastFaceOfEachTab() {
        val claude = requireNotNull(place.chatKey("team"))
        val codex = requireNotNull(place.copy(terminal = "term_two").chatKey("team"))
        val disk = JSONObject()
            .put(claude, KeptTerminalChat("claude", "c", "view-c", true, emptyList()).json())
            .put(codex, KeptTerminalChat("codex", "x", "view-x", false, emptyList()).json())
        val nextLaunch = JSONObject(disk.toString())
        assertTrue(requireNotNull(KeptTerminalChat.read(nextLaunch.getJSONObject(claude))).shown)
        assertFalse(requireNotNull(KeptTerminalChat.read(nextLaunch.getJSONObject(codex))).shown)
    }

    @Test fun staleApprovalsNeverReappearAfterCompletionOrAgentReplacement() {
        val ask = FeedPost("ask", "Mac", "workspace", "7", "Claude",
            AgentRow("ask", AgentRowKind.PERMISSION, "Proceed?"), 1, terminal = true,
            sourceMac = "mac", agentSession = "agent")
        val unrelated = listOf(ask.copy(sourceMac = "elsewhere"), ask.copy(tabId = "9"), ask.copy(terminal = false))
        assertNull(terminalChatPost(unrelated, place, "agent"))
        assertEquals(ask, terminalChatPost(unrelated + ask, place, "agent"))
        assertNull(terminalChatPost(listOf(ask), place, null))
        val finished = ask.copy(id = "finished", row = AgentRow("done", AgentRowKind.RESPONSE, "Done"))
        assertNull(terminalChatPost(listOf(finished, ask), place, "agent"))
        assertNull(terminalChatPost(listOf(ask.copy(agentSession = "new"), ask), place, "agent"))
        val failed = ask.copy(id = "failed", row = AgentRow("failed", AgentRowKind.FAILED, "Disconnected"))
        assertEquals(failed, terminalChatPost(listOf(failed, ask), place, "agent"))
    }
}
