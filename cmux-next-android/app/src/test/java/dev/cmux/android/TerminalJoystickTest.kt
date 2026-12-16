package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Test

/** Pure checks for the joystick dead zone. No Android or WebView needed. */
class TerminalJoystickTest {
    @Test fun api35SwipeCrossesTheEightDpDeadZone() {
        val density = 2.625f
        val capPx = 28f * density
        val dragPx = capPx * .45f
        assertEquals("down", terminalDirection(0f, dragPx / density))
    }

    @Test fun conversionRemainsDirectionalAtCommonDensities() {
        for (density in listOf(1f, 1.75f, 2f, 2.625f, 3f, 4f)) {
            val capPx = 28f * density
            assertEquals("down", terminalDirection(0f, capPx * .45f / density))
        }
    }
}
