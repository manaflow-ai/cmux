package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class FeedTimelineTest {
    private fun post(id: String, kind: AgentRowKind = AgentRowKind.RESPONSE) = FeedPost(
        id, "Mac", "Project", "1", "Claude", AgentRow(id, kind, "body $id"), 1000L,
        workspaceId = "workspace", sourceMac = "mac-a",
    )

    @Test fun defaultFeedMatchesTheTwoPendingRequestsInIosMockItems() {
        val posts = FeedSamples.posts(10_000_000L)
        val waiting = posts.filter { FeedFilter.NEEDS_YOU.accepts(it) }
        assertEquals(listOf("f-question", "f-permission"), waiting.map { it.id })
        assertEquals(listOf(AgentRowKind.QUESTION, AgentRowKind.PERMISSION), waiting.map { it.row.kind })
        assertTrue(posts.first().takesReply)
        assertEquals(listOf(FeedAction.DECLINE, FeedAction.ANSWER), posts.first().swipeActions(false))
    }

    @Test fun freshQuestionsStartAtReleaseAndThePermissionShowsItsExactOptions() {
        val posts = FeedSamples.posts(10_000_000L)
        val asks = posts.filter(FeedFilter.NEEDS_YOU::accepts)
        assertEquals(listOf("Release", "Changelog", "Notify"), asks.first().row.questions.map { it.header })
        val permission = asks.last()
        assertEquals(listOf(FeedAction.ALLOW, FeedAction.ALWAYS_ALLOW, FeedAction.DENY), permission.permissionActions())
        assertFalse(permission.acceptsDecision(FeedAction.ALWAYS_DENY))
        assertEquals(listOf(FeedAction.DENY, FeedAction.ALLOW), permission.swipeActions(false))
        assertFalse(permission.copy(terminal = true).acceptsDecision(FeedAction.ALWAYS_ALLOW))
        assertTrue(permission.copy(row = permission.row.copy(resolved = "Denied")).permissionActions().isEmpty())
    }

    @Test fun permissionButtonOrderComesFromTheActualMacRequest() {
        val request = JSONObject("""{
            "toolCall":{"title":"Allow changes?"},
            "options":[{"kind":"reject_always","optionId":"always-no"},
                       {"kind":"allow_once","optionId":"yes"},
                       {"kind":"allow_always","optionId":"always-yes"},
                       {"kind":"reject_once","optionId":"no"}]
        }""")
        val permission = post("a").copy(row = agentPermissionRow("p", request))
        assertEquals(listOf(FeedAction.ALWAYS_DENY, FeedAction.ALLOW, FeedAction.ALWAYS_ALLOW, FeedAction.DENY),
            permission.permissionActions())
        assertEquals(listOf(FeedAction.DENY, FeedAction.ALLOW), permission.swipeActions(false))
        request.getJSONArray("options").remove(3)
        request.getJSONArray("options").remove(1)
        val lasting = permission.copy(row = agentPermissionRow("p", request)).swipeActions(false)
        assertEquals(listOf(FeedAction.ALWAYS_DENY, FeedAction.ALWAYS_ALLOW), lasting)
        assertNull(feedSwipeResult(380f, 390, 164f, lasting))
    }

    @Test fun foldsOnlyAdjacentChatUpdatesFromTheSameMacAndWorkspace() {
        val posts = listOf(
            post("a"), post("b"), post("c").copy(sourceMac = "mac-b"),
            post("d"), post("e").copy(tabId = "2"), post("f").copy(workspaceId = "other"),
            post("g"), post("h", AgentRowKind.QUESTION), post("i"), post("j"), post("k"),
        )
        val stacks = feedStacks(posts, FeedFilter.ALL, emptySet(), emptySet(), setOf("j"))
        assertEquals(listOf("a", "c", "d", "e", "f", "g", "h", "i", "j", "k"), stacks.map { it.head.id })
        assertEquals(listOf("b"), stacks.flatMap { it.older.map(FeedPost::id) })
    }

    @Test fun filtersExcludeArchivedAndMutedPostsAndResolvedRequests() {
        val ask = post("q", AgentRowKind.QUESTION)
        val warning = post("w", AgentRowKind.NOTICE).copy(terminal = true, needsInput = true)
        val posts = listOf(
            post("done"), post("muted").copy(workspaceId = "other"), post("p", AgentRowKind.PERMISSION),
            post("ok"), ask, warning, post("failure", AgentRowKind.FAILED),
            ask.copy(id = "resolved", row = ask.row.copy(resolved = "Answered")),
        )
        fun result(filter: FeedFilter) = feedStacks(posts, filter, setOf("done"), setOf("other"), emptySet())
            .flatMap { listOf(it.head.id) + it.older.map(FeedPost::id) }
        assertEquals(listOf("p", "ok", "q", "w", "failure", "resolved"), result(FeedFilter.ALL))
        assertEquals(listOf("p", "q", "w"), result(FeedFilter.NEEDS_YOU))
        assertEquals(listOf("ok"), result(FeedFilter.FINISHED))
        assertEquals(listOf("failure"), result(FeedFilter.ERRORS))
    }

    @Test fun fullSwipeNeverApprovesOrSubmits() {
        val request = post("a", AgentRowKind.PERMISSION)
        val question = post("b", AgentRowKind.QUESTION)
        fun swipe(actions: List<FeedAction>) = feedSwipeResult(385f, 390, 164f, actions)
        assertEquals(FeedAction.DENY, swipe(request.swipeActions(false)))
        assertEquals(FeedAction.DECLINE, swipe(question.swipeActions(false)))
        assertEquals(FeedAction.DONE, swipe(post("c").swipeActions(true)))
        assertFalse(request.acceptsDecision(FeedAction.ALWAYS_ALLOW))
        assertFalse(request.copy(terminal = true).acceptsDecision(FeedAction.ALWAYS_ALLOW))
        assertTrue(request.copy(terminal = true, offersAlways = true).acceptsDecision(FeedAction.ALWAYS_ALLOW))
        assertFalse(request.acceptsDecision(FeedAction.OPEN))
        assertFalse(request.acceptsDecision(FeedAction.DONE))
        assertFalse(question.acceptsDecision(FeedAction.ALLOW))
        assertFalse(question.acceptsDecision(FeedAction.ANSWER))
        val onlyAllow = request.copy(row = request.row.copy(permissionId = "p", allowOptionId = "allow"))
        assertEquals(listOf(FeedAction.ALLOW), onlyAllow.swipeActions(false))
        assertNull(swipe(onlyAllow.swipeActions(false)))
        assertNull(swipe(listOf(FeedAction.ALWAYS_ALLOW)))
        assertNull(swipe(request.swipeActions(false).reversed()))
        assertNull(swipe(question.swipeActions(false).reversed()))
        assertNull(feedSwipeResult(170f, 390, 164f, request.swipeActions(false)))
    }

    @Test fun delegatesActionParsingToFeedPushCore() {
        val answer = feedAnswer("FEED_REPLY", " hello ") { op, payload ->
            assertEquals("answer_for_action", op)
            val request = JSONObject(payload)
            assertEquals("FEED_REPLY", request.getString("action"))
            assertEquals(" hello ", request.getString("text"))
            """{"answer":{"kind":"text","value":"hello"}}"""
        }
        assertEquals("hello", answer?.getString("value"))
        assertNull(feedAnswer("FEED_OPEN_ON_MAC") { _, _ -> """{"answer":null}""" })
        assertEquals(true, feedAnswer("FEED_ALLOW") { _, _ ->
            """{"answer":{"kind":"decision","allow":true,"scope":null},"value":{"decision":"allow"}}"""
        }?.getBoolean("allow"))
        assertEquals(false, feedAnswer("FEED_DENY") { _, _ ->
            """{"answer":{"kind":"decision","allow":false,"scope":null},"value":{"decision":"deny"}}"""
        }?.getBoolean("allow"))
    }

    @Test fun notificationActionLinksKeepOnlySupportedActionsAndOpaqueTokens() {
        assertEquals(FeedActionLink("evt-42", FeedAction.ALLOW),
            feedActionLink("feed-action-allow-evt-42"))
        assertEquals(FeedActionLink("evt-42", FeedAction.ALWAYS_ALLOW),
            feedActionLink("feed-action-always_allow-evt-42"))
        assertEquals(FeedActionLink("feed:evt.v1", FeedAction.ALWAYS_DENY),
            feedActionLink("feed-action-always_deny-feed:evt.v1"))
        assertNull(feedActionLink("feed-action-open-evt-42"))
        assertNull(feedActionLink("feed-action-allow-"))
        assertNull(feedActionLink("feed-action-allow-evt/42"))
        assertNull(feedActionLink("feed-action-allow-evt%2F42"))
        assertNull(feedActionLink("feed-action-allow-evt\u000042"))
        assertEquals(FeedAnswerLink("evt-42", 2), feedAnswerLink("feed-answer-2-evt-42"))
        assertNull(feedAnswerLink("feed-answer-4-evt-42"))
        assertNull(feedAnswerLink("feed-answer-1-evt/42"))
    }

    @Test fun feedEventPostResolvesOnlyCurrentRowsAndMacRequestOwnerTokens() {
        val request = MacFeedRequest(
            id = "123", title = "Open", body = "body", kind = "question",
            source = "cmux", url = null, createdAt = 1_000L,
        )
        val rows = listOf(
            post("event-1"),
            post("term-mac-a-session").copy(terminal = true),
            post("request").copy(id = "ignored", macRequest = request),
        )
        assertEquals("event-1", feedEventPost("event-1", rows)?.id)
        assertEquals("term-mac-a-session", feedEventPost("session", rows)?.id)
        assertEquals("ignored", feedEventPost("feed-123", rows)?.id)
        assertEquals("ignored", feedEventPost(macFeedToken("mac-a", "feed-123"), rows)?.id)
        assertNull(feedEventPost("event-1", rows.take(1).map { it.copy(id = "other") }))
        assertNull(feedEventPost("feed-123", rows.filterNot { it.id == "ignored" }))
    }

    @Test fun terminalHistoryDoesNotKeepAResolvedQuestionOrCrossMacSessionAuthority() {
        val page = JSONObject("""{"macId":"mac-a","key":"space","title":"Project","screens":[
            {"panes":[{"tabs":[{"kind":"pty","surface":9}]}]}]}""")
        val entries = JSONArray("""[
            {"id":"old","surface":9,"level":"warning","created_at_ms":10,"title":"Claude needs input"},
            {"id":"gone","surface":3,"title":"Claude needs input"},
            {"id":"new","surface":9,"level":"info","created_at_ms":20,"title":"Claude finished"}
        ]""")
        val events = mapOf("new" to JSONObject("""{
            "source":"agent","macId":"mac-b","surface":9,"session":"someone-else","message":"unrelated"
        }"""))
        val places = FeedPlaces("mac-a", listOf(page))
        val posts = terminalPosts("mac-a", places, entries, events)
        assertEquals(2, posts.size)
        assertEquals("term-mac-a-new", posts.first().id)
        assertEquals("Finished its turn in the terminal. Open it to see the result.", posts.first().row.text)
        assertNull(posts.first().agentSession)
        assertTrue(posts.none { it.needsYou })
        assertNotNull(posts.last().row.resolved)
        assertTrue(terminalPosts("mac-b", FeedPlaces("mac-b", listOf(page)), entries, events).isEmpty())
    }

    @Test fun failedTurnDoesNotRepeatAnOlderReplyOrAnAlreadyDecidedRequest() {
        val item = JSONObject("""{"sessionId":"s","harness":"claude","preview":"old preview",
            "lastTurn":{"status":"failed","turnId":"t","error":"failed turn","endedAt":80}}""")
        val events = JSONArray("""[
            {"sessionId":"s","kind":"permission_request","msg":{"permissionId":"p","request":{}}},
            {"sessionId":"s","kind":"permission_decision","msg":{"permissionId":"p"}},
            {"sessionId":"other","kind":"permission_request","msg":{"permissionId":"q","request":{}}}
        ]""")
        val result = feedSessionPosts("mac-a", FeedPlaces("mac-a", emptyList()), item, events).single()
        assertEquals(AgentRowKind.FAILED, result.row.kind)
        assertEquals("failed turn", result.row.text)
        assertEquals(80L, result.createdAt)
    }

    @Test fun cacheIsBoundedAndDoesNotRestorePendingAsksOrTerminalAuthority() {
        val terminal = post("t").copy(terminal = true, agentSession = "session-not-to-store")
        val rows = listOf(post("p", AgentRowKind.PERMISSION), post("q", AgentRowKind.QUESTION), terminal) +
            (0..250).map { post("r-$it") }
        val archived = feedArchive(rows, "team-1")
        assertEquals(200, archived.length())
        assertFalse(archived.toString().contains("session-not-to-store"))
        assertTrue(restoreFeed(archived, "team-2").isEmpty())
        val restored = restoreFeed(archived, "team-1")
        assertTrue(restored.none { it.needsYou })
        assertTrue(restored.first().terminal)
        assertNull(restored.first().agentSession)
    }

    @Test fun onlyTerminalEchoesWithinTenSecondsOnTheSameSurfaceAreRemoved() {
        val entries = JSONArray("""[
            {"id":"other","source":"terminal","surface":1,"created_at_ms":30000},
            {"id":"past","source":"terminal","surface":9,"created_at_ms":20000},
            {"id":"future","source":"terminal","surface":9,"created_at_ms":40000},
            {"id":"agent","source":"agent","surface":9,"created_at_ms":30000},
            {"id":"real","source":"terminal","surface":9,"created_at_ms":40001}
        ]""")
        assertEquals(setOf("other", "agent", "real"), feedLedger(entries).map { it.getString("id") }.toSet())
    }

    @Test fun readOfOlderPostNeverAcknowledgesANewerEventOnTheTab() {
        val rows = listOf(
            post("a").copy(terminal = true, createdAt = 10L),
            post("b").copy(terminal = true, createdAt = 20L),
            post("c").copy(terminal = true, createdAt = 30L, sourceMac = "mac-b"),
            post("d").copy(terminal = true, createdAt = 40L, tabId = "2", acknowledged = true),
        )
        assertTrue(feedReadTargets(rows, "mac-a", setOf("a", "c", "d")).isEmpty())
        assertEquals(mapOf(1 to "b"), feedReadTargets(rows, "mac-a", setOf("a", "b", "c")))
    }

    @Test fun terminalPasteRejectsLoginShellsAndStripsEmbeddedControlCharacters() {
        for (shell in listOf("zsh", "/usr/bin/bash", "-fish", "/bin/sh", "LOGIN", "")) {
            assertNull(feedProgram(shell))
        }
        assertEquals("/usr/local/bin/claude", feedProgram("/usr/local/bin/claude"))
        assertEquals("one\n\ttwo", feedPaste("one\r\n\t\u0000two\u001b\u007f"))
    }

    @Test fun terminalLedgerAcceptsTheDaemonNotificationFieldAndLegacyId() {
        assertEquals("41", feedNotificationId(JSONObject("""{"notification":41}""")))
        assertEquals("42", feedNotificationId(JSONObject("""{"id":"42","notification":41}""")))
        assertNull(feedNotificationId(JSONObject("""{"notification":-1}""")))
    }
}
