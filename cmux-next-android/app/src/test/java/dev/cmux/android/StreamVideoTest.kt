package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class StreamVideoTest {
    @Test fun letterboxesDesktopAndPillarboxesPhone() {
        assertEquals(1f to .5f, streamVideoFit(800, 800, 1920, 960))
        assertEquals(.5f to 1f, streamVideoFit(800, 800, 960, 1920))
        assertEquals(1f to 1f, streamVideoFit(432, 768, 1080, 1920))
    }

    @Test fun temporaryZeroSizesDuringRotationAreIgnored() {
        assertNull(streamVideoFit(0, 400, 800, 800))
        assertNull(streamVideoFit(400, 0, 800, 800))
        assertNull(streamVideoFit(400, 400, 800, 0))
        assertNull(streamVideoFit(400, 400, 0, 800))
    }
}
