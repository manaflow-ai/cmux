package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class ShellParityTest {
    @Test fun tabOrderMatchesShellTabs() {
        assertEquals(listOf("Chief", "Workspaces", "Settings"), RootTab.shown(false).map { it.title })
        assertEquals(listOf("Chief", "Workspaces", "Feed", "Settings"), RootTab.shown(true).map { it.title })
    }

    @Test fun searchBelongsToWorkspacesAndHiddenFeedFallsBack() {
        assertEquals(RootTab.WORKSPACES, RootTab.forRoute("search", false))
        assertEquals(RootTab.CHIEF, RootTab.forRoute("feed", false))
        assertEquals(RootTab.FEED, RootTab.forRoute("feed", true))
        assertEquals(RootTab.CHIEF, RootTab.forRoute("home", true))
        assertEquals(RootTab.CHIEF, RootTab.forRoute("unknown", true))
        assertEquals(RootTab.SETTINGS, RootTab.forRoute("appearance", true))
        for (kind in listOf("workspace:abc", "screen-sharing", "terminal", "agent", "browser", "tabs")) {
            assertEquals(RootTab.WORKSPACES, RootTab.forRoute(kind, true))
        }
    }

    @Test fun drawerUsesTheSameDistanceAndVelocityBoundariesAsIos() {
        assertFalse(teamDrawerOpens(.40f, 300f))
        assertTrue(teamDrawerOpens(.41f, -300f))
        assertTrue(teamDrawerOpens(.05f, 301f))
        assertFalse(teamDrawerOpens(.95f, -301f))
    }

    @Test fun debugRoutesCannotBypassAuthInReleaseOrCarryPayloads() {
        assertNull(demoScene(false, "workspaces"))
        assertNull(demoScene(true, null))
        assertNull(demoScene(true, "agent:secret"))
        assertNull(demoScene(true, "https://example.com"))
        assertNull(demoScene(true, "a".repeat(1000)))
        assertEquals("screen-sharing", demoScene(true, "screen-sharing"))
        assertTrue(isOnboarding("pair"))
        assertFalse(isOnboarding("workspace:welcome"))
    }
}
