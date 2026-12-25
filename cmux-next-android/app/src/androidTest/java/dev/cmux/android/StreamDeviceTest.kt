package dev.cmux.android

import androidx.compose.ui.geometry.Offset
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.sun.jna.Memory
import com.sun.jna.Native
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class StreamDeviceTest {
    @Before fun initialize() = LinkTransport.init(InstrumentationRegistry.getInstrumentation().targetContext)

    @Test fun viewOnlyDiscardsInputAndAllowsRefresh() {
        val messages = mutableListOf<String>()
        val input = StreamInput(true) { messages.add(it) }
        input.move(Offset.Zero, 1)
        input.type("Example")
        input.shortcut(streamShortcuts.first())
        assertTrue(messages.isEmpty())
        input.refresh()
        assertEquals("refresh", JSONObject(messages.single()).getString("t"))
    }

    @Test fun symbolsAndDeliveryComeFromRust() {
        val messages = mutableListOf<String>()
        val input = StreamInput(false) { messages.add(it) }
        input.shortcut(streamShortcuts.first())
        val spotlight = JSONObject(messages.single())
        assertEquals(32, spotlight.getInt("k"))
        assertEquals(0xffeb, spotlight.getJSONArray("m").getInt(0))
        input.receive("""{"t":"source","s":"locked"}""")
        assertEquals("locked", input.state)
        input.receive("""{"t":"displays","current":0,"displays":[{"w":1920,"h":1080}]}""")
        assertEquals("Display 1 · 1920 × 1080", input.displays.single())
    }

    @Test fun scrollCarriesFractionalWheelTravelUntilTheMacSupportsPixels() {
        val sent = mutableListOf<JSONObject>()
        val input = StreamInput(false) { sent.add(JSONObject(it)) }
        input.scroll(Offset(0f, 17f))
        assertTrue(sent.isEmpty())
        input.scroll(Offset(0f, 1f))
        assertEquals(1, sent.single().getInt("dy"))
        input.receive("""{"t":"caps","s":"scroll-px,mods"}""")
        input.scroll(Offset(1f, 1f), 2f)
        assertEquals("px", sent.last().getString("u"))
        assertEquals(2, sent.last().getInt("dy"))
        assertEquals(2, sent.last().getInt("dx"))
    }

    @Test fun screenCameraClampsZoomAndInvertsTouchCoordinates() {
        val camera = StreamCamera()
        val size = androidx.compose.ui.unit.IntSize(600, 400)
        camera.adjust(size, Offset(600f, -600f), 2f)
        assertEquals(Offset(300f, -200f), camera.offset)
        assertEquals(Offset(300f, 200f), camera.point(size, Offset(600f, 0f)))
        camera.adjust(size, Offset.Zero, 8f)
        assertEquals(6f, camera.zoom, 0f)
        camera.fit()
        assertEquals(Offset.Zero, camera.offset)
        assertEquals(1f, camera.zoom, 0f)
    }

    @Test fun trackpadTapUsesTheRustDragWindow() {
        val abi = Native.load("cmux_mobile_link_ffi", StreamTrackpadABI::class.java)
        val handle = checkNotNull(abi.cmux_screen_trackpad_new())
        try {
            Memory(96L).use { out ->
                Memory(8L).use { count ->
                    assertEquals(0, abi.cmux_screen_trackpad_touch_down(handle, 0.0, out, count))
                    assertEquals(0, abi.cmux_screen_trackpad_touch_up(handle, 0.08, out, count))
                    assertEquals(1L, count.getLong(0))
                    assertEquals(1, out.getInt(0))
                    assertEquals(0, abi.cmux_screen_trackpad_advance(handle, 1.0, out, count))
                    assertEquals(1L, count.getLong(0))
                    assertEquals(2, out.getInt(0))
                }
            }
        } finally {
            abi.cmux_screen_trackpad_free(handle)
        }
    }
}
