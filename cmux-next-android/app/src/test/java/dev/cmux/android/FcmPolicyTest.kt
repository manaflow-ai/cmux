package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class FcmPolicyTest {
    @Test fun missingPostedAtIsFreshLikeIos() {
        assertTrue(fcmNoticeFresh(null, 1_000))
        assertTrue(fcmNoticeFresh(1_901, 1_000))
        assertTrue(fcmNoticeFresh(100, 1_000))
        assertFalse(fcmNoticeFresh(99, 1_000))
    }

    @Test fun outerAndInnerPreviewPoliciesCanOnlyNarrow() {
        assertTrue(fcmPreviewsAllowed(false, false, false, false))
        assertTrue(fcmPreviewsAllowed(true, true, false, false))
        assertFalse(fcmPreviewsAllowed(true, false, false, true))
        assertFalse(fcmPreviewsAllowed(true, true, true, false))
    }

    @Test fun mutedMacsComeOnlyFromExplicitFalsePreferencesAndAreBounded() {
        val values = buildMap {
            put("notifications.mac.muted", false)
            put("notifications.mac.enabled", true)
            put("notifications.mac.bad.id", false)
            repeat(70) { put("notifications.mac.mac$it", false) }
        }
        val ids = fcmMutedMacIds(values)
        assertEquals(64, ids.size)
        assertTrue("muted" in ids)
        assertFalse("enabled" in ids)
        assertFalse("bad.id" in ids)
    }

    @Test fun senderIdIsRequiredForFirebaseInitialization() {
        assertFalse(fcmBuildConfigured("project", "app", "key", ""))
        assertTrue(fcmBuildConfigured("project", "app", "key", "123456789"))
    }
}
