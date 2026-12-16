package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Test

class LaunchRouteTest {
    private val session = LaunchSession("a", false)

    @Test fun aStaleBundleCannotRestoreAnAccountOrItsWorkspace() {
        assertEquals("welcome", verifiedLaunchRoute(null, false, true, "a", "workspace:1", "settings"))
        assertEquals("chief", verifiedLaunchRoute(session, false, true, "b", "workspace:1", "workspace:1"))
        assertEquals("workspace:1", verifiedLaunchRoute(session, false, true, "a", "workspace:1", "settings"))
        assertEquals("settings", verifiedLaunchRoute(session, false, true, null, "agent:2", "settings"))
    }

    @Test fun freshLoginResumesCompletedSetupButNeverAnOldSavedWorkspace() {
        for (user in listOf(session, session.copy(review = true))) {
            assertEquals("chief", verifiedLaunchRoute(user, true, true, "a", "workspace:1", "chief"))
            assertEquals("workspaces", verifiedLaunchRoute(user, true, true, "b", "settings", "workspaces"))
            assertEquals("setup", verifiedLaunchRoute(user, true, false, "a", "workspace:1", "chief"))
            assertEquals("setup", verifiedLaunchRoute(user, false, false, "a", "workspace:1", "chief"))
            assertEquals("chief", verifiedLaunchRoute(user, false, true, "a", "welcome", null))
        }
    }
}
