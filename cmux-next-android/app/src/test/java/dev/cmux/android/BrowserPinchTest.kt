package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class BrowserPinchTest {
    @Test fun zoomedPageKeepsTheWholePinchAndOnlyANewPinchOpensTheGrid() {
        val pinch = BrowserPinch()
        pinch.begin(200f, canZoomOut = true)
        // The WebView can reach minimum scale halfway through this pinch.
        assertFalse(pinch.opensOverview(150f))
        assertFalse(pinch.opensOverview(40f))
        pinch.reset()
        pinch.begin(200f, canZoomOut = false)
        assertFalse(pinch.opensOverview(160f))
        assertTrue(pinch.opensOverview(70f))
        assertFalse(pinch.opensOverview(50f))
        pinch.reset()
        pinch.begin(200f, canZoomOut = true)
        assertFalse(pinch.opensOverview(50f))
    }

    @Test fun outwardOrInterruptedPinchesStayOnThePage() {
        val pinch = BrowserPinch()
        pinch.begin(100f, false)
        assertFalse(pinch.opensOverview(135f))
        assertFalse(pinch.opensOverview(30f))
        pinch.reset()
        pinch.begin(100f, false)
        pinch.cancel()
        pinch.begin(100f, false)
        assertFalse(pinch.opensOverview(30f))
        pinch.reset()
        pinch.begin(0f, false)
        assertFalse(pinch.opensOverview(0f))
    }
}
