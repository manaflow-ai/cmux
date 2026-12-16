package dev.cmux.android

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.cmux_mobile_link_ffi.ChannelMessage
import uniffi.cmux_mobile_link_ffi.retryDelayMs

private class RecoverySplitPort : AcpmuxSplitPort {
    override val id: UInt = 11u
    override val hasSecondConnection = true
    override val secondOnChatLane = true
    override val hasBodyConnection = true
    override val bodyOnBodyLane = true
    private val inbound = Channel<ChannelMessage>(64)
    var closed = false
    val methods = mutableListOf<String>()
    var response: (JSONObject) -> JSONObject = { JSONObject() }

    override suspend fun send(data: ByteArray) {
        val request = JSONObject(data.decodeToString())
        val id = request.optInt("id", -1)
        if (id < 0) return
        methods.add(request.getString("method"))
        val result = if (request.optString("method") == "initialize") {
            JSONObject().put("_meta", JSONObject().put("acpmux", JSONObject().put("personInstance", "same-mac")))
        } else response(request)
        inbound.send(ChannelMessage.Data(JSONObject().put("id", id).put("result", result)
            .toString().toByteArray()))
    }

    override suspend fun receive(): ChannelMessage = inbound.receive()
    override suspend fun setOnScreen(sessions: List<String>) = Unit
    override suspend fun chatsToMove(): List<String> = emptyList()
    override suspend fun close(code: String, reason: String) { closed = true; inbound.close() }
    override fun close() { closed = true; inbound.close() }
}

/** Exercise the actual subscription, decoding and Rust retry paths. Virtualize elapsed time
 * and the remote endpoint so the suite needs neither credentials nor a second device. */
@RunWith(AndroidJUnit4::class)
class LiveRecoveryTest {
    @Before fun initializeRust() {
        LinkTransport.init(InstrumentationRegistry.getInstrumentation().targetContext)
    }

    @Test fun daemonReattachesAfterTenAndSixtySecondOutages() = runBlocking {
        for (outage in listOf(10_000L, 60_000L)) {
            var elapsed = 0L
            var running = true
            var drops = 0
            val rows = mutableListOf<Long>()
            val commands = mutableListOf<String>()
            followLiveChannel(
                allowed = { running },
                onUnavailable = { drops++ },
                waitForRetry = { count ->
                    elapsed += retryDelayMs(count).toLong()
                    assertTrue("Exceeded the reconnect deadline", elapsed <= outage + 30_000)
                },
            ) { ready ->
                if (elapsed in 1L until outage) throw LinkFailure("closed")
                val id = if (elapsed == 0L) 1L else 2L
                coroutineScope {
                    val incoming = Channel<ByteArray>(2)
                    val daemon = LiveDaemon(LiveLines({ incoming.receive() }, { bytes ->
                        val sent = JSONObject(bytes.decodeToString())
                        val method = sent.getString("cmd")
                        commands.add(method)
                        val reply = if (method == "list-workspaces")
                            JSONObject("""{"workspaces":[{"id":$id}]}""") else JSONObject()
                        val line = JSONObject().put("ok", true).put("id", sent.getString("id")).put("data", reply)
                        incoming.send((line.toString() + "\n").toByteArray())
                    }))
                    val reader = launch { daemon.listen {} }
                    try {
                        daemon.request("subscribe")
                        val snapshot = LiveTree("mac", emptySet()).refresh { daemon.request("list-workspaces", it) }
                        rows.add(snapshot.single().getLong("id"))
                        ready()
                    } finally {
                        reader.cancelAndJoin()
                    }
                }
                if (id == 1L) throw LinkFailure("closed")
                running = false
            }
            assertTrue(drops > 1)
            assertTrue(elapsed in outage..(outage + 30_000L))
            assertEquals(listOf(1L, 2L), rows)
            assertEquals(listOf("subscribe", "list-workspaces", "subscribe", "list-workspaces"), commands)
        }
    }

