package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import kotlinx.coroutines.launch

class TerminalHostSizingTest {
    @Test fun modeTitlesAndExplanationsMatchIos() {
        assertEquals("Fit the Smallest Viewer", HostSizingMode.SMALLEST.title)
        assertEquals("Prefer This Mac", HostSizingMode.MAC.title)
        assertEquals("Prefer the Active Device", HostSizingMode.LATEST.title)
        assertEquals("Priority Order", HostSizingMode.PRIORITY.title)
        assertEquals("The device you typed on or tapped last sets the size.", HostSizingMode.LATEST.explanation)
    }

    @Test fun unknownModeDefaultsToSmallestAndRoundTripsOrder() {
        val policy = HostSizingPolicy.fromJson(JSONObject().put("mode", "future").put("order", JSONArray(listOf("mac", "device:phone"))))!!
        assertEquals(HostSizingMode.SMALLEST, policy.mode)
        assertEquals(listOf("mac", "device:phone"), policy.order)
        assertEquals("smallest", policy.toJson().getString("mode"))
    }

    @Test fun tokenValidationMatchesWireContract() {
        assertEquals(true, HostSizingPolicy.isValidToken("mac"))
        assertEquals(true, HostSizingPolicy.isValidToken("device:phone_17.2"))
        assertEquals(false, HostSizingPolicy.isValidToken("device:"))
        assertEquals(false, HostSizingPolicy.isValidToken("device:phone/id"))
        assertEquals(null, HostSizingPolicy.deviceId("mac"))
    }

    @Test fun presentationNamesRowsReasonsAndGridAreIosCompatible() {
        val state = HostSizingState(
            generation = 3,
            grid = HostSizingGrid(120, 40),
            reason = "priority",
            owners = listOf("mac-view", "phone-view"),
            mode = "priority",
            participants = listOf(
                HostSizingParticipant("mac-view", "mac", deviceName = "Studio", viewport = HostSizingGrid(200, 60)),
                HostSizingParticipant("phone-view", "android", deviceId = "phone_17", viewport = HostSizingGrid(80, 30)),
                HostSizingParticipant("other", "tui", displayName = "Build TUI", counts = false),
            ),
        )
        val view = HostSizingPresentation(state, "phone-view", setOf("mac-view"), "phone_17")
        assertEquals("120 × 40", view.gridTitle)
        assertEquals("Set by This Mac and This phone, first in order", view.reasonText)
        assertEquals(listOf("This Mac", "This phone", "Build TUI"), view.rows.map { it.title })
        assertEquals(listOf("200×60", "80×30", "Not showing it"), view.rows.map { it.detail })
        assertEquals(listOf(true, true, false), view.rows.map { it.setsSize })
    }

    @Test fun orderRowsPinsMacAndThisDeviceAndKeepsValidStoredEntries() {
        val state = HostSizingState(0, HostSizingGrid(80, 24), "smallest", emptyList(), "smallest", listOf(
            HostSizingParticipant("p", "android", deviceId = "phone"),
            HostSizingParticipant("m", "mac", deviceId = "mac-device"),
        ))
        val view = HostSizingPresentation(state, "p", setOf("m"), "phone")
        val rows = view.orderRows(listOf("device:missing", "bad/token", "mac"))
        assertEquals(listOf("device:missing", "mac", "device:phone"), rows.map { it.token })
        assertEquals("This Mac", rows.first { it.token == "mac" }.title)
        assertEquals("This phone", rows.first { it.token == "device:phone" }.title)
    }

    @Test fun reorderUsesSwiftOnMoveDestinationAdjustment() {
        val rows = listOf(
            HostSizingPresentation.OrderRow("mac", "This Mac", "laptopcomputer"),
            HostSizingPresentation.OrderRow("device:phone", "This phone", "smartphone"),
            HostSizingPresentation.OrderRow("device:other", "Other", "display"),
        )
        assertEquals(listOf("device:phone", "mac", "device:other"), HostSizingPresentation.reordered(rows, 0, 2))
        assertEquals(listOf("mac", "device:other", "device:phone"), HostSizingPresentation.reordered(rows, 1, 3))
    }

    @Test fun tabletAndPeerLabelsFollowTheActualPlatform() {
        val view = HostSizingPresentation(null, "here", emptySet(), "device", thisDeviceIsTablet = true)
        assertEquals("This tablet", view.title(HostSizingParticipant("here", "android")))
        assertEquals("An Android device", view.title(HostSizingParticipant("other", "android")))
        assertEquals("An iPhone", view.title(HostSizingParticipant("other", "iphone")))
        assertEquals("Another device", view.title(HostSizingParticipant("other", "unknown")))
    }

    @Test fun missingStateHasNoConnectedRows() {
        val view = HostSizingPresentation(null, null, emptySet(), null)
        assertEquals(emptyList<HostSizingPresentation.Row>(), view.rows)
        assertNull(view.gridTitle)
        assertNull(view.reasonText)
    }

    @Test fun latestQueuedChoiceIsSentAfterInFlightSave() = kotlinx.coroutines.runBlocking {
        val sent = mutableListOf<HostSizingPolicy>()
        val gate = kotlinx.coroutines.CompletableDeferred<Unit>()
        val service = object : HostSizingService {
            override val thisDeviceId = "phone"
            override suspend fun getHostPolicy(macId: String, surface: Int?) = HostSizingPolicyInfo(HostSizingPolicy())
            override suspend fun setHostPolicy(macId: String, policy: HostSizingPolicy): HostSizingPolicy {
                sent += policy
                if (sent.size == 1) gate.await()
                return policy
            }
        }
        val model = HostSizingPolicyModel("mac", service = service)
        model.reload()
        val first = launch { model.save(HostSizingPolicy(HostSizingMode.MAC)) }
        while (sent.isEmpty()) kotlinx.coroutines.yield()
        model.save(HostSizingPolicy(HostSizingMode.PRIORITY, listOf("mac", "device:phone")))
        gate.complete(Unit)
        first.join()
        assertEquals(listOf("mac", "priority"), sent.map { it.mode.wire })
        assertEquals(HostSizingMode.PRIORITY, model.info?.policy?.mode)
    }

}
