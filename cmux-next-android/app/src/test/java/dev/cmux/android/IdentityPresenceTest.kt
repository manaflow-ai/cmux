package dev.cmux.android

import java.util.UUID
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Headers
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class IdentityPresenceTest {
    @Test fun presenceUsesTheInstalledBuildsOwnSpace() {
        // Read the generated class independently of Kotlin's inlined constants.
        val id = BuildConfig::class.java.getField("APPLICATION_ID").get(null) as String
        assertEquals(id, BuildConfig.APPLICATION_ID)
        val expected = when {
            !BuildConfig.DEBUG -> {
                assertEquals("dev.cmux.android", id)
                null
            }
            id == "dev.cmux.android" -> "dev:android-parity"
            else -> {
                assertTrue(id.matches(Regex("dev[.]cmux[.]android[.]t[a-z0-9]+(?:_[a-z0-9]+)*")))
                "dev:" + id.substringAfterLast('.').drop(1).replace('_', '-')
            }
        }
        assertEquals(expected, IdentityHttp.buildSpace)
        val request = presenceRequest("team-1", UUID.randomUUID().toString(), "offline-fixture", IdentityHttp.buildSpace)
        assertEquals(expected, request.header("X-Cmux-Build-Space"))
    }

    @Test fun linkAndRosterNeverUseTheSameSocketIdentity() {
        val ids = IdentityPhoneIds.restore(null)
        assertNotEquals(ids.link, ids.presence)
        assertEquals(ids.presence, UUID.fromString(ids.presence).toString())
        val record = JSONObject().put("link", ids.link).put("presence", ids.presence)
        assertEquals(ids, IdentityPhoneIds.restore(record))
        for (old in listOf(JSONObject().put("link", ids.link), record.put("presence", ids.link.uppercase()))) {
            val restored = IdentityPhoneIds.restore(old)
            assertEquals(ids.link, restored.link)
            assertNotEquals(ids.link, restored.presence)
        }
    }

    @Test fun websocketRequestHasOneDeviceAndNoTokenInTheUrl() {
        val device = UUID.randomUUID().toString()
        val request = presenceRequest("team-1", device, "offline-fixture", "dev:fixture")
        assertTrue(request.url.isHttps)
        assertEquals("/v1/teams/team-1/signal", request.url.encodedPath)
        assertEquals("deviceId=$device", request.url.encodedQuery)
        assertFalse(request.url.toString().contains("offline-fixture"))
        assertEquals("Bearer offline-fixture", request.header("Authorization"))
        assertEquals("cmux-mobile.v1", request.header("Sec-WebSocket-Protocol"))
        assertEquals("dev:fixture", request.header("X-Cmux-Build-Space"))
        assertNull(presenceRequest("team-1", device, "offline-fixture", null).header("X-Cmux-Build-Space"))
        assertThrows(IllegalArgumentException::class.java) { presenceRequest("../team", device, "", null) }
        assertThrows(IllegalArgumentException::class.java) { presenceRequest("team", "device?x=1", "", null) }
    }

    @Test fun presenceRequiresASingleOfferedWebSocketSubprotocol() {
        fun accepts(vararg selections: String): Boolean {
            val headers = Headers.Builder()
            for (selection in selections) headers.add("sec-websocket-protocol", selection)
            return acceptsPresenceHandshake(headers.build())
        }
        assertTrue(accepts("cmux-mobile.v1"))
        assertFalse(accepts())
        assertFalse(accepts("cmux-mobile.v2"))
        assertFalse(accepts("CMUX-MOBILE.V1"))
        assertFalse(accepts("cmux-mobile.v2", "cmux-mobile.v1"))
        assertFalse(accepts("cmux-mobile.v1", "cmux-mobile.v1"))
        assertFalse(accepts("cmux-mobile.v1, cmux-mobile.v2"))
    }

    @Test fun successfulPingsCannotMaskAMissingHello() {
        val watch = IdentityPresenceWatch(10)
        assertFalse(watch.ready)
        assertFalse(watch.pingDue(10))
        watch.opened(20)
        assertTrue(watch.pingDue(20))
        watch.pong(40)
        assertEquals(9970L, watch.waitMs(40))
        assertFalse(watch.expired(10_009))
        assertTrue(watch.expired(10_010))
    }

    @Test fun helloDoesNotClearAStuckPing() {
        val watch = IdentityPresenceWatch(0)
        watch.opened(100)
        assertTrue(watch.pingDue(100))
        watch.hello()
        assertTrue(watch.ready)
        assertFalse(watch.pingDue(200))
        assertEquals(4_900L, watch.waitMs(200))
        assertFalse(watch.expired(5099))
        assertTrue(watch.expired(5100))
        watch.pong(5_101)
        assertTrue(watch.expired(5_101))
    }

    @Test fun pongSchedulesOnePingOrUsesTheRustBeat() {
        val watch = IdentityPresenceWatch(0)
        watch.opened(2)
        assertTrue(watch.pingDue(2))
        watch.hello()
        watch.pong(30)
        watch.pong(40) // Duplicate pong must not move a scheduled ping.
        assertFalse(watch.pingDue(15_029))
        assertTrue(watch.pingDue(15_030))
        watch.pong(15_042, 864)
        assertFalse(watch.pingDue(15_905))
        assertTrue(watch.pingDue(15_906))
    }

    @Test fun reconnectDelayIsBoundedAndAnActiveDialCanWakeTheWait() = runBlocking {
        assertEquals(listOf(2000L, 4000L, 8000L, 20000L, 20000L), (1..5).map(IdentityPresence::backoff))
        IdentityPresence.dialing() // No replay into the next retry window.
        val retry = async(start = CoroutineStart.UNDISPATCHED) { IdentityPresence.retryAfter(20_000L) }
        assertFalse(retry.isCompleted)
        IdentityPresence.dialing()
        withTimeout(2_000L) { retry.await() }
    }

    @Test fun aStaleOwnerCannotStopItsReplacement() {
        val prior = Job()
        val latest = Job()
        try {
            IdentityPresence.attach(prior)
            IdentityPresence.attach(latest)
            assertTrue(prior.isCancelled)
            assertTrue(latest.isActive)
            IdentityPresence.detach(prior)
            IdentityPresence.stop()
            assertTrue(latest.isCancelled)
        } finally {
            prior.cancel()
            latest.cancel()
            IdentityPresence.stop()
        }
    }

    @Test fun ownPresenceIsGroupedByStableIdEvenWithAmbiguousPhoneNames() {
        fun item(id: String, name: String) = JSONObject().put("deviceId", id)
            .put("teamId", "a").put("kind", "phone").put("name", name)
        val source = JSONArray().put(item("own", "Phone")).put(item("other", "Phone"))
            .put(item("companion", "Phone (presence)"))
        val devices = groupedDevices(source, "own", "companion")
        assertEquals(listOf("own", "companion"), devices.first().ids)
        assertEquals(listOf("other"), devices.last().ids)
    }
}
