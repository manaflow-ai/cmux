package dev.cmux.android

import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SettingsTerminalSizingTest {
    @Test
    fun rosterSeparatesLoadingEmptyAndReady() {
        assertEquals(SizingRosterState.LOADING, sizingRosterState(true, emptyList()))
        assertEquals(SizingRosterState.EMPTY, sizingRosterState(false, emptyList()))
        assertEquals(
            SizingRosterState.READY,
            sizingRosterState(true, listOf(IdentityMac("a", "Mac", true, "team"))),
        )
    }

    @Test
    fun duplicateMacNamesGetStableShortTags() {
        val labels = sizingMacLabels(
            listOf(
                IdentityMac("first-123456", "MacBook Pro", true, "team"),
                IdentityMac("second-abcdef", "MacBook Pro", false, "team"),
                IdentityMac("studio", "Mac Studio", true, "team"),
            ),
        )
        assertEquals("Mac Studio", labels["studio"])
        assertEquals("MacBook Pro 3456", labels["first-123456"])
        assertEquals("MacBook Pro CDEF", labels["second-abcdef"])
    }

    @Test
    fun selectedMacFallsBackWhenRosterRemovesTheSavedID() {
        val roster = listOf(IdentityMac("new", "New Mac", true, "team"))
        assertEquals("new", sizingSelectedMac("gone", roster))
        assertEquals("new", sizingSelectedMac(null, roster))
        assertEquals(null, sizingSelectedMac("gone", emptyList()))
    }

    @Test
    fun priorityOrderValidatesPinsDeduplicatesAndCaps() {
        val stored = listOf("bad", "device:ok", "device:ok", "mac") + List(40) { "device:x$it" }
        val order = normalizedHostSizeOrder(stored, "phone", listOf("device:visible"))
        assertEquals(32, order.size)
        // iOS TerminalSizingPresentation.orderRows takes the stored prefix
        // before deduplicating. The duplicate leaves room for a visible viewer.
        assertEquals(
            listOf("device:ok", "mac") + List(28) { "device:x$it" } + listOf("device:phone", "device:visible"),
            order,
        )
        assertTrue(order.none { it == "bad" })
        assertEquals(order.size, order.distinct().size)
        assertTrue(order.all(::validHostSizeToken))
    }

    @Test
    fun tokenGrammarMatchesTheMacProtocol() {
        assertTrue(validHostSizeToken("mac"))
        assertTrue(validHostSizeToken("device:abc-_.:"))
        assertFalse(validHostSizeToken("device:é"))
        assertFalse(validHostSizeToken("device:"))
        assertFalse(validHostSizeToken("device:has space"))
        assertFalse(validHostSizeToken("device:${"x".repeat(129)}"))
        assertFalse(validHostSizeToken("phone"))
    }

    @Test(expected = IllegalArgumentException::class)
    fun policyDecoderRejectsMissingPolicy() {
        hostSizePolicy(JSONObject())
    }

    @Test
    fun decoderPreservesWireOrderAndPresentationFiltersInvalidTokens() {
        val data = JSONObject().put(
            "policy", JSONObject()
                .put("mode", "future")
                .put("order", JSONArray(listOf("mac", "bad", "device:phone"))),
        )
        // HostSizePolicy.decode reads raw strings. Validation happens in orderRows.
        assertEquals("smallest" to listOf("mac", "bad", "device:phone"), hostSizePolicy(data))
        assertEquals(listOf("mac", "device:phone"), normalizedHostSizeOrder(hostSizePolicy(data).second, "phone"))
        data.put("mac_participants", JSONArray(listOf("mac-view")))
        assertEquals(setOf("mac-view"), hostSizeMacParticipants(data))
        assertTrue(hostSizeMacParticipants(JSONObject().put("mac_participants", JSONArray(listOf("unbound")))).isEmpty())
        data.getJSONObject("policy").put("order", JSONArray().put("mac").put(42))
        assertEquals("smallest" to emptyList<String>(), hostSizePolicy(data))
    }

    @Test
    fun newestQueuedChoiceRunsAfterAnInFlightSave() = runBlocking {
        val started = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val sent = mutableListOf<Pair<String, List<String>>>()
        val confirmed = mutableListOf<Pair<String, List<String>>>()
        val queue = HostSizePolicySaveQueue(
            send = { policy ->
                sent += policy
                if (sent.size == 1) {
                    started.complete(Unit)
                    release.await()
                }
                policy
            },
            onConfirmed = { confirmed += it },
            onNewestFailure = { error -> throw AssertionError(error) },
        )
        assertTrue(queue.offer("smallest" to emptyList()))
        val drain = launch { queue.drain() }
        started.await()
        assertFalse(queue.offer("priority" to listOf("mac")))
        release.complete(Unit)
        drain.join()
        assertEquals(listOf("smallest" to emptyList(), "priority" to listOf("mac")), sent)
        assertEquals(listOf("priority" to listOf("mac")), confirmed)
    }

    @Test
    fun failedNewestChoiceCallsFailureOnlyWhenNoNewerChoiceWaits() = runBlocking {
        val started = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val failure = AtomicBoolean(false)
        var calls = 0
        val queue = HostSizePolicySaveQueue(
            send = { policy ->
                calls++
                if (calls == 1) {
                    started.complete(Unit)
                    release.await()
                    error("old failure")
                }
                error("newest failure")
            },
            onConfirmed = { },
            onNewestFailure = { failure.set(true) },
        )
        assertTrue(queue.offer("smallest" to emptyList()))
        val drain = launch { queue.drain() }
        started.await()
        assertFalse(queue.offer("priority" to listOf("mac")))
        release.complete(Unit)
        drain.join()
        assertTrue(failure.get())
        assertEquals(2, calls)
    }
    @Test
    fun perMacRouteRoundTripsAndBackStopsAtSizingPage() {
        assertEquals("terminal/sizing/mac-1", sizingMacRoute("mac-1"))
        assertEquals("mac-1", sizingMacIDFromPath("terminal/sizing/mac-1"))
        assertEquals(null, sizingMacIDFromPath("terminal/sizing"))
    }
}