    @Test fun agentChannelReopensWithoutReplacingTheMac() = runBlocking {
        val methods = mutableListOf<String>()
        val visible = mutableListOf<List<String>>()
        var channels = 0
        var running = true
        followLiveChannel(
            allowed = { running },
            onUnavailable = {
                assertTrue(it is java.io.IOException)
                assertEquals(listOf("held prompt"), visible.last())
            },
            waitForRetry = { assertEquals(1u, it) },
        ) { ready ->
            channels++
            assertTrue(channels <= 2)
            val port = RecoverySplitPort()
            port.response = { request ->
                val method = request.getString("method")
                when (method) {
                    "_acpmux/attach" -> {
                        val params = request.getJSONObject("params")
                        assertEquals("chat", params.getString("sessionId"))
                        assertTrue(params.getBoolean("eventStream"))
                        val response = JSONObject("""{"events":[{"seq":1,"dir":"mux","kind":"user_message",
                            "sessionId":"chat","msg":{"turnId":"one","text":"held prompt"}}]}""")
                        if (channels == 2) response.getJSONArray("events").put(JSONObject("""{"seq":2,"dir":"in",
                            "sessionId":"chat","msg":{"update":{"sessionUpdate":"agent_message_chunk",
                            "content":{"text":"reply after restart"}}}}"""))
                        response
                    }
                    else -> error("Unexpected agent request")
                }
            }
            val hub = AgentHub(AcpmuxSplitChannel(port)) { true }
            val rpc = AgentRpc(hub)
            rpc.initialize()
            assertEquals("same-mac", rpc.personInstance)
            val page = AgentPage.read(rpc.request("_acpmux/attach", agentPageRequest("chat")), "chat")
            val history = AgentHistory("chat", page)
            methods.addAll(port.methods)
            visible.add(history.rows().map { it.text })
            ready()
            // A clean EOF from an acpmux restart. The live Mac transport remains in place.
            try {
                if (channels == 1) {
                    port.close()
                    rpc.read()
                    org.junit.Assert.fail("Unexpected frame after EOF")
                }
                running = false
            } finally {
                rpc.close()
                hub.close()
            }
        }
        assertEquals(2, channels)
        assertEquals(listOf("initialize", "_acpmux/attach", "initialize", "_acpmux/attach"), methods)
        assertEquals(listOf("held prompt", "reply after restart"), visible.last())
    }

    @Test fun shortAppSwitchProbesAndKeepsTheAuthenticatedLink() = runBlocking {
        val activity = MutableStateFlow(LiveActivity.ACTIVE)
        val events = Channel<String>(Channel.UNLIMITED)
        var now = 0L
        var generation = 0
        var attached = false
        val session = launch {
            followLiveLifecycle(
                activity,
                probe = { events.send("probe-$generation") },
                disconnect = { attached = false; events.send("closed-$generation") },
                now = { now },
                wait = { ms -> events.send("grace-$ms"); awaitCancellation() },
            ) {
                if (!attached) generation++
                attached = true
                events.send("attached-$generation")
                try {
                    awaitCancellation()
                } finally {
                    events.trySend("unsubscribed-$generation")
                }
            }
        }
        try {
            withTimeout(3_000) {
                assertEquals("attached-1", events.receive())
                activity.value = LiveActivity.AWAY
                assertEquals("unsubscribed-1", events.receive())
                assertEquals("grace-20000", events.receive())
                now += 19_999
                activity.value = LiveActivity.ACTIVE
                assertEquals("probe-1", events.receive())
                assertEquals("attached-1", events.receive())
                activity.value = LiveActivity.AWAY
                assertEquals("unsubscribed-1", events.receive())
                assertEquals("grace-20000", events.receive())
                // A process suspended longer than the grace period can wake before its timer.
                now += 20_000
                activity.value = LiveActivity.ACTIVE
                assertEquals("closed-1", events.receive())
                assertEquals("attached-2", events.receive())
                activity.value = LiveActivity.STOPPED
                assertEquals("unsubscribed-2", events.receive())
                assertEquals("closed-2", events.receive())
            }
        } finally {
            session.cancelAndJoin()
        }
        assertFalse(attached)
    }

    @Test fun approvalFailuresAndCancellationNeverOpenAnotherChannel() = runBlocking {
        for (error in listOf(
            IdentityError("Approval declined.", IdentityIssue.DECLINED),
            LinkFailure("unauthorized"), LiveError("unpaired"), CancellationException(),
        )) {
            var attempts = 0
            try {
                followLiveChannel(onUnavailable = {}, waitForRetry = { fail("Unexpected retry") }) {
                    attempts++
                    throw error
                }
                assertFalse(error is CancellationException)
            } catch (cancelled: CancellationException) {
                assertSame(error, cancelled)
            }
            assertEquals(1, attempts)
        }
    }
}
