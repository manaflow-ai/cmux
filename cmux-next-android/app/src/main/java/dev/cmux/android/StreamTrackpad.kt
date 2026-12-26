package dev.cmux.android

import android.os.SystemClock
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.pointerInput
import com.sun.jna.Library
import com.sun.jna.Memory
import com.sun.jna.Native
import com.sun.jna.Pointer
import com.sun.jna.Structure
import kotlin.math.ceil

// cmux-rd-core/include/cmux_screen_kit.h. The Android targets are both 64 bit.
@Structure.FieldOrder("minimumGain", "maximumGain", "slowSpeed", "fastSpeed")
internal class StreamAcceleration : Structure(), Structure.ByValue {
    @JvmField var minimumGain = 0.0
    @JvmField var maximumGain = 0.0
    @JvmField var slowSpeed = 0.0
    @JvmField var fastSpeed = 0.0
}

@Structure.FieldOrder("x", "y")
internal class StreamDelta : Structure(), Structure.ByValue {
    @JvmField var x = 0.0
    @JvmField var y = 0.0
}

@Suppress("FunctionName")
internal interface StreamTrackpadABI : Library {
    fun cmux_screen_click_snap_new(): Pointer?
    fun cmux_screen_click_snap_free(snap: Pointer)
    fun cmux_screen_click_snap_point(
        snap: Pointer, point: StreamDelta, time: Double, radius: Double, out: Pointer,
    ): Int
    fun cmux_screen_scroll_quantize(
        quantizer: Pointer, travel: StreamDelta, pixels: Byte, scale: Double, dx: Pointer, dy: Pointer,
    ): Int
    fun cmux_screen_maximum_zoom(fit: Double): Double
    fun cmux_screen_same_zoom(a: Double, b: Double): Byte
    fun cmux_screen_demand_long_edge(frame: StreamFrameSize, zoom: Double, displayScale: Double): Long
    fun cmux_screen_page_target(page: Long, count: Long, velocity: Double, moved: Double, width: Double): Long
    fun cmux_screen_trackpad_new(): Pointer?
    fun cmux_screen_trackpad_free(handle: Pointer)
    fun cmux_screen_trackpad_touch_down(handle: Pointer, time: Double, out: Pointer, count: Pointer): Int
    fun cmux_screen_trackpad_touch_moved(
        handle: Pointer, dx: Double, dy: Double, time: Double, out: Pointer, count: Pointer,
    ): Int
    fun cmux_screen_trackpad_touch_up(handle: Pointer, time: Double, out: Pointer, count: Pointer): Int
    fun cmux_screen_trackpad_cancel(handle: Pointer, out: Pointer, count: Pointer): Int
    fun cmux_screen_trackpad_advance(handle: Pointer, time: Double, out: Pointer, count: Pointer): Int
    fun cmux_screen_trackpad_state(handle: Pointer, held: Pointer, pending: Pointer, deadline: Pointer): Int
    fun cmux_screen_acceleration_default(): StreamAcceleration
    fun cmux_screen_acceleration_delta(
        curve: StreamAcceleration, dx: Double, dy: Double, dt: Double, scale: Double,
    ): StreamDelta
}

internal val trackpadABI by lazy { Native.load("cmux_mobile_link_ffi", StreamTrackpadABI::class.java) }

/** Touch timestamps and timers use uptime, as Android MotionEvent does. The same Rust
 * trackpad instance handles a second tap after release, long presses and cancelled drags.
 */
