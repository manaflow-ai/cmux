package dev.cmux.android

import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.cmux_mobile_link_ffi.ChannelMessage

internal class FakeSplitPort : AcpmuxSplitPort {
    override val id: UInt = 7u
    override var hasSecondConnection = true
    override var secondOnChatLane = true
    override var hasBodyConnection = true
    override var bodyOnBodyLane = true
    val sent = CopyOnWriteArrayList<JSONObject>()
    val active = CopyOnWriteArrayList<List<String>>()
    private val inbound = Channel<ChannelMessage>(64)
    var closed = false
    var oversizedAttachment = false
    var response: (JSONObject) -> JSONObject = { JSONObject() }
    var onSend: suspend (JSONObject) -> Unit = {}

    override suspend fun send(data: ByteArray) {
        val packet = JSONObject(data.toString(Charsets.UTF_8))
        sent += packet
        val id = packet.optInt("id", -1)
        if (id < 0) return
        val method = packet.optString("method")
        onSend(packet)
        if (oversizedAttachment && method == "_acpmux/attachment") {
            val oversized = JSONObject().put("id", id)
                .put("result", JSONObject().put("data", "A".repeat(agentPhotoPacketLimit)))
            inbound.send(ChannelMessage.Data(oversized.toString().toByteArray()))
            return
        }
        val result = if (method == "initialize") {
            JSONObject().put("_meta", JSONObject().put("acpmux", JSONObject()
                .put("personInstance", "person-1")
                .put("capabilities", org.json.JSONArray().put("read-through-v1"))))
        } else response(packet)
        inbound.send(ChannelMessage.Data(
            JSONObject().put("jsonrpc", "2.0").put("id", id).put("result", result)
                .toString().toByteArray(),
        ))
    }

    override suspend fun receive(): ChannelMessage = inbound.receive()
    override suspend fun setOnScreen(sessions: List<String>) { active += sessions }
    override suspend fun chatsToMove(): List<String> = emptyList()
    override suspend fun close(code: String, reason: String) { closed = true; inbound.close() }
    override fun close() { closed = true; inbound.close() }

    suspend fun notification(method: String, params: JSONObject = JSONObject()) {
        inbound.send(ChannelMessage.Data(JSONObject().put("jsonrpc", "2.0")
            .put("method", method).put("params", params).toString().toByteArray()))
    }
}

class AgentHubTest {
    @Test fun concurrentRequestsUseOnePumpAndDistinctIds() = runBlocking {
        val port = FakeSplitPort()
        val hub = AgentHub(AcpmuxSplitChannel(port)) { true }
        val first = async { hub.request("first", JSONObject()) }
        val second = async { hub.request("second", JSONObject()) }
        first.await()
        second.await()
        assertEquals(3, port.sent.size) // initialize plus both requests
        assertEquals(setOf(1, 2, 3), port.sent.map { it.optInt("id") }.toSet())
        hub.close()
        assertTrue(port.closed)
    }

    @Test fun notificationsAreBroadcastToEachLongLivedView() = runBlocking {
        val port = FakeSplitPort()
        val hub = AgentHub(AcpmuxSplitChannel(port)) { true }
        hub.initialize()
        val first = hub.view()
        val second = hub.view()
        port.notification("_acpmux/event", JSONObject().put("sessionId", "s1"))
        assertEquals("_acpmux/event", first.receive().optString("method"))
        assertEquals("s1", second.receive().optJSONObject("params")?.optString("sessionId"))
        first.close()
        second.close()
        hub.close()
    }

    @Test fun openSessionIsSortedAndDoesNotRepeatTheSameHint() = runBlocking {
        val port = FakeSplitPort()
        val hub = AgentHub(AcpmuxSplitChannel(port)) { true }
        hub.initialize()
        hub.openSession("z")
        hub.openSession("a")
        hub.openSession("z")
        assertEquals(listOf("a", "z"), port.active.last())
        assertEquals(2, port.sent.count { it.optString("method") == "_cmux/open_chats" })
        hub.close()
    }

