package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Test

/** Pure checks for the joystick dead zone. No Android or WebView needed. */
class TerminalJoystickTest {
    @Test fun knobLookDefaultsToBloomAndUnknownValuesFailSafe() {
        assertEquals(TerminalJoystickLook.BLOOM, TerminalJoystickLook.fromStored(null))
        assertEquals(TerminalJoystickLook.BLOOM, TerminalJoystickLook.fromStored("future-look"))
        assertEquals(TerminalJoystickLook.DOT, TerminalJoystickLook.fromStored("dot"))
        assertEquals(TerminalJoystickLook.STICK, TerminalJoystickLook.fromStored("stick"))
    }

    @Test fun knobLookEmphasisFadesAcrossAQuarterTurn() {
        assertEquals(1f, terminalJoystickEmphasis(0f, "right"), 0.001f)
        assertEquals(0f, terminalJoystickEmphasis(Math.PI.toFloat() / 2f, "right"), 0.001f)
        assertEquals(1f, terminalJoystickEmphasis(Math.PI.toFloat() * 1.5f, "up"), 0.001f)
    }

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

    @Test fun batchedFlickAndRepeatedMotionSendOnlyOnce() {
        val drag = TerminalJoystickDrag(1.75f)
        drag.begin(3, 24f, 24f)
        assertEquals(null, drag.sample(3, 24f, 37f))
        assertEquals("down", drag.sample(3, 24f, 46f, release = true))
        assertEquals(null, drag.held)
        drag.begin(3, 24f, 24f)
        assertEquals("down", drag.sample(3, 24f, 38f))
        assertEquals(null, drag.sample(3, 24f, 46f))
        assertEquals(null, drag.sample(3, 0f, 24f, release = true))
        assertEquals(-1, drag.pointer)
    }

    @Test fun cancellationAndSecondPointerDoNotSendOrStealTheHold() {
        val drag = TerminalJoystickDrag(1f)
        drag.begin(5, 10f, 10f)
        assertEquals("up", drag.sample(5, 10f, 0f))
        assertEquals(null, drag.sample(1, 21f, 10f, release = true))
        assertEquals("up", drag.held)
        assertEquals("left", drag.sample(5, 1f, 10f))
        assertEquals(null, drag.sample(5, 10f, 10f))
        assertEquals(null, drag.held)
        assertEquals("left", drag.sample(5, 0f, 10f))
        drag.cancel()
        assertEquals(null, drag.held)
        assertEquals(null, drag.sample(5, 10f, 20f, release = true))
    }
}
