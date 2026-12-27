package dev.cmux.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class FeedMenuActionsTest {
    private fun tab(surface: Int, id: Int, time: Long? = 100L, unread: Boolean = true) =
        JSONObject().put("kind", "pty").put("surface", surface).put("tab_resource_id", "t$surface")
            .put("notification", JSONObject().put("notification", id).put("unread", unread)
                .put("created_at_ms", time))

    private fun row(mac: String, vararg tabs: JSONObject): JSONObject {
        val pane = JSONObject().put("tabs", JSONArray(tabs.toList()))
        val screen = JSONObject().put("panes", JSONArray().put(pane))
        return JSONObject().put("macId", mac).put("key", "project").put("generation", "boot")
            .put("registry_id", "registry").put("screens", JSONArray().put(screen))
    }

    @Test fun everyWorkspaceHasAStableToggleEvenWithoutFeedItems() {
        val ghostty = WorkspaceDemo.items.first { it.id == "ghostty" }
        val renamed = WorkspaceDemo.items.first { it.id == "web" }.copy(name = "New title")
        val toggles = feedWorkspaceToggles(listOf(ghostty, renamed), true)
        assertEquals(listOf("ghostty", "cmux.com"), toggles.map { it.id })
        assertEquals("New title", toggles.last().title)
        assertEquals(listOf("cmux", "cmux.com", "cmux-next-ios", "fleet", "ghostty"),
            feedWorkspaceToggles(WorkspaceDemo.items, true).take(5).map { it.title })
        val another = ghostty.copy(macId = "book")
        assertEquals(listOf("studio:ghostty", "book:ghostty"),
            feedWorkspaceToggles(listOf(ghostty, another, ghostty, another.copy(isHome = true)), false).map { it.id })
    }

    @Test fun onlyUnreadMarkersOnTheOwningMacBecomeCommands() {
        val snapshot = listOf(row("a", tab(3, 31).put("kind", "mac-only"), tab(1, 18),
            tab(7, 90, unread = false), tab(5, 82).put("kind", "browser").put("dead", true),
            JSONObject().put("surface", 4).put("agent_state", "blocked"),
            tab(9, 12).put("dead", true)).put("marked_unread", true),
            row("b", tab(1, 33), tab(6, 12)))
        assertEquals(listOf(1L, 3L, 9L), feedUnreadTabs(snapshot, "a").keys.toList())
        assertEquals(listOf(1L, 6L), feedUnreadTabs(snapshot, "b").keys.toList())
        val calls = mutableListOf<Long>()
        runBlocking {
            acknowledgeFeedTabs("a", feedUnreadTabs(snapshot, "a").values, snapshot, { true }) { cmd, fields ->
                assertEquals("ack-tab-notifications", cmd)
                assertEquals(1, fields.length())
                calls += fields.getLong("surface")
            }
        }
        assertEquals(listOf(1L, 3L, 9L), calls)
    }

    @Test fun staleAmbiguousOrMalformedNotificationsNeverAuthorizeAnotherRead() {
        val mark = feedUnreadTabs(listOf(row("a", tab(1, 1))), "a").getValue(1L)
        assertFalse(mark.matches(mark.copy(mac = "b")))
        assertFalse(mark.matches(mark.copy(generation = "restart")))
        assertFalse(mark.matches(mark.copy(registry = "other")))
        assertFalse(mark.matches(mark.copy(workspace = "other")))
        assertFalse(mark.matches(mark.copy(tab = "reused")))
        assertFalse(mark.matches(mark.copy(createdAt = 101L)))
        assertFalse(mark.matches(mark.copy(createdAt = null, notification = 2L)))
        assertTrue(mark.matches(mark.copy(createdAt = null)))
        assertTrue(mark.matches(mark.copy(notification = 4L)))
        val invalid = row("a", tab(4, 3), tab(4, 4), tab(-1, 3), tab(2, -1),
            tab(6, 2).put("surface", 0.5), tab(7, 2).put("surface", "7"))
        assertTrue(feedUnreadTabs(listOf(invalid), "a").isEmpty())
    }

    @Test fun freshListSkipsSettledGoneAndNewerTabsEvenDuringRetry() {
        val before = listOf(row("m", tab(1, 12), tab(2, 13), tab(4, 15), tab(5, 22, time = null)))
        val after = listOf(row("m", tab(1, 12, 101L), tab(2, 13, unread = false),
            tab(3, 31), tab(5, 22, time = null)))
        val seen = feedUnreadTabs(before, "m").values
        val sent = mutableListOf<Long>()
        var attempts = 0
        runBlocking {
            retryWorkspaceRead(false, { true }, {}) {
                if (++attempts == 1) throw LiveError("closed")
                acknowledgeFeedTabs("m", seen, after, { true }) { _, fields -> sent += fields.getLong("surface") }
            }
        }
        assertEquals(listOf(5L), sent)
        assertEquals(2, attempts)
    }

    @Test fun retryDoesNotMarkTheNewlySelectedMac() {
        val posts = FeedSamples.posts(1_000L).take(2).mapIndexed { index, post ->
            post.copy(sourceMac = if (index == 0) "first" else "next")
        }
        val request = FeedMenuRequest(FeedMenuAction.READ, "team", setOf("first"))
        assertEquals(posts, request.localReads(posts, retry = false))
        assertEquals(posts.take(1), request.localReads(posts, retry = true))
        assertTrue(request.localReads(posts.drop(1), retry = true).isEmpty())
        assertTrue(request.copy(action = FeedMenuAction.CLEAR).localReads(posts, retry = false).isEmpty())
    }

    @Test fun newerSubscriptionsBetweenCommandsSuppressUnseenNotifications() {
        val snapshot = listOf(row("m", tab(1, 41), tab(2, 42)))
        var latest = snapshot
        val commands = mutableListOf<Long>()
        runBlocking {
            acknowledgeFeedTabs("m", feedUnreadTabs(snapshot, "m").values, snapshot, { true }, { latest }) { _, fields ->
                commands += fields.getLong("surface")
                latest = listOf(row("m", tab(1, 41), tab(2, 43, 101L)))
            }
        }
        assertEquals(listOf(1L), commands)
    }

    @Test fun aDaemonRestartOutlastsTheWorkspaceScreenWithoutReplayingANewerTab() {
        val before = listOf(row("m", tab(1, 11), tab(2, 22)))
        val after = listOf(row("m", tab(1, 12, 101L), tab(2, 22)))
        val seen = feedUnreadTabs(before, "m").values
        val sent = mutableListOf<Long>()
        val pauses = mutableListOf<Long>()
        var attempts = 0
        runBlocking {
            retryWorkspaceRead(false, { true }, { pauses += it }, untilAnswered = true) {
                attempts++
                acknowledgeFeedTabs("m", seen, if (attempts < 11) before else after, { true }) { _, fields ->
                    if (attempts < 11) throw LiveError("offline")
                    sent += fields.getLong("surface")
                }
            }
        }
        assertEquals(11, attempts)
        assertEquals(5_000L, pauses.last())
        assertEquals(listOf(2L), sent)
        assertThrows(LiveError::class.java) {
            runBlocking {
                retryWorkspaceRead(false, { true }, { error("refusal must be final") }, untilAnswered = true) {
                    throw LiveError("refused")
                }
            }
        }
    }

    @Test fun lostConsentStopsTheNextSurface() {
        val snapshot = listOf(row("m", tab(1, 41), tab(2, 55)))
        var writes = 0
        assertThrows(LiveError::class.java) {
            runBlocking {
                acknowledgeFeedTabs("m", feedUnreadTabs(snapshot, "m").values, snapshot, { writes == 0 }) { _, _ ->
                    writes++
                }
            }
        }
        assertEquals(1, writes)
    }

    @Test fun aSlowMacDoesNotHoldUpOtherLinksAndRetryOnlyTargetsFailedMacs() {
        val request = FeedMenuRequest(FeedMenuAction.READ, "team", linkedSetOf("slow", "ready"))
        val ready = CompletableDeferred<Unit>()
        runBlocking {
            withTimeout(2_000L) {
                val remaining = runFeedMenuRequest(request) { mac ->
                    if (mac == "slow") {
                        ready.await()
                        throw LiveError("refused")
                    }
                    ready.complete(Unit)
                }
                assertEquals(setOf("slow"), remaining)
                assertTrue(runFeedMenuRequest(request.copy(macs = remaining)) { assertEquals("slow", it) }.isEmpty())
            }
        }
    }

    @Test fun clearOnlyRunsForAnExplicitTapAndNeverReplaysAnAnsweredMac() {
        val request = FeedMenuRequest(FeedMenuAction.CLEAR, "team", linkedSetOf("first", "second", "third"))
        val sent = mutableListOf<String>()
        runBlocking {
            val retry = runFeedMenuRequest(request) { mac ->
                sent += mac
                if (mac == "second") throw LiveError("reply_timeout")
            }
            assertEquals(listOf("first", "second"), sent)
            assertEquals(linkedSetOf("second", "third"), retry)
            assertTrue(runFeedMenuRequest(request.copy(macs = retry)) { sent += it }.isEmpty())
            assertEquals(listOf("first", "second", "second", "third"), sent)
            runFeedMenuRequest(request.copy(macs = emptySet())) { error("no connected Macs") }
        }
    }

    @Test fun cancellationIsNeverARefusalOrAnInvitationToRetry() {
        val request = FeedMenuRequest(FeedMenuAction.READ, "team", setOf("a"))
        assertThrows(CancellationException::class.java) {
            runBlocking { runFeedMenuRequest(request) { throw CancellationException() } }
        }
    }
}