    @Test fun ownerFenceRejectsLateOperationsAndClosesViews() = runBlocking {
        val port = FakeSplitPort()
        var owner = true
        val hub = AgentHub(AcpmuxSplitChannel(port)) { owner }
        hub.initialize()
        owner = false
        assertThrows(LinkFailure::class.java) { runBlocking { hub.request("read", JSONObject()) } }
        hub.close()
        assertTrue(port.closed)
    }

    @Test fun simultaneousReadersReferenceCountOneSession() = runBlocking {
        val port = FakeSplitPort()
        val hub = AgentHub(AcpmuxSplitChannel(port)) { true }
        hub.initialize()
        hub.openSession("s1")
        hub.openSession("s1")
        hub.closeSession("s1")
        assertEquals(listOf("s1"), port.active.last())
        hub.closeSession("s1")
        assertEquals(emptyList<String>(), port.active.last())
        hub.close()
    }

    @Test fun viewsRouteOnlyTheirSessionAndBothReceiveGlobalLagged() = runBlocking {
        val port = FakeSplitPort()
        val hub = AgentHub(AcpmuxSplitChannel(port)) { true }
        hub.initialize()
        val first = hub.view().also { it.filterSession("s1") }
        val second = hub.view().also { it.filterSession("s2") }
        port.notification("_acpmux/event", JSONObject().put("sessionId", "s1"))
        assertEquals("s1", first.receive().optJSONObject("params")?.optString("sessionId"))
        port.notification("_acpmux/event", JSONObject().put("sessionId", "s2"))
        assertEquals("s2", second.receive().optJSONObject("params")?.optString("sessionId"))
        port.notification("_acpmux/lagged", JSONObject().put("dropped", 1))
        assertEquals("_acpmux/lagged", first.receive().optString("method"))
        assertEquals("_acpmux/lagged", second.receive().optString("method"))
        first.close()
        second.close()
        hub.close()
    }

    @Test fun initializeAdvertisesCompactAcpmuxForms() = runBlocking {
        val port = FakeSplitPort()
        val hub = AgentHub(AcpmuxSplitChannel(port)) { true }
        hub.initialize()
        val initialize = port.sent.first { it.optString("method") == "initialize" }
        val meta = initialize.optJSONObject("params")?.optJSONObject("_meta")?.optJSONObject("acpmux")
        assertTrue(meta?.optBoolean("chunkDeltas") == true)
        assertTrue(meta?.optBoolean("sessionChangedDelta") == true)
        hub.close()
    }

    @Test fun hubRebuildsCompactChunkAsAnEvent() = runBlocking {
        val port = FakeSplitPort()
        val hub = AgentHub(AcpmuxSplitChannel(port)) { true }
        hub.initialize()
        val view = hub.view()
        port.notification("_acpmux/event", JSONObject()
            .put("sessionId", "s1").put("seq", 2).put("at", 100).put("chunkRef", 9)
            .put("msg", JSONObject().put("params", JSONObject().put("update", JSONObject()
                .put("content", JSONObject().put("text", "first"))))))
        val first = view.receive()
        assertEquals("_acpmux/event", first.optString("method"))
        assertEquals("first", first.optJSONObject("params")?.optJSONObject("msg")
            ?.optJSONObject("params")?.optJSONObject("update")?.optJSONObject("content")?.optString("text"))
        port.notification("_acpmux/chunk", JSONObject().put("ref", 9).put("seq", 3).put("dt", 25).put("text", "next"))
        val second = view.receive()
        assertEquals("_acpmux/event", second.optString("method"))
        assertEquals(125, second.optJSONObject("params")?.optInt("at"))
        assertEquals("next", second.optJSONObject("params")?.optJSONObject("msg")
            ?.optJSONObject("params")?.optJSONObject("update")?.optJSONObject("content")?.optString("text"))
        view.close()
        hub.close()
    }

