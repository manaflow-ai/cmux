package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Test

class ChiefMenuGeometryTest {
    @Test fun bubbleStaysPutWhenTheMenuFitsBelowIt() {
        assertEquals(108, chiefMenuTop(108, 640, 90, 12, 248))
    }

    @Test fun bubbleLiftsWhenTheKeyboardLeavesLittleSpace() {
        assertEquals(10, chiefMenuTop(320, 360, 90, 12, 248))
        assertEquals(0, chiefMenuTop(-80, 360, 90, 12, 248))
        assertEquals(0, chiefMenuTop(80, 150, 72, 8, 70))
        assertEquals(5, chiefMenuTop(null, 360, 90, 12, 248))
    }
}
