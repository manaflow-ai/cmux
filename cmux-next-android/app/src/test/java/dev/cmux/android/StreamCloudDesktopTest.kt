package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class StreamCloudDesktopTest {
    private val capabilities = setOf("cloud-directory-v1", "cloud-desktop-v1")
    private val surface = StreamCloudDesktop

    private fun machine(id: String, status: String?, ran: Boolean) = JSONObject()
        .put("machine_id", id).put("team_id", "team.a").put("name", "Box $id")
        .put("status", status).put("ran", ran)

    private fun directory(vararg rows: JSONObject) = JSONObject()
        .put("paid", true).put("desktops", true).put("machines", JSONArray(rows.toList()))

    @Test fun liveCloudIsDisabledAndNoPreviewExistsOutsideTheDemo() {
        assertFalse(surface.enabled)
        assertNull(computerPreview(true, false, "chief-computer"))
        assertNull(computerPreview(false, true, "chief-computer"))
        assertEquals(ChiefComputerPreview.AWAKE, computerPreview(true, true, "chief-computer"))
    }

    @Test fun keysRequireAMachineAndATeamAndCannotInjectASeparator() {
        assertEquals("c~vm.a-b_c~team.9", surface.key("vm.a-b_c", "team.9"))
        for (id in listOf("", "wrong~team", "not/my/team", "space here", "m".repeat(161))) {
            assertNull(surface.key(id, "team"))
            assertNull(surface.key("machine", id))
        }
    }

    @Test fun directoryGatesRequirePaymentOptInAndAStartedMachine() {
        val paused = machine("mac", "paused", true)
        val new = machine("new", "provisioning", false)
        assertNull(surface.select(directory(), capabilities))
        assertNull(surface.select(directory(new), capabilities))
        assertNull(surface.select(directory(paused).put("paid", false), capabilities))
        assertNull(surface.select(directory(paused).put("desktops", false), capabilities))
        assertNull(surface.select(directory(paused).put("desktops", "true"), capabilities))
        assertNull(surface.select(directory(paused), emptySet()))
        assertNull(surface.select(directory(paused).apply { remove("desktops") }, capabilities))
        assertEquals(ChiefComputerPreview.ASLEEP, surface.select(directory(new, paused), capabilities)?.state)
    }

    @Test fun firstRunningMachineWinsAndRequiresDesktopCapability() {
        val paused = machine("p", "paused", true)
        val next = machine("n", "running", true)
        val later = machine("l", "running", true)
        val directory = directory(paused, next, later)
        val selected = surface.select(directory, capabilities)
        assertEquals("c~n~team.a", selected?.key)
        assertEquals("Box n", selected?.name)
        assertEquals(ChiefComputerPreview.AWAKE, selected?.state)
        assertEquals(ChiefComputerPreview.UNAVAILABLE, surface.select(directory, setOf("cloud-directory-v1"))?.state)
    }

    @Test fun cardDistinguishesStartingStoppedAndUnknownMachines() {
        listOf("paused", "pausing").forEach {
            assertEquals(ChiefComputerPreview.ASLEEP, surface.state(it, true))
        }
        listOf("starting", "provisioning").forEach {
            assertEquals(ChiefComputerPreview.WAKING, surface.state(it, true))
        }
        listOf("failed", "destroyed", "deleting", "unknown", null).forEach {
            assertEquals(ChiefComputerPreview.UNAVAILABLE, surface.state(it, true))
        }
    }

    @Test fun transientFailuresRetryWhilePermanentRefusalsStop() {
        val awake = ChiefComputerPreview.AWAKE
        assertEquals(ChiefComputerPreview.ASLEEP, surface.refused(awake, "asleep"))
        setOf("forbidden", "no_surface_host", "unknown_service", "bad_request", "unavailable").forEach {
            assertEquals(ChiefComputerPreview.UNAVAILABLE, surface.refused(awake, it))
            assertEquals(it, LinkFailure(it).cloudDesktopCode)
        }
        listOf("stalled", "timeout", "replaced", "eof", "no-link", null).forEach {
            assertEquals(awake, surface.refused(awake, it))
        }
        assertEquals(ChiefComputerPreview.WAKING, surface.refused(ChiefComputerPreview.WAKING, "asleep"))
        assertNull(LinkFailure("private-host-detail").cloudDesktopCode)
    }

    @Test fun portraitAndLandscapeSendOnlyTheCurrentViewSize() {
        val key = checkNotNull(surface.key("m", "t"))
        val portrait = StreamWire.open(key, StreamRect(900, 1500).screen(3f))
        val landscape = StreamWire.message("screen").put("seq", 1).put("screen", StreamRect(1500, 900).screen(3f))
        assertEquals("c~m~t", portrait.getString("tab"))
        assertEquals(300, portrait.getJSONObject("screen").getInt("css_width"))
        assertEquals(500, landscape.getJSONObject("screen").getInt("css_width"))
        assertEquals(300, landscape.getJSONObject("screen").getInt("css_height"))
        assertFalse(landscape.has("e"))
        assertFalse(portrait.has("e"))
    }
}
