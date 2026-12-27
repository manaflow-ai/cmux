package dev.cmux.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class WorkspaceDaemonReadTest {
    private val tab = WsTab("3", "shell", "terminal", surface = "3", publicId = "t",
        notification = 41, notificationAt = 1000, unread = true)
    private val seen = WsItem("project", "Project", "m", "Mac", listOf(tab),
        unread = true, publicId = "ws", generation = "g1", session = "s1")

    @Test fun retryUsesBoundedBackoffUntilTheMacAnswers() {
        var attempts = 0
        val pauses = mutableListOf<Long>()
        runBlocking {
            retryWorkspaceRead(false, { true }, { pauses += it }) { retry ->
                assertEquals(attempts > 0, retry)
                if (++attempts < 4) throw LiveError("closed")
            }
        }
        assertEquals(4, attempts)
        assertEquals(listOf(250L, 500L, 1000L), pauses)
        pauses.clear()
        assertThrows(LiveError::class.java) {
            runBlocking {
                retryWorkspaceRead(false, { true }, { pauses += it }) { throw LiveError("reply_timeout") }
            }
        }
        assertEquals(listOf(250L, 500L, 1000L, 2000L, 4000L, 5000L, 5000L), pauses)
    }

    @Test fun refusedReadAndDisconnectedUnreadAreNotReplayed() {
        for ((unread, code) in listOf(false to "refused", false to "unpaired",
            false to "invalid_reply", false to "stale_workspace", true to "closed")) {
            val error = assertThrows(LiveError::class.java) {
                runBlocking {
                    retryWorkspaceRead(unread, { true }, { error("unexpected replay") }) { throw LiveError(code) }
                }
            }
            assertEquals(code, error.code)
        }
    }

    @Test fun cancellationAndNewerMarksStopTheOldWrite() {
        var standing = true
        var attempts = 0
        runBlocking {
            retryWorkspaceRead(false, { standing }, { standing = false }) {
                attempts++
                throw LiveError("offline")
            }
        }
        assertEquals(1, attempts)
        assertThrows(CancellationException::class.java) {
            runBlocking {
                retryWorkspaceRead(false, { true }, { error("must not wait") }) { throw CancellationException() }
            }
        }
    }

    @Test fun sameChannelRefreshExcludesUnseenNotifications() {
        val second = tab.copy(id = "4", surface = "4", publicId = "t4")
        val original = seen.copy(tabs = listOf(tab, second))
        val updated = original.copy(tabs = listOf(tab.copy(notificationAt = 1100), second))
        val commands = mutableListOf<Pair<String, JSONObject>>()
        runBlocking {
            sendWorkspaceRead(original, false, false, { true },
                list = { listOf(if (commands.isEmpty()) original else updated) },
                request = { method, data -> commands += method to data })
        }
        assertEquals(listOf("set-workspace-metadata", "ack-tab-notifications"), commands.map { it.first })
        assertFalse(commands.first().second.getBoolean("marked_unread"))
        assertEquals("project", commands.first().second.getString("key"))
        assertEquals(4L, commands.last().second.getLong("surface"))
    }

    @Test fun generationChangeRefusesWritesEvenIfSurfaceNumberSurvives() {
        val error = assertThrows(LiveError::class.java) {
            runBlocking {
                sendWorkspaceRead(seen, false, true, { true }, { listOf(seen.copy(generation = "g2")) },
                    request = { _, _ -> error("stale write") })
            }
        }
        assertEquals("stale_workspace", error.code)
    }

    @Test fun retryStopsIfSettledGoneOrNewMarker() {
        val newer = seen.copy(tabs = listOf(tab.copy(notificationAt = 2000)))
        for (rows in listOf(emptyList(), listOf(seen.copy(unread = false)), listOf(newer))) {
            runBlocking {
                sendWorkspaceRead(seen, false, true, { true }, { rows },
                    request = { _, _ -> error("settled write") })
            }
        }
    }

    @Test fun unreadNeverAcknowledgesTabs() {
        var calls = 0
        runBlocking {
            sendWorkspaceRead(seen, true, false, { true }, { listOf(seen) },
                request = { method, data ->
                    assertEquals("set-workspace-metadata", method)
                    assertTrue(data.getBoolean("marked_unread"))
                    calls++
                })
        }
        assertEquals(1, calls)
    }
}
