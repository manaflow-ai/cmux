package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ChiefCallComputerTest {
    @Test fun cardStaysHiddenWithoutAnExplicitDebugDemo() {
        for (route in listOf("chief-computer", "chief-computer-live", "chief-computer-asleep",
            "chief-computer-waking", "chief-computer-unavailable")) {
            assertNull(computerPreview(false, false, route))
            assertNull(computerPreview(false, true, route))
            assertNull(computerPreview(true, false, route))
        }
        assertNull(computerPreview(true, true, "chief"))
        assertNull(computerPreview(true, true, "chief-computer-unrecognized"))
    }

    @Test fun galleryHasReadOnlyCasesForEachComputerState() {
        assertEquals(ChiefComputerPreview.AWAKE, computerPreview(true, true, "chief-computer"))
        assertEquals(ChiefComputerPreview.AWAKE, computerPreview(true, true, "chief-computer-live"))
        assertEquals(ChiefComputerPreview.ASLEEP, computerPreview(true, true, "chief-computer-asleep"))
        assertEquals(ChiefComputerPreview.WAKING, computerPreview(true, true, "chief-computer-waking"))
        assertEquals(ChiefComputerPreview.UNAVAILABLE, computerPreview(true, true, "chief-computer-unavailable"))
    }
}
