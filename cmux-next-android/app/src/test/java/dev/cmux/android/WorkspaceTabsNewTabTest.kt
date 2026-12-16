package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** FlowSuite WS-11 coverage for bounded New Tab availability and unavailable paths. */
class WorkspaceTabsNewTabTest {
    private val online = WsItem(
        id = "w", name = "Project", macId = "m", mac = "Build Mac",
        tabs = listOf(WsTab("term", "zsh", "terminal")), active = "term",
    )

    @Test
    fun newTabAvailabilityDecisionLeavesWorkspaceUntouched() {
        // Agent creation is handed to the daemon only when this decision is null.
        // This pure gate leaves the workspace unchanged while the daemon decides the request.
        assertNull(workspaceNewTabBlockReason(online, "agent", demo = false))
        assertEquals(1, online.tabs.size)
        assertEquals("term", online.active)
    }

    @Test
    fun plusStaysAvailableOfflineButExplainsWhyActionCannotProceed() {
        val offline = online.copy(offline = true)
        assertEquals("Reconnect to Build Mac to open a new tab.", workspaceNewTabBlockReason(offline))
        assertEquals("Reconnect to Build Mac to open a new tab.", workspaceNewTabBlockReason(online, status = LiveStatus.OFFLINE))
    }

    @Test
    fun reconnectingAndFailedStatesAreBounded() {
        assertEquals("Reconnecting to Build Mac…", workspaceNewTabBlockReason(online, status = LiveStatus.CONNECTING))
        assertEquals("Couldn't connect to Build Mac. Try again.", workspaceNewTabBlockReason(online, status = LiveStatus.FAILED))
    }

    @Test
    fun unavailableMacSurfaceDoesNotFabricateTab() {
        assertEquals("Open simulator on Build Mac first.", workspaceNewTabBlockReason(online, "simulator", false))
        assertEquals("Open terminal chat on Build Mac first.", workspaceNewTabBlockReason(online, "terminal-chat", false))
        assertNull(workspaceNewTabBlockReason(online, "simulator", demo = true))
        assertEquals(1, online.tabs.size)
    }

    @Test
    fun anExistingSurfaceCanBeRequestedAgain() {
        val withSimulator = online.copy(tabs = online.tabs + WsTab("sim", "Simulator", "simulator"))
        assertNull(workspaceNewTabBlockReason(withSimulator, "simulator", false))
    }
}
