package dev.cmux.android

import androidx.compose.ui.geometry.Offset
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class StreamBrowserInputTest {
    private val packets = mutableListOf<JSONObject>()
    private val delivery = mutableListOf<Boolean>()
    private val gesture = StreamBrowserGesture { packet, reliable ->
        packets.add(packet)
        delivery.add(reliable)
    }
    private val here = Offset(17f, 25f)

    @Test fun positionsUseTheSameRoundedCssExtentAsScreenUpdates() {
        val view = StreamRect(1000, 90)
        val screen = view.cssSize(3f)
        val advertised = view.screen(3f)
        assertEquals(advertised.getInt("css_width"), screen.width)
        assertEquals(advertised.getInt("css_height"), screen.height)
        assertEquals(Offset(166.5f, 32f), view.css(Offset(500f, 45f), screen))
    }

    @Test fun browserHoverIsUnpressedAndSecondaryClickDoesNotLeakIntoSimulatorDrag() {
        gesture.click(here, secondary = false)
        gesture.click(here, secondary = true)
        assertEquals(listOf("move", "down", "up", "move", "down", "up"), packets.map { it.getString("kind") })
        assertEquals(listOf(0, 0, 0, 0, 2, 2), packets.map { it.getInt("button") })
        assertEquals(listOf(0, 1, 0, 0, 2, 0), packets.map { it.getInt("buttons") })
        assertEquals(listOf(false, true, true, false, true, true), delivery)
        assertTrue(packets.all { it.getDouble("x") == 17.0 && it.getDouble("y") == 25.0 })
        assertEquals(1, StreamWire.pointer("move", 0f, 0f).getInt("buttons"))
    }

    @Test fun directWheelStartsAndEndsAtZeroAndRequiresMoreThanTwoHundredPointsPerSecond() {
        gesture.pan(here, Offset(10f, 5f))
        gesture.pan(here, Offset(-3f, 7f))
        assertFalse(gesture.release(here, Offset(120f, 160f)))
        assertEquals(listOf("began", "changed", "ended"), packets.map { it.getString("phase") })
        assertEquals(listOf(0.0, -3.0, 0.0), packets.map { it.getDouble("dx") })
        assertEquals(listOf(0.0, 7.0, 0.0), packets.map { it.getDouble("dy") })
        assertTrue(packets.all { it.getString("momentum_phase") == "none" && it.getBoolean("precise") })
        assertEquals(listOf(true, false, true), delivery)
    }

    @Test fun flingKeepsLastAnchorClampsFramesAndEndsExactlyOnceOnInterruption() {
        gesture.pan(Offset.Zero, here)
        assertTrue(gesture.release(here, Offset(600f, -300f)))
        assertTrue(gesture.step(1.0 / 60.0))
        assertTrue(gesture.step(0.8))
        gesture.finish()
        gesture.finish()
        assertFalse(gesture.step(1.0 / 60.0))
        assertEquals(listOf("none", "none", "began", "changed", "changed", "ended"),
            packets.map { it.getString("momentum_phase") })
        assertTrue(packets.drop(2).all {
            it.getString("phase") == "none" && it.getDouble("x") == 17.0 && it.getDouble("y") == 25.0
        })
        assertEquals(9.5, packets[3].getDouble("dx"), 0.0001)
        assertEquals(-4.75, packets[3].getDouble("dy"), 0.0001)
        assertEquals(24.4351875, packets[4].getDouble("dx"), 0.0001)
        assertEquals(listOf(true, true, true, false, false, true), delivery)
    }

    @Test fun flingStopsAtTwentyPointsPerSecond() {
        gesture.pan(here, Offset.Zero)
        assertTrue(gesture.release(here, Offset(201f, 0f)))
        repeat(44) { assertTrue(gesture.step(1.0 / 60.0)) }
        assertFalse(gesture.step(1.0 / 60.0))
        assertEquals("ended", packets.last().getString("momentum_phase"))
        assertTrue(delivery.last())
    }

    @Test fun transitioningToPinchClosesWheelAndKeepsCumulativeScaleAndLastCenter() {
        gesture.pan(here, Offset.Zero)
        gesture.pinch(Offset(10f, 20f), 1f)
        gesture.pinch(Offset(12f, 21f), 2f)
        gesture.pinch(here, 0.75f)
        gesture.finish(cancelled = false)
        assertEquals(listOf("wheel", "wheel", "pinch", "pinch", "pinch", "pinch"), packets.map { it.getString("e") })
        assertEquals(listOf("began", "ended", "began", "changed", "changed", "ended"),
            packets.map { it.getString("phase") })
        assertEquals(listOf(1.0, 2.0, 1.5, 1.5), packets.drop(2).map { it.getDouble("scale") })
        assertEquals(17.0, packets.last().getDouble("x"), 0.0)
        assertEquals(25.0, packets.last().getDouble("y"), 0.0)
        assertEquals(listOf(true, true, true, false, false, true), delivery)
    }

    @Test fun interruptedPinchKeepsLastValidScaleAndSuppressesTap() {
        gesture.pinch(here, 1.25f)
        gesture.pinch(here, 0f)
        gesture.pinch(here, Float.NaN)
        gesture.finish()
        gesture.finish()
        assertTrue(packets.all { it.getString("e") == "pinch" && it.getDouble("scale") == 1.25 })
        assertEquals(listOf("began", "changed", "changed", "cancelled"), packets.map { it.getString("phase") })
        assertTrue(delivery.last())
    }

    @Test fun onlyALiveLongPressCanOpenOneContextMenuAndSelectIsIndependent() {
        val menus = StreamContextMenu()
        fun offer(kind: String) = StreamWire.message("menu.show").put("token", 7L)
            .put("menu", JSONObject().put("kind", kind))
        val context = offer("context")
        val refusal = requireNotNull(menus.reject(context, 1L))
        assertEquals("rb.menu.result", refusal.getString("t"))
        assertEquals("cancel", refusal.getJSONObject("choice").getString("choice"))
        assertEquals(7L, refusal.getLong("token"))
        assertTrue(menus.request(10L))
        assertFalse(menus.request(11L))
        assertNull(menus.reject(offer("select"), 100L))
        assertNull(menus.reject(context, 1_509L))
        assertTrue(menus.reject(context, 1_509L) != null)
        assertTrue(menus.request(2_000L))
        assertTrue(menus.reject(context, 3_500L) != null)
    }
}
