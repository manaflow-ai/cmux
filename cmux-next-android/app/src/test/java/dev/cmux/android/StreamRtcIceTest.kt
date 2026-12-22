package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class StreamRtcIceTest {
    private fun ticket(vararg servers: JSONObject) =
        JSONObject().put("ice", JSONArray(servers.toList()))

    @Test fun acceptsHubUrlsAndSeparatesRelayCredentialsFromStun() {
        val stun = "stun:stun.example:3478"
        val relay = listOf("turn:relay.example:3478?transport=udp", "turns:relay.example:443?transport=tcp")
        val entry = JSONObject().put("urls", JSONArray(listOf(stun) + relay))
            .put("username", "demo").put("credential", "synthetic")
        val servers = streamRtcIce(ticket(entry))
        assertEquals(2, servers.size)
        assertEquals(listOf(stun), servers.first().urls)
        assertEquals("", servers.first().username)
        assertEquals("", servers.first().password)
        assertEquals(relay, servers.last().urls)
        assertEquals("demo", servers.last().username)
        assertEquals("synthetic", servers.last().password)
    }

    @Test fun acceptsSingleUrlAndIpv6AsOnIos() {
        val urls = listOf("stun:[2001:db8::1]:3478", "stuns:stun.example")
        val servers = streamRtcIce(ticket(*urls.map { JSONObject().put("urls", it) }.toTypedArray()))
        assertEquals(urls, servers.flatMap { it.urls })
    }

    @Test fun rejectsInvalidUrisAndCredentialsWithoutSubstitutingOtherServers() {
        val malformed = listOf(
            "turn:relay.example/path", "turn://relay.example", "turn:user@relay.example",
            "turn:relay.example#fragment", "turn:relay.example?transport=other",
            "turn:relay.example:0", "turn:relay.example:65536", "turn:relay.example:",
            "turns:relay.example?transport=udp", "http://relay.example", "stun:",
            "stun:relay.example?transport=tcp", "stun:a%20b", "stun:space here",
        )
        val badUrls = JSONObject().put("urls", JSONArray(malformed)).put("username", "demo").put("credential", "test")
        val missing = JSONObject().put("urls", "turn:relay.example")
        val malformedCredential = JSONObject().put("urls", "turn:relay.example")
            .put("username", "demo").put("credential", "invalid\nvalue")
        assertTrue(streamRtcIce(ticket(badUrls, missing, malformedCredential)).isEmpty())
        assertTrue(streamRtcIce(JSONObject()).isEmpty())
    }
}
