package dev.cmux.android

import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class LiveEventsTest {
    @Test fun heartbeatAndOrderDoNotDisturbAHealthyConnection() {
        val a = IdentityMac("a", "Office", true, "team", "now")
        val b = IdentityMac("b", "Home", false, "team")
        val before = listOf(a, b)
        assertFalse(liveRosterChanged(before, listOf(b, a.copy(lastSeen = "later"))))
        assertTrue(liveRosterChanged(before, listOf(a, b.copy(online = true))))
        assertTrue(liveRosterChanged(before, listOf(a.copy(teamId = "elsewhere"), b)))
        assertTrue(liveRosterChanged(before, listOf(a)))
    }

    @Test fun snapshotAndDeltaOnlyTouchTheSelectedTeamsMacs() {
        val office = IdentityMac("a", "Office", true, "team")
        val home = IdentityMac("b", "Home", false, "team")
        val other = IdentityMac("c", "Other", true, "elsewhere")
        val known = listOf(office, home, other)
        fun next(vararg devices: IdentityMac, snapshot: Boolean = false, remove: String? = null) =
            liveRosterAfter(known, "team", IdentityPresenceUpdate(devices.toList(), snapshot, remove))
        assertSame(known, next(office.copy(lastSeen = "newer")))
        assertSame(known, next(other.copy(teamId = "team")))
        assertSame(known, next(other, snapshot = true))
        assertEquals(setOf(office, other), next(remove = "b").toSet())
        assertEquals(setOf(home, other), next(home, snapshot = true).toSet())
        assertEquals(setOf(office, home.copy(online = true), other), next(home.copy(online = true)).toSet())
    }

    @Test fun onlyMacStartupProgressExtendsSetupAndReadyRestoresTheUsualDeadline() {
        val startup = LiveStartup()
        val initial = 15_000L
        assertEquals(initial, startup.deadline("identify", initial))
        startup.observe(JSONObject("""{"event":"mac-starting","state":"starting"}"""), 5_000L)
        assertEquals(140_000L, startup.deadline("set-client-info", initial))
        startup.observe(JSONObject("""{"event":"mac-starting","state":"restoring"}"""), 130_000L)
        startup.observe(JSONObject("""{"event":"title-changed"}"""), 245_000L)
        assertEquals(265_000L, startup.deadline("identify", initial))
        assertEquals(initial, startup.deadline("new-workspace", initial))
        startup.ready()
        assertEquals(initial, startup.deadline("identify", initial))
    }

    @Test fun conflatesTreeReadsButKeepsChangeSetsOrderedAndRecoversOnOverflow() = runBlocking {
        val events = LiveEvents()
        assertTrue(events.drain().reread)
        repeat(1024) { events.add(JSONObject().put("event", "title-changed")) }
        repeat(3) { events.add(JSONObject().put("event", "sidebar-doc-changed").put("revision", it)) }
        withTimeout(1_000L) { events.await() }
        val batch = events.drain()
        assertTrue(batch.tree)
        assertFalse(batch.reread)
        assertEquals(listOf(0, 1, 2), batch.changes.map { it.getInt("revision") })
        events.add(JSONObject().put("event", "surface-output"))
        assertFalse(events.drain().tree)
        repeat(258) { events.add(JSONObject().put("event", "agent-changed")) }
        val overflow = events.drain()
        assertTrue(overflow.reread && overflow.tree)
        assertTrue(overflow.changes.size <= 256)
    }

    @Test fun annotatesLiveTerminalsWithoutMutatingEarlierRowsOrEndedShells() {
        val row = JSONObject("""{"screens":[{"panes":[{"tabs":[{"surface":1},{"surface":2,"dead":true}]}]}]}""")
        val agents = LiveAgents()
        agents.reset(JSONObject("""{"agents":[
            {"surface":1,"agent":"codex","state":"working","agent_session_id":"s","updated_at_ms":100},
            {"surface":2,"agent":"codex","state":"blocked"}
        ]}"""))
        fun JSONObject.tab(index: Int) = getJSONArray("screens").getJSONObject(0)
            .getJSONArray("panes").getJSONObject(0).getJSONArray("tabs").getJSONObject(index)
        val old = agents.decorate(listOf(row)).single()
        assertFalse(row.tab(0).has("agent_state"))
        assertFalse(old.tab(1).has("agent_state"))
        assertEquals("codex", old.tab(0).getString("agent_name"))
        assertEquals("s", old.tab(0).getString("agent_session_id"))
        assertEquals(100, old.tab(0).getInt("updated_at_ms"))
        agents.update(JSONObject("""{"surface":1,"agent":"codex","state":"blocked"}"""))
        val current = agents.decorate(listOf(row)).single()
        assertEquals("working", old.tab(0).getString("agent_state"))
        assertEquals("blocked", current.tab(0).getString("agent_state"))
        agents.reset(JSONObject())
        assertSame(row, agents.decorate(listOf(row)).single())
    }

    @Test fun agentStartPreservesTrustRefusalsAndDoesNotReplayTheCommand() = runBlocking {
        val incoming = Channel<ByteArray>(1)
        val sent = mutableListOf<String>()
        val daemon = LiveDaemon(LiveLines({ incoming.receive() }, { bytes ->
            val request = JSONObject(bytes.decodeToString())
            sent.add(request.getString("cmd"))
            val refusal = JSONObject("""{"ok":false,"data":{"reason":"agent_session.not_trusted"},
                "error":"Private Mac diagnostic"}""").put("id", request.getString("id"))
            incoming.send((refusal.toString() + "\n").toByteArray())
        }))
        val reader = launch { daemon.listen {} }
        try {
            val result = withTimeout(2_000) { daemon.agentStart(JSONObject().put("cwd", "/project")) }
            assertEquals(AppTabStartResult.Untrusted("/project"), result)
            assertEquals(listOf("agent-session-start"), sent)
            assertFalse(result.toString().contains("Private"))
        } finally {
            reader.cancelAndJoin()
        }
    }

    @Test fun routesRepliesOutOfOrderAndNeverConfusesEventIdsWithPendingRequests() = runBlocking {
        val incoming = Channel<ByteArray>(4)
        val outgoing = Channel<JSONObject>(4)
        val daemon = LiveDaemon(LiveLines(
            read = { incoming.receive() },
            write = { outgoing.send(JSONObject(it.decodeToString())) },
        ))
        val observed = mutableListOf<String>()
        val reader = launch { daemon.listen { observed.add(it.getString("event")) } }
        try {
            withTimeout(2_000) {
                val a = async { daemon.request("list-agents") }
                val first = outgoing.receive().getString("id")
                val b = async { daemon.resource("sidebar.get") }
                val second = outgoing.receive().getString("id")
                val lines = listOf(
                    """{"event":"notification","id":"$first"}""",
                    """{"id":"$second","ok":true,"result":{"revision":23}}""",
                    """{"id":"$first","ok":true,"data":{"agents":[]}}""",
                ).joinToString("\n", postfix = "\n")
                incoming.send(lines.toByteArray())
                assertEquals(23, b.await().getInt("revision"))
                assertEquals(0, a.await().getJSONArray("agents").length())
                assertEquals(listOf("notification"), observed)
            }
        } finally {
            reader.cancelAndJoin()
        }
    }
}
