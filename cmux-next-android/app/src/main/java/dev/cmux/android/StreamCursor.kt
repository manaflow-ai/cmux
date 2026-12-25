package dev.cmux.android

import androidx.compose.ui.geometry.Offset
import com.sun.jna.Library
import com.sun.jna.Memory
import com.sun.jna.Native
import com.sun.jna.Pointer
import com.sun.jna.Structure

/** Direct JNA view of cmux-rd-core's shared cursor geometry/cache ABI. */
@Structure.FieldOrder("width", "height")
internal class StreamCursorSize : Structure(), Structure.ByValue {
    @JvmField var width = 0.0
    @JvmField var height = 0.0
}

@Structure.FieldOrder("x", "y")
internal class StreamCursorPoint : Structure(), Structure.ByValue {
    @JvmField var x = 0.0
    @JvmField var y = 0.0
}

@Structure.FieldOrder("size", "hotspot", "points")
internal class StreamCursorGeometry : Structure(), Structure.ByValue {
    @JvmField var size = StreamCursorSize()
    @JvmField var hotspot = StreamCursorPoint()
    @JvmField var points = StreamCursorSize()
}

@Structure.FieldOrder("x", "y", "width", "height")
internal class StreamCursorRect : Structure(), Structure.ByValue {
    @JvmField var x = 0.0
    @JvmField var y = 0.0
    @JvmField var width = 0.0
    @JvmField var height = 0.0
}

@Structure.FieldOrder("rect", "pixelsPerPoint")
internal class StreamCursorPlacement : Structure(), Structure.ByValue {
    @JvmField var rect = StreamCursorRect()
    @JvmField var pixelsPerPoint = 1.0
}

@Suppress("FunctionName")
internal interface StreamCursorABI : Library {
    fun cmux_screen_cursor_placement(
        geometry: StreamCursorGeometry,
        pointer: StreamCursorPoint,
        frame: StreamCursorSize,
    ): StreamCursorPlacement
    fun cmux_screen_cursor_cache_new(): Pointer?
    fun cmux_screen_cursor_cache_free(cache: Pointer)
    fun cmux_screen_cursor_cache_add(
        cache: Pointer,
        id: Pointer,
        idLength: Long,
        geometry: StreamCursorGeometry,
        outCurrent: Pointer,
        evicted: Pointer,
        evictedCapacity: Long,
        outEvictedLength: Pointer,
    ): Int
    fun cmux_screen_cursor_cache_select(
        cache: Pointer,
        id: Pointer?,
        idLength: Long,
        outChanged: Pointer,
    ): Int
    fun cmux_screen_cursor_cache_reset(cache: Pointer): Int
}

internal val streamCursorABI by lazy { Native.load("cmux_mobile_link_ffi", StreamCursorABI::class.java) }

internal data class StreamCursorPlacementValue(
    val x: Float,
    val y: Float,
    val width: Float,
    val height: Float,
    val pixelsPerPoint: Float,
)

internal fun StreamCursorShape.geometry(): StreamCursorGeometry = StreamCursorGeometry().apply {
    size.width = width.toDouble()
    size.height = height.toDouble()
    hotspot.x = hotspotX.toDouble()
    hotspot.y = hotspotY.toDouble()
    points.width = pointWidth.toDouble()
    points.height = pointHeight.toDouble()
}

/** Android owns decoded bitmaps. Rust owns ids, LRU order, selection and
 * frame-pixel placement. All methods are called on the stream's Main thread. */
internal class StreamCursorCache : AutoCloseable {
    private val abi = streamCursorABI
    private val handle = lazy { checkNotNull(abi.cmux_screen_cursor_cache_new()) }
    private val shapes = mutableMapOf<String, StreamCursorShape>()
    // An image can remain on screen while Rust evicts its id and waits for
    // another shape. Compose can also draw an earlier frame after replacement.
    // Retain the displayed bitmap independently and let Android reclaim it.
    private var displayed: StreamCursorShape? = null
    private var closed = false

    fun add(shape: StreamCursorShape): StreamCursorShape? {
        if (closed) return null
        val bytes = shape.id.toByteArray()
        if (bytes.size !in 1..MAX_ID_BYTES) return displayed
        Memory(bytes.size.toLong()).use { id ->
            id.write(0, bytes, 0, bytes.size)
            Memory(1).use { current ->
                Memory(Native.SIZE_T_SIZE.toLong()).use { length ->
                    // Every id supplied to Rust fits this buffer. The ABI writes
                    // one bool and a size_t on our two 64-bit Android targets.
                    Memory(MAX_ID_BYTES.toLong()).use { evicted ->
                        val status = abi.cmux_screen_cursor_cache_add(
                            handle.value, id, bytes.size.toLong(), shape.geometry(),
                            current, evicted, evicted.size(), length,
                        )
                        if (status != 0) return displayed
                        val count = length.getLong(0).toInt()
                        if (count in 1..MAX_ID_BYTES) {
                            shapes.remove(String(evicted.getByteArray(0, count), Charsets.UTF_8))
                        }
                        shapes[shape.id] = shape
                        if (current.getByte(0).toInt() != 0) displayed = shape
                    }
                }
            }
        }
        return displayed
    }

    fun select(id: String?): StreamCursorShape? {
        if (closed || id == null) return displayed
        val bytes = id.toByteArray()
        if (bytes.size !in 1..MAX_ID_BYTES) return displayed
        Memory(bytes.size.toLong()).use { memory ->
            memory.write(0, bytes, 0, bytes.size)
            Memory(1).use { changed ->
                val status = abi.cmux_screen_cursor_cache_select(handle.value, memory, bytes.size.toLong(), changed)
                if (status == 0 && changed.getByte(0).toInt() != 0) displayed = shapes[id]
            }
        }
        return displayed
    }

    fun placement(shape: StreamCursorShape, pointer: Offset, frame: StreamRect): StreamCursorPlacementValue? {
        if (closed || frame.width <= 0 || frame.height <= 0 || !pointer.x.isFinite() || !pointer.y.isFinite()) return null
        val p = StreamCursorPoint().apply {
            x = pointer.x.toDouble() * frame.width
            y = pointer.y.toDouble() * frame.height
        }
        val f = StreamCursorSize().apply {
            width = frame.width.toDouble()
            height = frame.height.toDouble()
        }
        val result = abi.cmux_screen_cursor_placement(shape.geometry(), p, f)
        return StreamCursorPlacementValue(
            result.rect.x.toFloat(), result.rect.y.toFloat(), result.rect.width.toFloat(),
            result.rect.height.toFloat(), result.pixelsPerPoint.toFloat(),
        )
    }

    fun reset() {
        if (closed) return
        if (handle.isInitialized()) check(abi.cmux_screen_cursor_cache_reset(handle.value) == 0)
        shapes.clear()
        displayed = null
    }

    override fun close() {
        if (closed) return
        closed = true
        if (handle.isInitialized()) abi.cmux_screen_cursor_cache_free(handle.value)
        shapes.clear()
        displayed = null
    }

    private companion object {
        const val MAX_ID_BYTES = 4096
    }
}
