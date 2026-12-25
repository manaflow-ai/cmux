package dev.cmux.android

import androidx.compose.ui.geometry.Offset
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class StreamSimulatorInputTest {
    private val events = mutableListOf<Pair<String, Offset>>()
    private val start = Offset(2f, 20f)
    private val near = Offset(4f, 21f)
    private val far = Offset(6f, 80f)
    private fun finger(edge: Boolean) = StreamSimulatorFinger(start, edge) { kind, point ->
        events.add(kind to point)
    }

    @Test fun backSwipeSendsNothing() {
        val touch = finger(true)
        touch.move(near, false)
        touch.finish()
        assertTrue(events.isEmpty())
    }

    @Test fun edgeTapReplaysTheOriginalDownBeforeLifting() {
        val touch = finger(true)
        touch.move(near, false)
        touch.finish(near)
        touch.finish()
        assertEquals(listOf("down" to start, "up" to near), events)
    }

    @Test fun verticalEdgeDragWaitsForThePagerThenReleasesEvenOnCancel() {
        val touch = finger(true)
        touch.move(near, false)
        assertTrue(events.isEmpty())
        touch.move(far, true)
        touch.finish()
        touch.finish()
        assertEquals(listOf("down" to start, "move" to far, "up" to far), events)
    }

    @Test fun ordinaryLongPressDoesNotWaitForMotion() {
        val touch = finger(false)
        assertEquals(listOf("down" to start), events)
        touch.move(near, false)
        touch.finish(far)
        assertEquals(listOf("down" to start, "move" to near, "up" to far), events)
    }
}
