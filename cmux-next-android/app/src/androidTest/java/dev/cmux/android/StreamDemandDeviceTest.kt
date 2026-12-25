package dev.cmux.android

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class StreamDemandDeviceTest {
    @Before fun initialize() = LinkTransport.init(InstrumentationRegistry.getInstrumentation().targetContext)

    @Test fun fastShortSwipesPageInTheContentDirectionThroughRust() {
        fun target(speed: Float, movement: Float = 0f, page: Int = 1): Int =
            StreamPageMotion(movement, speed, 3f).target(page, 3, 1200)
        assertEquals(1, target(-900f))
        assertEquals(2, target(-901f))
        assertEquals(0, target(901f))
        assertEquals(2, target(-1500f, page = 2))
        assertEquals(1, target(0f, 300f))
        assertEquals(2, target(0f, 301f))
        assertEquals(0, target(0f, -301f))
        assertTrue(trackpadABI.cmux_screen_same_zoom(1.0005, 1.0).toInt() != 0)
        assertEquals(0, trackpadABI.cmux_screen_same_zoom(1.005, 1.0).toInt())
    }

    @Test fun scaledVideoResolutionDoesNotChangeHostDemand() {
        val viewport = StreamRect(1080, 1920)
        for (frame in listOf(StreamRect(1920, 1080), StreamRect(1280, 720))) {
            assertEquals(1080, streamDemand(frame, viewport, true, 1f))
            assertEquals(2160, streamDemand(frame, viewport, true, 2f))
            assertEquals(3414, streamDemand(frame, viewport, false, 1f))
        }
    }

    @Test fun incompleteFramesDoNotGenerateDemand() {
        val view = StreamRect(800, 600)
        assertNull(streamDemand(StreamRect(0, 0), view, true, 1f))
        assertNull(streamDemand(view, StreamRect(0, 0), true, 1f))
        assertNull(streamDemand(view, view, true, Float.NaN))
    }

    @Test fun heartbeatAndFinishedPinchUseRustViewInputEvenInViewOnlyMode() {
        val events = mutableListOf<JSONObject>()
        val input = StreamInput(true) { events.add(JSONObject(it)) }
        input.viewport(1080, false)
        input.viewport(2160, true)
        assertTrue(events.all { it.getString("t") == "view" })
        assertEquals(listOf(1080, 2160), events.map { it.getInt("i") })
        assertEquals(listOf(false, true), events.map { it.optBoolean("d") })
    }
}
