package dev.cmux.android

import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import org.json.JSONObject

/** SimulatorStreamView holds a leading-edge finger while the workspace decides
 * whether this is a back swipe. Only the original finger can drive the Mac. */
internal class StreamSimulatorFinger(
    private val origin: Offset,
    edge: Boolean,
    private val send: (String, Offset) -> Unit,
) {
    private var sent = false
    private var ended = false
    private var last = origin

    init {
        if (!edge) begin()
    }

    private fun begin() {
        if (sent) return
        sent = true
        send("down", origin)
    }

    fun move(point: Offset, decided: Boolean) {
        if (ended || !sent && !decided) return
        begin()
        if (last != point) send("move", point)
        last = point
    }

    fun finish(point: Offset? = null) {
        if (ended) return
        ended = true
        // A normal lift at the edge replays the held tap. A cancellation
        // releases only a finger the simulator actually received.
        if (point != null) begin()
        if (sent) send("up", point ?: last)
    }
}

@Composable
internal fun Modifier.streamSimulatorInput(
    owner: Any, viewport: StreamRect, picture: StreamRect, input: (JSONObject, Boolean) -> Unit,
): Modifier {
    val rtl = LocalLayoutDirection.current == LayoutDirection.Rtl
    return pointerInput(owner, viewport, picture, rtl) {
        awaitEachGesture {
            val down = awaitFirstDown()
            val leading = if (rtl) size.width - down.position.x else down.position.x
            val finger = StreamSimulatorFinger(down.position, leading <= 20.dp.toPx()) { kind, point ->
                val (x, y) = viewport.fraction(point.x, point.y, picture)
                input(StreamWire.pointer(kind, x, y), kind != "move")
            }
            try {
                while (true) {
                    // The pager gets the Initial pass. A consumed move belongs to it.
                    val event = awaitPointerEvent()
                    val point = event.changes.firstOrNull { it.id == down.id } ?: break
                    if (point.isConsumed) break
                    if (!point.pressed) {
                        finger.finish(point.position)
                        point.consume()
                        break
                    }
                    val decided = event.changes.size > 1 || point.uptimeMillis - down.uptimeMillis > 350L ||
                        (point.position - down.position).getDistance() >= viewConfiguration.touchSlop
                    finger.move(point.position, decided)
                    point.consume()
                }
            } finally {
                finger.finish()
            }
        }
    }
}