    @Test fun rowPatchGapRequestsResyncAndFallsBackToTargetedLag() = runBlocking {
        val port = FakeSplitPort()
        val hub = AgentHub(AcpmuxSplitChannel(port)) { true }
        hub.initialize()
        val view = hub.view().also { it.filterSession("s1") }
        port.response = { packet ->
            if (packet.optString("method") == "_acpmux/session_resync") JSONObject().put("sent", false)
            else JSONObject()
        }
        port.notification("_acpmux/session_changed", JSONObject().put("sessionId", "s1").put("rowSeq", 1)
            .put("session", JSONObject().put("sessionId", "s1").put("preview", "one")))
        port.notification("_acpmux/session_patch", JSONObject().put("sessionId", "s1")
            .put("rowSeq", 3).put("baseRowSeq", 2).put("patch", JSONObject().put("preview", "lost")))
        val lagged = kotlinx.coroutines.withTimeout(5_000) { view.receive() }
        assertEquals("_acpmux/lagged", lagged.optString("method"))
        assertEquals("s1", lagged.optJSONObject("params")?.optString("sessionId"))
        assertEquals(1, port.sent.count { it.optString("method") == "_acpmux/session_resync" })
        view.close()
        hub.close()
    }

    @Test fun rowPatchResyncWholeRowClearsGapWithoutLag() = runBlocking {
        val port = FakeSplitPort()
        val hub = AgentHub(AcpmuxSplitChannel(port)) { true }
        hub.initialize()
        val view = hub.view()
        val transcript = hub.view().also { it.filterSession("s1") }
        port.response = { packet ->
            if (packet.optString("method") == "_acpmux/session_resync") JSONObject().put("sent", true)
            else JSONObject()
        }
        port.onSend = { packet ->
            if (packet.optString("method") == "_acpmux/session_resync") {
                port.notification("_acpmux/session_changed", JSONObject()
                    .put("sessionId", "s1").put("rowSeq", 3)
                    .put("session", JSONObject().put("sessionId", "s1").put("preview", "recovered")))
            }
        }
        port.notification("_acpmux/session_changed", JSONObject().put("sessionId", "s1").put("rowSeq", 1)
            .put("session", JSONObject().put("sessionId", "s1").put("preview", "one")))
        kotlinx.coroutines.withTimeout(5_000) { view.receive() }
        port.notification("_acpmux/session_patch", JSONObject().put("sessionId", "s1")
            .put("rowSeq", 3).put("baseRowSeq", 2).put("patch", JSONObject().put("preview", "lost")))
        val recovered = kotlinx.coroutines.withTimeout(5_000) { view.receive() }
        assertEquals("_acpmux/session_changed", recovered.optString("method"))
        assertEquals("recovered", recovered.optJSONObject("params")?.optJSONObject("session")?.optString("preview"))
        assertEquals(1, port.sent.count { it.optString("method") == "_acpmux/session_resync" })
        // A transcript subscriber must see neither directory rows nor spurious lag.
        port.notification("_acpmux/event", JSONObject().put("sessionId", "s1"))
        val next = kotlinx.coroutines.withTimeout(5_000) { transcript.receive() }
        assertEquals("_acpmux/event", next.optString("method"))
        transcript.close()
        view.close()
        hub.close()
    }

    @Test fun harnessChangesReachFilteredViewsAsLinkWideCatalogUpdates() = runBlocking {
        val port = FakeSplitPort()
        val hub = AgentHub(AcpmuxSplitChannel(port)) { true }
        hub.initialize()
        val view = hub.view().also { it.filterSession("s1") }
        port.notification("_acpmux/harnesses_changed", JSONObject().put("harness", "codex"))
        assertEquals("_acpmux/harnesses_changed", view.receive().optString("method"))
        view.close()
        hub.close()
    }
}
