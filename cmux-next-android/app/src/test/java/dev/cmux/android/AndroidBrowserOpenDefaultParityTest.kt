package dev.cmux.android

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Regression coverage for the iOS Open New Pages setting. A tab with an
 * explicit destination stays put while untouched restored tabs follow the
 * setting when it changes. */
class AndroidBrowserOpenDefaultParityTest {
    @Test fun untouchedTabsFollowTheLivePreference() {
        val privatePage = "https://accounts.example.com/login"
        assertTrue(browserTabMirror(privatePage, "automatic", explicitChoice = false, current = false))
        assertFalse(browserTabMirror(privatePage, "phone", explicitChoice = false, current = true))
        assertTrue(browserTabMirror(privatePage, "stream", explicitChoice = false, current = false))
    }

    @Test fun aTabWithItsOwnChoiceDoesNotMoveWhenTheDefaultChanges() {
        assertTrue(browserTabMirror("https://example.com", "phone", explicitChoice = true, current = true))
        assertTrue(browserTabMirror("https://example.com", "stream", explicitChoice = true, current = true))
        assertFalse(browserTabMirror("https://example.com", "automatic", explicitChoice = true, current = false))
    }
}
