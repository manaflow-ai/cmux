package dev.cmux.android

import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WorkspaceMacStartTest {
    private val standby = IdentityMac("mac", "Studio", false, "team", standby = true)
    private val studio = WsMac("mac", "Studio", false)

    @Test fun wakeOnlyForStandbyAndOnlyPresenceConfirmsSuccess() = runBlocking {
        val state = WorkspaceMacStarts()
        state.listed(listOf(standby.copy(standby = false)))
        assertNull(state.phase("mac"))
        state.start("mac", send = { error("No helper") })
        state.listed(listOf(standby))
        assertEquals(MacWakePhase.Available, state.phase("mac"))
        state.start("mac", send = {
            assertEquals(MacWakePhase.Starting, state.phase("mac"))
            state.start("mac", send = { error("A second tap cannot duplicate the wake") })
            null
        }, pause = { duration ->
            assertEquals(90_000L, duration)
            assertEquals(MacWakePhase.Starting, state.phase("mac"))
            state.listed(listOf(standby.copy(online = true, standby = false)))
        })
        assertNull(state.phase("mac"))
    }

    @Test fun retryOnlyNetworkFailuresAndStopWhenTheTeamChanges() = runBlocking {
        val state = WorkspaceMacStarts()
        state.listed(listOf(standby))
        val delays = mutableListOf<Long>()
        var count = 0
        state.start("mac", send = { count++; MacWakeFailure.UNREACHABLE },
            pause = { delays += it }, jitter = { 1.0 })
        assertEquals(3, count)
        assertEquals(listOf(1000L, 3000L), delays)
        assertEquals(MacWakePhase.Failed(MacWakeFailure.UNREACHABLE), state.phase("mac"))
        state.start("mac", send = { count++; MacWakeFailure.UNREACHABLE }, pause = {
            state.listed(emptyList())
        })
        assertEquals(4, count)
        assertNull(state.phase("mac"))
    }

    @Test fun refusedRequestsOnlyOfferAnotherTapForRateLimits() = runBlocking {
        for (failure in MacWakeFailure.entries - setOf(MacWakeFailure.UNREACHABLE, MacWakeFailure.TIMED_OUT)) {
            val state = WorkspaceMacStarts()
            state.listed(listOf(standby))
            state.start("mac", send = { failure }, pause = { error("No automatic retry of a refusal") })
            val phase = requireNotNull(state.phase("mac"))
            assertEquals(MacWakePhase.Failed(failure), phase)
            assertEquals(failure == MacWakeFailure.RATE_LIMITED, phase.canStart)
            assertTrue(phase.message("Studio").title.contains("Studio"))
            if (!phase.canStart) state.start("mac", send = { error("Not eligible for another start") })
        }
    }

    @Test fun olderStartCannotOverwriteANewAttemptOrAReconnectedHelper() = runBlocking {
        val state = WorkspaceMacStarts()
        state.listed(listOf(standby))
        state.start("mac", send = { null }, pause = {
            state.listed(listOf(standby.copy(online = true)))
            state.listed(listOf(standby))
            state.start("mac", send = { MacWakeFailure.UNAVAILABLE })
        })
        assertEquals(MacWakePhase.Failed(MacWakeFailure.UNAVAILABLE), state.phase("mac"))
        state.listed(listOf(standby))
        assertEquals(MacWakePhase.Available, state.phase("mac"))
        state.start("mac", send = { null }, pause = {})
        assertEquals(MacWakePhase.Failed(MacWakeFailure.TIMED_OUT), state.phase("mac"))
        assertTrue(requireNotNull(state.phase("mac")).canStart)
    }

    @Test fun reasonFromPresenceSelectsSpecificOfflineCopyWithoutGuessingSleep() {
        val cases = mapOf(
            "quit" to "cmux isn't open on Studio",
            "sleep" to "Studio is asleep",
            "connections_off" to "iPhone connections are off on Studio",
            "signed_out" to "Studio is signed out of cmux",
            "future" to "Studio is offline",
            null to "Studio is offline",
        )
        for ((reason, title) in cases) {
            val presence = JSONObject().put("online", false).put("offlineReason", reason)
            assertEquals(title, workspaceMacReason("Studio", presence.identityOfflineReason()).title)
            presence.put("online", true)
            assertEquals(reason != "sleep", presence.identityOnline())
            assertEquals(reason.takeIf { it == "sleep" }, presence.identityOfflineReason())
        }
    }

    @Test fun scopedStartupSupersedesLoadingAfterQuietInterval() {
        for (step in listOf("starting", "restoring")) {
            assertNull(workspaceStartingCaption("Studio", step, 9_999))
        }
        assertEquals("Starting cmux on Studio…", workspaceStartingCaption("Studio", "starting", 10_000))
        assertEquals("Restoring workspaces on Studio…", workspaceStartingCaption("Studio", "restoring", 22_000))
        assertNull(workspaceStartingCaption("Studio", null, 22_000))
    }

    @Test fun allOfflineOwnsOneNoticeAboveKeptRowsOrOnTheEmptyPage() {
        val book = WsMac("book", "MacBook", false, "sleep")
        val list = listOf(studio, book)
        val none = { _: String -> null }
        assertNull(workspaceOfflineNote(emptyList(), false, null, none))
        assertNull(workspaceOfflineNote(list + studio.copy(online = true), true, null, none))
        val empty = requireNotNull(workspaceOfflineNote(list, false, null, none))
        val kept = requireNotNull(workspaceOfflineNote(list, true, null, none))
        assertEquals("Your Macs are offline", empty.message.title)
        assertFalse(empty.aboveRows)
        assertEquals(empty.message.title, kept.message.title)
        assertTrue(kept.aboveRows)
        assertEquals("MacBook is asleep", workspaceOfflineNote(listOf(book), false, null, none)?.message?.title)
        val next = workspaceOfflineNote(list, true, "book") { MacWakePhase.Available }
        assertEquals(book, next?.target)
        assertEquals(empty.message.title, next?.message?.title)
    }
}
