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
}
