package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class ChiefMediaViewerTest {
    @Test fun pictureSettlesSlightlySmallWithoutMovingThePage() {
        assertEquals(1f, chiefCloseDistance(0f), 0f)
        assertEquals(1f, chiefCloseSize(0f), 0f)
        assertTrue(chiefCloseSize(.25f) in -.095f..-.08f)
        assertEquals(0f, chiefCloseSize(.53f), .01f)
        var previous = 1f
        for (frame in 1..32) {
            val distance = chiefCloseDistance(frame / 60f)
            assertTrue(distance in 0f..previous)
            previous = distance
        }
        assertEquals(0f, previous, .00125f)
    }

    @Test fun shortDragsRecoverWhileDownwardFlicksAndLongDragsReturn() {
        assertFalse(chiefDismissMedia(54f, -480f))
        assertFalse(chiefDismissMedia(48f, 200f))
        assertFalse(chiefDismissMedia(8f, 1200f))
        assertTrue(chiefDismissMedia(48f, 1200f))
        assertTrue(chiefDismissMedia(145f, 0f))
    }
}
