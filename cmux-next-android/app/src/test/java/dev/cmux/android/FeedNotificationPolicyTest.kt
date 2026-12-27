package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class FeedNotificationPolicyTest {
    private fun post(id: String, at: Long = 120L, kind: AgentRowKind = AgentRowKind.RESPONSE) =
        FeedPost(id, "mac", "workspace", "session", "agent", AgentRow(id, kind, "content"), at)

    @Test fun neverAnnounceArchiveReplaysOrFutureEvents() {
        val cursor = NoticeCursor(100)
        assertTrue(cursor.arrivals(listOf(post("initial")), 140).isEmpty())
        val next = listOf(post("earlier", 3), post("fresh"), post("future", 201), post("initial"),
            post("terminal").copy(terminal = true), post("read").copy(acknowledged = true))
        assertEquals(listOf(post("fresh")), cursor.arrivals(next, 200))
        assertTrue(cursor.arrivals(next, 300).isEmpty())
        assertTrue(cursor.arrivals(listOf(post("fresh").copy(row = AgentRow("fresh", AgentRowKind.RESPONSE,
            "Rehydrated answer"))), 305).isEmpty())
    }

    @Test fun previewsRequireExplicitOptInAndStayHiddenWhenLocked() {
        val value = "some\noutput\u202e"
        assertFalse(noticeBody(value, false, false).contains("some"))
        assertFalse(noticeBody(value, true, true).contains("output"))
        assertEquals("some output", noticeBody(value, true, false))
        assertEquals(359, noticeBody("a".repeat(359) + "🎉", true, false).length)
    }

    @Test fun levelsMatchSettingsAndDoNotResurrectResolvedRequests() {
        assertEquals(NoticeLevel.FINISHED, NoticeLevel.saved(null))
        assertEquals(NoticeLevel.FINISHED, NoticeLevel.saved("garbage"))
        assertEquals(NoticeLevel.NEEDED, NoticeLevel.saved("needed"))
        assertEquals(NoticeLevel.ALL, NoticeLevel.saved("everything"))
        val request = post("permission", kind = AgentRowKind.PERMISSION)
        assertEquals(NoticeLevel.NEEDED, request.noticeKind()?.level)
        assertNull(request.copy(row = request.row.copy(resolved = "Answered")).noticeKind())
        val shell = post("terminal").copy(terminal = true)
        assertEquals(NoticeKind.TERMINAL, shell.noticeKind())
        assertEquals(NoticeKind.INPUT, shell.copy(needsInput = true).noticeKind())
        assertEquals(NoticeKind.FINISHED, shell.copy(agentSession = "session").noticeKind())
        assertEquals(NoticeLevel.ALL, post("error", kind = AgentRowKind.FAILED).noticeKind()?.level)
    }

    @Test fun categoriesComeFromRustAndOnlyInviteReviewInApp() {
        val categories = noticeCategories { operation, request ->
            assertEquals("categories", operation)
            assertEquals("{}", request)
            """{"categories":[{"id":"FEED_APPROVE","actions":[{"id":"FEED_ALLOW"},{"id":"FEED_DENY"}]},
                {"id":"FEED_QUESTION","actions":[{"id":"FEED_REPLY"}]}]}"""
        }
        assertEquals("Review request", noticeAction(NoticeKind.PERMISSION, categories))
        assertEquals("Answer in cmux", noticeAction(NoticeKind.QUESTION, categories))
        assertNull(noticeAction(NoticeKind.PERMISSION, emptyMap()))
        assertNull(noticeAction(NoticeKind.FAILED, categories))
        assertNull(noticeAction(NoticeKind.INPUT, categories))
    }

    @Test fun serviceOptInBelongsToExactlyOneConnectedMacAndTeam() {
        val target = NoticeTarget("personal", "laptop")
        val status = mapOf("laptop" to LiveStatus.CONNECTED, "desktop" to LiveStatus.CONNECTED)
        assertTrue(target.matches("personal", "laptop", status))
        assertFalse(target.matches("personal", "desktop", status))
        assertFalse(target.matches("work", "laptop", status))
        assertFalse(target.matches(null, "laptop", status))
        assertFalse(target.matches("personal", null, status))
        assertFalse(target.matches("personal", "laptop", emptyMap()))
        for (state in listOf(LiveStatus.OFFLINE, LiveStatus.CONNECTING, LiveStatus.FAILED)) {
            assertFalse(target.matches("personal", "laptop", status + ("laptop" to state)))
        }
    }

    @Test fun stableOpaqueTagsAreScopedToThePostingMac() {
        assertNotEquals(noticeTag("a", "bc"), noticeTag("ab", "c"))
        assertNotEquals(noticeTag("mac-1", "event"), noticeTag("mac-2", "event"))
        assertEquals(noticeTag("mac", "event"), noticeTag("mac", "event"))
        assertTrue(noticeTag("mac", "event").matches(Regex("cmux[.]events[.][0-9a-f]{64}")))
    }
}
