package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class ShellParityTest {
    @Test fun tabOrderMatchesShellTabs() {
        assertEquals(listOf("Chief", "Workspaces", "Settings"), RootTab.shown(false).map { it.title })
        assertEquals(listOf("Chief", "Workspaces", "Feed", "Settings"), RootTab.shown(true).map { it.title })
    }

    @Test fun chiefRootBarIsCoveredProgressivelyAndReturnsWithTheKeyboard() {
        val bar = 136
        val navigation = 48
        val height = 1600
        val opening = listOf(0, 32, 48, 49, 112, 183, 184, 185, 700)
        for (ime in opening + opening.reversed()) {
            val available = height - maxOf(navigation, ime)
            val reserved = rootBarSpace(RootTab.CHIEF, bar, ime, navigation)
            // While the keyboard is below the tabs, the message box stays
            // at rest. Beyond them it follows the keyboard by exactly one pixel per pixel.
            assertEquals(minOf(height - navigation - bar, height - ime), available - reserved)
        }
        assertEquals(72, rootBarSpace(RootTab.CHIEF, 72, 0, 0))
        assertEquals(0, rootBarSpace(RootTab.CHIEF, 72, 72, 0))
        assertEquals(20, rootBarSpace(RootTab.CHIEF, 160, 160, 20))
    }

    @Test fun chiefKeyboardDoesNotChangeOtherTabLayouts() {
        for (tab in listOf(RootTab.WORKSPACES, RootTab.FEED, RootTab.SETTINGS)) {
            assertEquals(100, rootBarSpace(tab, 100, 0, 24))
            assertEquals(100, rootBarSpace(tab, 100, 450, 24))
        }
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

    @Test fun unregisteredDemoRequestsCannotRestoreALiveSession() {
        assertNull(demoEntry(false, "terminal") { error("Release has no demo catalog") })
        assertNull(demoEntry(true, null) { error("No fixture requested") })
        assertEquals("terminal", demoEntry(true, "terminal") { it == "terminal" })
        assertEquals("welcome", demoEntry(true, "terminal-not-registered") { false })
        assertEquals("welcome", demoEntry(true, "bad:request") { error("Invalid route") })
        assertEquals("welcome", demoEntry(true, "") { error("Empty route") })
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
