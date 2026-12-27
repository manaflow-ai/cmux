package dev.cmux.android

import android.os.SystemClock
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.util.VelocityTracker
import kotlin.math.pow
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import org.json.JSONObject

/** The Mac expects CSS coordinates in the integer viewport advertised by rb.screen. */
internal fun StreamRect.css(at: Offset, screen: StreamRect) = Offset(
    at.x / width.coerceAtLeast(1) * screen.width,
    at.y / height.coerceAtLeast(1) * screen.height,
)

/** Gesture edges are reliable. Intermediate updates may be coalesced by BrowserStream.
 * Input is already in CSS coordinates, deltas and velocities are in logical points. */
internal class StreamBrowserGesture(private val input: (JSONObject, Boolean) -> Unit) {
    private var at = Offset.Zero
    private var scale = 1f
    private var velocity = Offset.Zero
    var panning = false
        private set
    var pinching = false
        private set

    fun click(point: Offset, secondary: Boolean) {
        val button = if (secondary) 2 else 0
        input(StreamWire.pointer("move", point.x, point.y).put("buttons", 0), false)
        input(StreamWire.pointer("down", point.x, point.y)
            .put("button", button).put("buttons", if (secondary) 2 else 1), true)
        input(StreamWire.pointer("up", point.x, point.y).put("button", button), true)
    }

    private fun wheel(phase: String, momentum: String, delta: Offset = Offset.Zero) {
        input(StreamWire.wheel(at.x, at.y, delta.x, delta.y, phase, momentum),
            phase != "changed" && momentum != "changed")
    }

    fun pan(point: Offset, delta: Offset) {
        at = point
        if (panning) wheel("changed", "none", delta) else {
            panning = true
            wheel("began", "none")
        }
    }

    fun pinch(center: Offset, factor: Float) {
        if (panning) finish()
        at = center
        val next = scale * factor
        if (next.isFinite() && next > 0f) scale = next
        input(StreamWire.pinch(if (pinching) "changed" else "began", scale, at.x, at.y), !pinching)
        pinching = true
    }

    /** Only a normal one-finger release can start inertia. */
    fun release(point: Offset, speed: Offset): Boolean {
        if (!panning) {
            if (pinching) finish(cancelled = false) else click(point, secondary = false)
            return false
        }
        at = point
        finish()
        val magnitude = speed.getDistance()
        if (!magnitude.isFinite() || magnitude <= 200f) return false
        velocity = speed
        wheel("none", "began")
        return true
    }

    /** StreamedBrowserPage.stepMomentum uses 0.95 per display interval at 60 Hz. */
    fun step(seconds: Double): Boolean {
        if (velocity == Offset.Zero) return false
        val dt = seconds.coerceIn(0.0, 0.05)
        val next = velocity * 0.95.pow(dt * 60).toFloat()
        if (next.getDistance() < 20f) {
            finish()
            return false
        }
        velocity = next
        wheel("none", "changed", velocity * dt.toFloat())
        return true
    }

    fun finish(cancelled: Boolean = true) {
        if (panning) wheel("ended", "none")
        if (pinching) input(StreamWire.pinch(if (cancelled) "cancelled" else "ended", scale, at.x, at.y), true)
        if (velocity != Offset.Zero) wheel("none", "ended")
        panning = false
        pinching = false
        scale = 1f
        velocity = Offset.Zero
    }
}

internal fun Modifier.streamBrowserInput(
    owner: Any, viewport: StreamRect, askMenu: () -> Boolean, input: (JSONObject, Boolean) -> Unit,
) = pointerInput(owner, viewport) {
    val screen = viewport.cssSize(density)
    fun css(at: Offset) = viewport.css(at, screen)
    coroutineScope {
        val animations = this
        var fling: Job? = null
        val gesture = StreamBrowserGesture(input)
        try {
            awaitEachGesture {
                val down = awaitFirstDown()
                // Inertia must keep running while the recognizer waits for the next touch.
                fling?.cancel()
                gesture.finish()
                val tracker = VelocityTracker()
                tracker.addPosition(down.uptimeMillis, down.position)
                var last = down.position
                val deadline = down.uptimeMillis + viewConfiguration.longPressTimeoutMillis
                var released = false
                try {
                    while (true) {
                        val event = if (gesture.panning || gesture.pinching) awaitPointerEvent() else {
                            val remaining = deadline - SystemClock.uptimeMillis()
                            if (remaining <= 0L) null else withTimeoutOrNull(remaining) { awaitPointerEvent() }
                        }
                        if (event == null) {
                            if (askMenu()) gesture.click(css(last), secondary = true)
                            break
                        }
                        if (event.changes.any { it.isConsumed }) break
                        val fingers = event.changes.count { it.pressed }
                        if (fingers > 1) {
                            // calculateCentroid excludes newly pressed fingers. Include the second
                            // finger in the centre of the initial pinch too.
                            val center = event.changes.fold(Offset.Zero) { sum, finger ->
                                if (finger.pressed) sum + finger.position else sum
                            } / fingers.toFloat()
                            gesture.pinch(css(center), event.calculateZoom())
                        } else if (gesture.pinching) {
                            gesture.finish(cancelled = false)
                            break
                        } else {
                            val point = event.changes.firstOrNull { it.id == down.id } ?: break
                            val delta = point.position - last
                            last = point.position
                            tracker.addPosition(point.uptimeMillis, last)
                            if (!point.pressed) {
                                val speed = tracker.calculateVelocity()
                                if (gesture.release(css(last), Offset(speed.x, speed.y) / density)) {
                                    fling = animations.launch {
                                        var previous = System.nanoTime()
                                        while (true) {
                                            val now = withFrameNanos { it }
                                            if (!gesture.step((now - previous) / 1e9)) break
                                            previous = now
                                        }
                                    }
                                }
                                released = true
                                point.consume()
                                break
                            }
                            if (gesture.panning || (last - down.position).getDistance() > viewConfiguration.touchSlop) {
                                gesture.pan(css(last), delta / density)
                            }
                        }
                        event.changes.forEach { it.consume() }
                    }
                } finally {
                    if (!released) gesture.finish()
                }
            }
        } finally {
            fling?.cancel()
            gesture.finish()
        }
    }
}

/** A Mac context menu is a reply to a request from a live long press.
 * Unsolicited or late replies must be cancelled on the host. Selects are independent. */
internal class StreamContextMenu {
    private var deadline: Long? = null

    fun request(now: Long): Boolean {
        if (deadline?.let { now < it } == true) return false
        deadline = now + 1_500L
        return true
    }

    fun reject(event: JSONObject, now: Long): JSONObject? {
        if (event.optString("t") != "rb.menu.show" ||
            event.optJSONObject("menu")?.optString("kind") != "context") return null
        val token = event.opt("token") as? Number ?: return null
        val waiting = deadline
        deadline = null
        if (waiting != null && now < waiting) return null
        return StreamWire.message("menu.result").put("token", token)
            .put("choice", JSONObject().put("choice", "cancel"))
    }
}