internal fun Modifier.streamTrackpad(
    owner: Any,
    move: (delta: Offset, pressed: Boolean) -> Unit,
    transform: (pan: Offset, zoom: Float) -> Unit,
    secondary: () -> Unit = {},
    zoomEnded: () -> Unit = {},
) = pointerInput(owner) {
    val api = trackpadABI
    val curve = api.cmux_screen_acceleration_default()
    val handle = api.cmux_screen_trackpad_new() ?: return@pointerInput
    val actions = Memory(3L * 32) // CMUX_SCREEN_TRACKPAD_MAX_ACTIONS × sizeof(CmuxScreenTrackpadAction)
    val state = Memory(24)
    val count = state.share(16)
    val pending = state.share(1)
    val deadline = state.share(8)
    var held = false
    fun applyActions(status: Int) {
        if (status != 0) return
        for (i in 0L until count.getLong(0).coerceIn(0L, 3L)) {
            val start = i * 32
            when (actions.getInt(start)) {
                1 -> { held = true; move(Offset.Zero, held) }
                2 -> { held = false; move(Offset.Zero, held) }
                else -> {
                    val delta = api.cmux_screen_acceleration_delta(curve, actions.getDouble(start + 8),
                        actions.getDouble(start + 16), actions.getDouble(start + 24), 1.0)
                    move(Offset(delta.x.toFloat(), delta.y.toFloat()), held)
                }
            }
        }
    }
    try {
        awaitPointerEventScope {
            var touches = 0
            var multi = false
            var zooming = false
            var twoFingerTap = false
            var start = 0L
            var travel = 0f
            while (true) {
                val status = api.cmux_screen_trackpad_state(handle, state, pending, deadline)
                val event = if (status == 0 && pending.getByte(0).toInt() != 0) {
                    val wait = ceil(deadline.getDouble(0) * 1000.0).toLong() - SystemClock.uptimeMillis()
                    withTimeoutOrNull(wait.coerceAtLeast(1L)) { awaitPointerEvent() }
                } else awaitPointerEvent()
                if (event == null) {
                    applyActions(api.cmux_screen_trackpad_advance(handle,
                        SystemClock.uptimeMillis() / 1000.0, actions, count))
                    continue
                }
                val finger = event.changes.firstOrNull() ?: continue
                val seconds = finger.uptimeMillis / 1000.0
                val active = event.changes.count { it.pressed }
                if (touches == 0 && active > 0) {
                    start = finger.uptimeMillis
                    travel = 0f
                    twoFingerTap = false
                }
                if (multi || active > 1) {
                    travel += event.changes.maxOf { (it.position - it.previousPosition).getDistance() }
                }
                when {
                    active > 1 || event.changes.any { it.isConsumed } -> {
                        if (!multi && active == 2 && !held) twoFingerTap = true
                        if (active > 2 || event.changes.any { it.isConsumed }) twoFingerTap = false
                        if (!multi) applyActions(api.cmux_screen_trackpad_cancel(handle, actions, count))
                        multi = true
                        if (active > 1 && travel > viewConfiguration.touchSlop && event.changes.none { it.isConsumed }) {
                            twoFingerTap = false
                            val zoom = event.calculateZoom()
                            if (zoom != 1f) zooming = true
                            transform(event.calculatePan() / density, zoom)
                        }
                    }
                    multi -> if (active == 0 && twoFingerTap && finger.uptimeMillis - start < 350) secondary()
                    active == 0 && touches > 0 ->
                        applyActions(api.cmux_screen_trackpad_touch_up(handle, seconds, actions, count))
                    active > 0 && touches == 0 ->
                        applyActions(api.cmux_screen_trackpad_touch_down(handle, seconds, actions, count))
                    active > 0 -> {
                        val delta = (finger.position - finger.previousPosition) / density
                        applyActions(api.cmux_screen_trackpad_touch_moved(handle, delta.x.toDouble(),
                            delta.y.toDouble(), seconds, actions, count))
                    }
                }
                if (zooming && active < 2) {
                    zooming = false
                    if (event.changes.none { it.isConsumed }) zoomEnded()
                }
                if (active == 0) multi = false
                touches = active
                event.changes.forEach { it.consume() }
            }
        }
    } finally {
        try {
            applyActions(api.cmux_screen_trackpad_cancel(handle, actions, count))
        } finally {
            api.cmux_screen_trackpad_free(handle)
            actions.close()
            state.close()
        }
    }
}
