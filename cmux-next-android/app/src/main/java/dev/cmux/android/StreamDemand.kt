package dev.cmux.android

import com.sun.jna.Structure

@Structure.FieldOrder("width", "height")
internal class StreamFrameSize : Structure(), Structure.ByValue {
    @JvmField var width = 0.0
    @JvmField var height = 0.0
}

/** The Mac adapts encoding to the whole displayed surface, including the part
 * cropped by Fill. Compose's measured size is already in physical pixels. */
internal fun streamDemand(frame: StreamRect, viewport: StreamRect, fit: Boolean, zoom: Float): Int? {
    if (frame.width <= 0 || frame.height <= 0 || viewport.width <= 0 || viewport.height <= 0 ||
        !zoom.isFinite() || zoom <= 0f) return null
    val source = StreamFrameSize().apply {
        width = frame.width.toDouble()
        height = frame.height.toDouble()
    }
    val sx = viewport.width / source.width
    val sy = viewport.height / source.height
    val scale = if (fit) minOf(sx, sy) else maxOf(sx, sy)
    val edge = trackpadABI.cmux_screen_demand_long_edge(source, scale * zoom, 1.0)
    return edge.takeIf { it in 1L..Int.MAX_VALUE.toLong() }?.toInt()
}
