package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class StreamHubSessionTest {
    private val mac = StreamHubMac("host-a", "Mac", online = true, shared = true)
    private fun answer(id: String = "abc", scope: String = "view") =
        JSONObject().put("id", id).put("scope", scope)

    private fun push(id: String = "abc", scope: String = "view") =
        JSONObject().put("type", "session.ticket").put("sessionId", id)
            .put("peer", JSONObject().put("id", mac.id)).put("role", "viewer").put("scope", scope)

    @Test fun ticketBeforeRequestResponseWaitsForSessionBinding() {
        val request = StreamHubRequest(mac, viewOnly = false)
        val ticket = push()
        assertFalse(request.matches(push("wrong")))
        assertFalse(request.matches(ticket))
        assertSame(ticket, request.bind(answer()))
        assertTrue(request.matches(ticket))
        assertFalse(request.matches(push("wrong")))
    }

    @Test fun prematureRevocationNeverReopensSession() {
        for (kind in listOf("session.ended", "session.revoked", "session.denied")) {
            val request = StreamHubRequest(mac, viewOnly = false)
            val terminal = JSONObject().put("type", kind).put("sessionId", "abc")
            assertFalse(request.matches(push()))
            assertFalse(request.matches(terminal))
            assertFalse(request.matches(push()))
            assertSame(terminal, request.bind(answer()))
            assertTrue(request.matches(terminal))
        }
    }

    @Test fun staleUnsolicitedOrBroaderTicketsAreRejected() {
        val request = StreamHubRequest(mac, viewOnly = true)
        assertFalse(request.matches(push(scope = "full")))
        assertNull(request.bind(answer()))
        assertFalse(request.matches(push().put("pushed", true)))
        assertFalse(request.matches(push().put("role", "host")))
        assertFalse(request.matches(push().put("peer", JSONObject().put("id", "host-b"))))
        assertFalse(request.matches(push(scope = "ask")))
        assertFalse(request.matches(push(scope = "full")))
        assertFalse(request.matches(push().put("type", "session.request")))
        assertTrue(request.matches(push()))
    }

    @Test fun hostCanLowerRequestedScopeBeforeBinding() {
        val request = StreamHubRequest(mac, viewOnly = false)
        assertFalse(request.matches(push(scope = "full")))
        val early = requireNotNull(request.bind(answer(scope = "view")))
        assertFalse(request.matches(early))
        assertTrue(request.matches(push(scope = "view")))
    }

    @Test fun grantedViewOnlyCannotBeRaisedOnReattachment() {
        val request = StreamHubRequest(mac, viewOnly = false)
        request.bind(answer(scope = "full"))
        assertTrue(request.matches(push(scope = "view")))
        assertFalse(request.matches(push(scope = "full")))
    }

    @Test fun sessionIdCannotChangeEndpoint() {
        assertThrows(IllegalArgumentException::class.java) {
            StreamHubRequest(mac, viewOnly = false).bind(answer("bad/../id"))
        }
    }

    @Test fun unknownPermissionsRemainAskUntilConfirmedForThisViewer() {
        val rows = JSONArray().put(JSONObject().put("viewerId", "a").put("scope", "full"))
            .put(JSONObject().put("viewerId", "b").put("scope", "none"))
            .put(JSONObject().put("viewerId", "c").put("scope", "unsupported"))
        val list = JSONObject().put("permissions", rows)
        assertEquals("ask", streamViewerAccess(JSONObject(), "a"))
        assertEquals("full", streamViewerAccess(list, "a"))
        assertEquals("none", streamViewerAccess(list, "b"))
        assertEquals("ask", streamViewerAccess(list, "c"))
        assertEquals("ask", streamViewerAccess(list, "missing"))
    }
}
