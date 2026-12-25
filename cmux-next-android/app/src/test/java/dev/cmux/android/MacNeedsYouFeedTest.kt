package dev.cmux.android

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class MacNeedsYouFeedTest {
    private val held = """{"id":"fi_held","title":"Spaces switcher","body":"acme/app#30817","kind":"review",
        "source":"GitHub","url":"https://github.com/acme/app/pull/30817","created_at_ms":1700000000000}"""
    private val signIn = """{"id":"fi_signin","title":"Sign in to GitHub","kind":"signIn","created_at_ms":1700000001000}"""
    private fun frame(vararg rows: String) = ("{\"items\":[" + rows.joinToString(",") + "]}").encodeToByteArray()
    private fun request(json: String) = requireNotNull(MacFeedRequest.parse(frame(json))).single()

    @Test fun hostRequestHasNoTerminalChatOrApprovalAuthority() {
        val request = request(held)
        val post = request.post("mac-1", "Studio")
        assertEquals("macreq-mac-1-fi_held", post.id)
        assertEquals("feed-fi_held", request.eventId)
        assertEquals("GitHub", post.name)
        assertEquals("mac-1", post.sourceMac)
        assertEquals("https://github.com/acme/app/pull/30817", post.macRequest?.url)
        assertEquals("**Spaces switcher**\n\n[acme/app\\#30817](<https://github.com/acme/app/pull/30817>)", post.row.text)
        assertTrue(post.needsYou)
        assertTrue(post.hasDestination)
        assertFalse(post.terminal)
        assertFalse(post.takesReply)
        assertTrue(post.permissionActions().isEmpty())
        assertEquals(listOf(FeedAction.DONE, FeedAction.OPEN), post.swipeActions(false))
        assertNull(post.noticeKind())
        assertEquals(0, feedArchive(listOf(post), "team").length())
        assertTrue(feedReadTargets(listOf(post), "mac-1", setOf(post.id)).isEmpty())
    }

    @Test fun untrustedTextStaysLiteralAndOnlyAnExplicitHttpsUrlIsUsable() {
        val title = "[pay](https://evil.example) **now**"
        val raw = JSONObject(signIn).put("title", title).put("body", "A\r\nB\nC")
        val parsed = request(raw.toString())
        assertEquals(title, parsed.title)
        assertEquals("A B C", parsed.body)
        assertEquals("**\\[pay\\]\\(https://evil\\.example\\) \\*\\*now\\*\\***\n\nA B C", parsed.markdown())
        for (invalid in listOf("http://example.org", "javascript:alert(1)", "https://name@example.org", "file:///etc",
            "https:bad", "https:///broken", "https://x.example/a>\n<bad")) {
            val post = request(raw.put("url", invalid).toString()).post("m", "Studio")
            assertNull(post.macRequest?.url)
            assertFalse(post.hasDestination)
            assertEquals(listOf(FeedAction.DONE), post.swipeActions(false))
        }
        val noBody = request(JSONObject(signIn).put("url", "https://example.org/path").toString())
        assertEquals("https://example.org/path", noBody.linkLabel)
        assertEquals("cmux", noBody.post("m", "Mac").name)
    }

    @Test fun malformedMessagesNeverClearARosterAndRowsRequireIdAndTitle() {
        for (invalid in listOf("{}", "null", """{"items":false}""", """{"items":[1]}""", "{")) {
            assertNull(MacFeedRequest.parse(invalid.encodeToByteArray()))
        }
        assertNull(MacFeedRequest.parse(byteArrayOf(-1)))
        assertEquals(emptyList<MacFeedRequest>(), MacFeedRequest.parse(frame()))
        val asks = MacFeedRequest.parse(frame(held, """{"id":"missing"}""", """{"title":"Unknown"}""",
            """{"id":"","title":"blank"}""", held))
        assertEquals(listOf(request(held)), asks)
    }

    @Test fun fullSetsReplaceOneMacOnlyAndStayVisibleAfterDisconnect() = runBlocking {
        val feed = MacNeedsYouFeed()
        val first = frame(held, signIn)
        var step = 0
        fun snapshot() = feed.snapshots.value.getValue("m")
        feed.consume("team", "m") {
            when (step++) {
                0 -> first
                1 -> {
                    assertTrue(snapshot().live)
                    assertEquals(listOf(request(held), request(signIn)), snapshot().requests)
                    first
                }
                2 -> { assertEquals(2, snapshot().requests.size); "{}".encodeToByteArray() }
                3 -> { assertEquals(2, snapshot().requests.size); frame(signIn) }
                else -> { assertEquals(listOf(request(signIn)), snapshot().requests); null }
            }
        }
        assertFalse(snapshot().live)
        assertEquals(listOf(request(signIn)), snapshot().requests)
        var next: ByteArray? = frame(held)
        feed.consume("team", "other") { next.also { next = null } }
        next = frame()
        feed.consume("team", "m") { next.also { next = null } }
        assertTrue(snapshot().requests.isEmpty())
        assertEquals(listOf(request(held)), feed.snapshots.value.getValue("other").requests)
        feed.retain(setOf("m"))
        assertEquals(setOf("m"), feed.snapshots.value.keys)
    }

    @Test fun aLateOldLinkCannotReplaceOrInvalidateANewerSet() = runBlocking {
        val feed = MacNeedsYouFeed()
        val late = CompletableDeferred<ByteArray?>()
        val current = CompletableDeferred<ByteArray?>()
        val old = launch(start = CoroutineStart.UNDISPATCHED) { feed.consume("team", "m") { late.await() } }
        var initial = true
        val replacement = launch(start = CoroutineStart.UNDISPATCHED) {
            feed.consume("team", "m") {
                if (initial) { initial = false; frame(held) } else current.await()
            }
        }
        late.complete(frame(signIn))
        old.join()
        assertEquals(MacFeedSnapshot("team", listOf(request(held)), true), feed.snapshots.value["m"])
        replacement.cancelAndJoin()
        assertEquals(false, feed.snapshots.value["m"]?.live)
        val removed = launch(start = CoroutineStart.UNDISPATCHED) { feed.consume("team", "m") { current.await() } }
        feed.retain(emptySet())
        current.complete(frame(held))
        removed.join()
        assertTrue(feed.snapshots.value.isEmpty())
    }

    @Test fun requestsFromAllPairedMacsKeepTheirPlaceAmongAgentAndTerminalPosts() {
        val item = request(held)
        fun turn(id: String, at: Long) = FeedPost(id, "Mac", "App", "tab", "Claude",
            AgentRow(id, AgentRowKind.RESPONSE, "Finished"), at)
        val snapshots = mapOf(
            "first" to MacFeedSnapshot("team", listOf(item), true),
            "second" to MacFeedSnapshot("team", listOf(item), false),
            "foreign" to MacFeedSnapshot("elsewhere", listOf(item), true),
            "gone" to MacFeedSnapshot("team", listOf(item), true),
        )
        val asks = macFeedPosts("feed.team", snapshots, mapOf("first" to "Mac", "second" to "Book", "foreign" to "Other"))
        val turns = listOf(turn("new", item.createdAt + 500), turn("old", item.createdAt - 500).copy(terminal = true))
        val merged = mergeMacFeedPosts(turns, asks)
        assertEquals(listOf("new", "macreq-first-fi_held", "macreq-second-fi_held", "old"), merged.map { it.id })
        assertEquals(asks, merged.filter(FeedFilter.NEEDS_YOU::accepts))
        assertEquals(turns, mergeMacFeedPosts(turns, emptyList()))
        assertEquals(asks, mergeMacFeedPosts(mergeFeed(turns, emptyList(), emptyList()), asks).filter { it.needsYou })
    }

    @Test fun notificationFocusResolvesOnlyTheMatchingMacAndNeverUsesItsLink() {
        val item = request(held)
        val one = item.post("first", "Studio")
        val two = item.post("second", "Book")
        val token = macFeedToken("second", item.eventId)
        assertFalse(token.contains(item.id))
        assertFalse(token.contains("second"))
        assertEquals(token, mobileLink("cmux://feed/$token") { _, _ -> error("No session lookup") })
        assertNull(feedEventPost(token, emptyList()))
        assertNull(feedEventPost(token, listOf(one)))
        assertEquals(two, feedEventPost(token, listOf(one, two)))
        assertNull(feedEventPost(item.eventId, listOf(one, two)))
        assertEquals(one, feedEventPost(item.eventId, listOf(one)))
        assertNull(feedEventPost(requireNotNull(item.url), listOf(one)))
    }

    @Test fun notificationScrollAccountsForPagingFoldsAndDoneRows() {
        fun turn(id: String, tab: String = id) = FeedPost(id, "Mac", "App", tab, "Agent",
            AgentRow(id, AgentRowKind.RESPONSE, "Finished"), 0)
        val fold = listOf(turn("head", "tab"), turn("older", "tab"), turn("oldest", "tab"))
        val item = request(signIn).post("owner", "Studio")
        val posts = fold + (1..30).map { turn("turn-$it") } + item
        fun groups(done: Set<String> = emptySet()) =
            feedStacks(posts, FeedFilter.ALL, done, emptySet(), emptySet())
        assertEquals(FeedEventPosition(31, 33), feedEventPosition(groups(), emptySet(), item.id))
        assertEquals(FeedEventPosition(31, 35), feedEventPosition(groups(), setOf("head"), item.id))
        assertEquals(FeedEventPosition(0, 4, "head"), feedEventPosition(groups(), emptySet(), "oldest"))
        assertNull(feedEventPosition(groups(setOf(item.id)), emptySet(), item.id))
        val terminal = turn("term-m-note").copy(terminal = true, sourceMac = "m")
        assertEquals(terminal, feedEventPost("note", listOf(terminal)))
        assertEquals(terminal, feedEventPost("feed-note", listOf(terminal)))
        assertEquals(terminal, feedEventPost(terminal.id, listOf(terminal)))
    }

    @Test fun dismissOnlySignedMacRequestsConfirmedClosedOnALiveLink() {
        val request = request(held)
        val owner = noticeTag("m", "feed-")
        val tag = noticeTag("m", request.eventId)
        val unrelated = noticeTag("other", request.eventId)
        val delivered = listOf(owner to tag, noticeTag("other", "feed-") to unrelated)
        fun closed(snapshot: MacFeedSnapshot, done: Set<String> = emptySet()) =
            closedMacFeedBanners("team", mapOf("m" to snapshot), done, delivered)
        val open = MacFeedSnapshot("team", listOf(request), live = true)
        val empty = open.copy(requests = emptyList())
        assertTrue(closed(open).isEmpty())
        assertTrue(closed(empty.copy(live = false)).isEmpty())
        assertTrue(closed(empty.copy(team = "foreign")).isEmpty())
        assertEquals(listOf(tag), closed(empty))
        assertEquals(listOf(tag), closed(open, setOf(request.itemId("m"))))
    }
}
