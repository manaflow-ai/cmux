package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Test

class LaunchRouteTest {
    private val session = LaunchSession("a", false)
    private val current = AccountPreferencePolicy.marker("a", false, "login1")
    private val previous = AccountPreferencePolicy.marker("a", false, "login0")
    private val review = AccountPreferencePolicy.marker("a", true, "login1")
    private val other = AccountPreferencePolicy.marker("b", false, "login1")

    @Test fun aStaleBundleCannotRestoreAnAccountOrItsWorkspace() {
        assertEquals("welcome", verifiedLaunchRoute(null, false, true, current, "workspace:1", "settings", null))
        assertEquals("chief", verifiedLaunchRoute(session, false, true, other, "workspace:1", "workspace:1", current))
        assertEquals("workspace:1", verifiedLaunchRoute(session, false, true, current, "workspace:1", "settings", current))
        assertEquals("settings", verifiedLaunchRoute(session, false, true, null, "agent:2", "settings", current))
    }

    @Test fun aNewSessionOrServerSelectedDemoCannotAdoptAnOlderWorkspace() {
        val route = "workspace:1"
        for (old in listOf("a", previous, review, other, null)) {
            assertEquals("settings", verifiedLaunchRoute(session, false, true, old, route, "settings", current))
        }
        assertEquals("chief", verifiedLaunchRoute(session.copy(review = true), false, true, current, route, null, review))
        assertEquals("chief", verifiedLaunchRoute(session, false, true, null, route, null, null))
        assertEquals("pair-settings", verifiedLaunchRoute(session, false, true, current, "pair-settings", null, current))
    }

    @Test fun freshLoginResumesCompletedSetupButNeverAnOldSavedWorkspace() {
        for (user in listOf(session, session.copy(review = true))) {
            val marker = if (user.review) review else current
            assertEquals("chief", verifiedLaunchRoute(user, true, true, marker, "workspace:1", "chief", marker))
            assertEquals("workspaces", verifiedLaunchRoute(user, true, true, other, "settings", "workspaces", marker))
            assertEquals("setup", verifiedLaunchRoute(user, true, false, marker, "workspace:1", "chief", marker))
            assertEquals("setup", verifiedLaunchRoute(user, false, false, marker, "workspace:1", "chief", marker))
            assertEquals("chief", verifiedLaunchRoute(user, false, true, marker, "welcome", null, marker))
        }
    }
}
