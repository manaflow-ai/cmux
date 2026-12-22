package dev.cmux.android

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Mirrors WorkspacesPullTests and WorkspaceSyncListRunsTests. The Mac's answer
 * is gated. The production pull, event queue, tree and row replacement run as
 * usual, so a serial request loop or a barrier before publishing fails here. */
class WorkspaceListRefreshMacTest {
    private class Mac(index: Int) {
        val device = IdentityMac("m$index", "Mac $index", true, "team")
        val events = LiveEvents()
        val tree = LiveTree(device.id, emptySet())
        val requested = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()

        init {
            // Finish the normal first list. The next wake must come from the pull.
            events.finish(events.drain())
        }

        suspend fun answer(publish: (List<JSONObject>) -> Unit) {
            events.await()
            val batch = events.drain()
            assertTrue(batch.tree)
            val rows = tree.refresh {
                assertTrue("only one request per Mac", requested.complete(Unit))
                release.await()
                JSONObject("""{"generation":"run","workspaces":[{"id":1,"name":"Pulled"},{"id":2}]}""")
            }
            publish(rows)
            events.finish(batch)
        }
    }

    @Test fun workspacesPullReadsMacsAtOnce() = runBlocking {
        withTimeout(10_000L) {
            for (count in 1..3) for (slow in 0 until count) {
                val macs = List(count, ::Mac)
                val devices = macs.map { it.device }
                // Reuse id 1 on every Mac. The replacement key must include the Mac.
                var shown = devices.map { JSONObject().put("macId", it.id).put("id", 1).put("name", "Old") }
                val readers = macs.map { mac ->
                    async(start = CoroutineStart.UNDISPATCHED) {
                        mac.answer { updates ->
                            shown = replaceLiveWorkspaceRows(devices, shown, mac.device.id, updates)
                        }
                    }
                }
                val pull = async { pullWorkspaceMacs(macs.map { it.events }) }
                // No Mac has answered yet, including the first one in discovery order.
                macs.forEach { it.requested.await() }
                for (index in macs.indices.reversed()) {
                    if (index == slow) continue
                    macs[index].release.complete(Unit)
                    readers[index].await()
                    val block = shown.filter { it.text("macId") == macs[index].device.id }
                    assertEquals(listOf(1, 2), block.map { it.getInt("id") })
                    assertEquals("Pulled", block.first().text("name"))
                }
                assertFalse(pull.isCompleted)
                assertEquals("Old", shown.single { it.text("macId") == macs[slow].device.id }.text("name"))
                macs[slow].release.complete(Unit)
                pull.await()
                readers.awaitAll()
                val expected = devices.flatMap { listOf(it.id to 1, it.id to 2) }
                assertEquals(expected, shown.map { it.getString("macId") to it.getInt("id") })
                macs.forEach { it.events.close() }
            }
        }
    }

    @Test fun lateMacStillPublishesAfterPullTimesOut() = runBlocking {
        assertEquals(2_000L, WORKSPACE_PULL_WAIT_MS)
        val mac = Mac(0)
        var shown = emptyList<JSONObject>()
        val listener = async { mac.answer { shown = it } }
        withTimeout(5_000L) {
            val pull = async { pullWorkspaceMacs(listOf(mac.events), waitMs = 100L) }
            mac.requested.await()
            pull.await()
            assertTrue(shown.isEmpty())
            assertFalse(listener.isCompleted)
            // The original list is still running and a second pull joins it.
            val joined = mac.events.request(joining = true)
            assertFalse(joined.isCompleted)
            mac.release.complete(Unit)
            listener.await()
            joined.await()
            assertEquals("Pulled", shown.first().text("name"))
            assertFalse(mac.events.drain().tree)
            mac.events.close()
        }
    }

    @Test fun pullsJoinTheActiveListAndTwentyEditsShareJustOneMore() = runBlocking {
        withTimeout(5_000L) {
            val events = LiveEvents()
            val active = events.drain()
            val pulls = List(10) {
                async(start = CoroutineStart.UNDISPATCHED) {
                    pullWorkspaceMacs(listOf(events), waitMs = 30_000L)
                }
            }
            val edits = List(20) { events.request(joining = false) }
            assertTrue(pulls.none { it.isCompleted })
            events.finish(active)
            pulls.awaitAll()
            assertTrue(edits.none { it.isCompleted })
            events.await()
            val second = events.drain()
            assertTrue(second.tree)
            val late = events.request(joining = false)
            events.finish(second)
            edits.awaitAll()
            assertFalse("a later caller must wait for its own list", late.isCompleted)
            events.await()
            val third = events.drain()
            assertTrue(third.tree)
            events.finish(third)
            late.await()
            assertFalse(events.drain().tree)
            events.close()
        }
    }

    @Test fun disconnectReleasesEveryWaiterAndAnEmptyPullReturnsImmediately() = runBlocking {
        withTimeout(5_000L) {
            val events = LiveEvents()
            events.drain()
            val joined = events.request(joining = true)
            val queued = events.request(joining = false)
            assertFalse(joined.isCompleted)
            assertFalse(queued.isCompleted)
            events.close()
            joined.await()
            queued.await()
            pullWorkspaceMacs(emptyList())
        }
    }
}
