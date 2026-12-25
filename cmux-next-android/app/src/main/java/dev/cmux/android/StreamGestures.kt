package dev.cmux.android

import android.os.SystemClock
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateCentroid
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.PointerEventType
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.input.pointer.isSecondaryPressed
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.unit.IntSize
import com.sun.jna.Memory
import kotlin.math.abs

internal class StreamPageMotion(private val moved: Float, velocityX: Float, density: Float) {
    // UIScrollView reports the content offset in points/ms. Android reports the
    // finger speed in px/s, in the opposite direction. Travel and width stay in px.
    private val speed = -velocityX.toDouble() / density / 1_000.0

    fun target(current: Int, count: Int, width: Int): Int =
        trackpadABI.cmux_screen_page_target(current.toLong(), count.toLong(), speed,
            moved.toDouble(), width.toDouble()).toInt()
}

internal class StreamCamera {
    var zoom by mutableFloatStateOf(1f)
        private set
    var offset by mutableStateOf(Offset.Zero)
        private set

    fun fit() {
        zoom = 1f
        offset = Offset.Zero
    }

    fun adjust(size: IntSize, travel: Offset, factor: Float) {
        val next = (zoom * factor).coerceIn(1f, trackpadABI.cmux_screen_maximum_zoom(1.0).toFloat())
        val x = (next - 1f) * size.width / 2
        val y = (next - 1f) * size.height / 2
        val moved = offset * (next / zoom) + travel
        offset = Offset(moved.x.coerceIn(-x, x), moved.y.coerceIn(-y, y))
        zoom = next
    }

    fun point(size: IntSize, at: Offset): Offset {
        val center = Offset(size.width / 2f, size.height / 2f)
        return center + (at - center - offset) / zoom
    }
}

internal fun Modifier.streamScale(camera: StreamCamera) = graphicsLayer {
    scaleX = camera.zoom
    scaleY = camera.zoom
    translationX = camera.offset.x
    translationY = camera.offset.y
}

internal fun Modifier.streamNotch(hide: () -> Unit) = pointerInput(Unit) {
    var travel = 0f
    detectVerticalDragGestures(
        onDragStart = { travel = 0f },
        onDragEnd = { if (travel > 24 * density) hide() },
    ) { change, dy ->
        change.consume()
        travel += dy
    }
}

/** The direct-touch recognizer sends no press while a tap may still become a scroll or pinch.
 * The Rust snapper makes two close taps click the same Mac pixel. */
internal fun Modifier.streamTouch(
    camera: StreamCamera,
    readOnly: Boolean,
    move: (point: Offset, buttons: Int) -> Unit,
    scroll: (Offset) -> Unit,
    resize: (Float) -> Unit,
    page: (StreamPageMotion) -> Unit,
) = pointerInput(camera, readOnly) {
    val api = trackpadABI
    val snap = api.cmux_screen_click_snap_new() ?: return@pointerInput
    val out = Memory(16)
    fun click(at: Offset, mask: Int) {
        val point = camera.point(size, at)
        val raw = StreamDelta().apply {
            x = point.x.toDouble()
            y = point.y.toDouble()
        }
        val result = api.cmux_screen_click_snap_point(snap, raw, SystemClock.uptimeMillis() / 1000.0,
            24.0 * density / camera.zoom, out)
        val fixed = if (result == 0) Offset(out.getDouble(0).toFloat(), out.getDouble(8).toFloat()) else point
        move(fixed, mask)
        move(fixed, 0)
    }
    try {
        awaitEachGesture {
            val first = awaitFirstDown()
            val pointer = first.type == PointerType.Mouse
            val mask = if (currentEvent.buttons.isSecondaryPressed) 4 else 1
            var held = pointer && !readOnly
            var end = first.position
            val speed = VelocityTracker()
            speed.addPosition(first.uptimeMillis, first.position)
            var pair: Offset? = null
            var moved = false
            var pinch = false
            var distance = 0f
            var complete = false
            if (held) move(camera.point(size, end), mask)
            try {
                while (true) {
                    val event = if (!held && !moved && !readOnly && pair == null) {
                        val until = first.uptimeMillis + 350L - SystemClock.uptimeMillis()
                        withTimeoutOrNull(until.coerceAtLeast(1L)) { awaitPointerEvent() }
                    } else awaitPointerEvent()
                    if (event == null) {
                        held = true
                        move(camera.point(size, end), mask)
                        continue
                    }
                    val point = event.changes.firstOrNull { it.id == first.id } ?: break
                    if (point.isConsumed) break
                    speed.addPosition(point.uptimeMillis, point.position)
                    if (!point.pressed) {
                        end = point.position
                        complete = true
                        break
                    }
                    val prior = end
                    end = point.position
                    val fingers = event.changes.count { it.pressed }
                    if (fingers > 1) {
                        if (held) {
                            move(camera.point(size, end), 0)
                            held = false
                        }
                        if (pair == null) pair = event.calculateCentroid()
                        distance += event.changes.maxOf { (it.position - it.previousPosition).getDistance() }
                        val factor = event.calculateZoom()
                        if (abs(factor - 1f) > 0.008f) pinch = true
                        if (pinch) {
                            camera.adjust(size, event.calculatePan(), factor)
                            moved = true
                        } else if (distance > viewConfiguration.touchSlop || moved) {
                            if (readOnly) {
                                camera.adjust(size, event.calculatePan(), 1f)
                            } else {
                                if (!moved) move(camera.point(size, event.calculateCentroid()), 0)
                                scroll(event.calculatePan() / density)
                            }
                            moved = true
                        }
                    } else if (pair == null) {
                        if ((end - first.position).getDistance() > viewConfiguration.touchSlop) moved = true
                        if (held) move(camera.point(size, end), mask)
                        else if (moved && camera.zoom > 1f) camera.adjust(size, end - prior, 1f)
                    }
                    event.changes.forEach { it.consume() }
                }
            } finally {
                if (held) move(camera.point(size, end), 0)
            }
            if (complete && !held) {
                if (!moved && !readOnly) click(pair ?: end, if (pair == null) 1 else 4)
                if (pinch) resize(camera.zoom)
                if (moved && pair == null && api.cmux_screen_same_zoom(camera.zoom.toDouble(), 1.0).toInt() != 0) {
                    page(StreamPageMotion(first.position.x - end.x, speed.calculateVelocity().x, density))
                }
            }
        }
    } finally {
        api.cmux_screen_click_snap_free(snap)
        out.close()
    }
}

internal fun Modifier.streamMouse(
    camera: StreamCamera, move: (Offset) -> Unit, wheel: (Offset) -> Unit,
) = pointerInput(camera) {
    awaitPointerEventScope {
        while (true) {
            val event = awaitPointerEvent()
            val change = event.changes.firstOrNull() ?: continue
            if (change.type != PointerType.Mouse || change.pressed) continue
            if (event.type == PointerEventType.Move || event.type == PointerEventType.Scroll) {
                move(camera.point(size, change.position))
                if (event.type == PointerEventType.Scroll) {
                    wheel(change.scrollDelta * -18f)
                    change.consume()
                }
            }
        }
    }
}
