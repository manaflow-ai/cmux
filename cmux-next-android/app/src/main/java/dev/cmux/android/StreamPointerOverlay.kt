package dev.cmux.android

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.absoluteOffset
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.platform.LocalDensity
import kotlin.math.roundToInt

/** Draws host telepointers in the same content box as the video. The parent
 * applies the stream camera transform to both, so zoom and pan remain aligned. */
internal fun streamPictureSize(size: StreamRect, frame: StreamRect, fit: Boolean): StreamRect {
    val sx = size.width.toFloat() / frame.width
    val sy = size.height.toFloat() / frame.height
    val scale = if (fit) minOf(sx, sy) else maxOf(sx, sy)
    return StreamRect((frame.width * scale).roundToInt(), (frame.height * scale).roundToInt())
}

@Composable
internal fun StreamPointerOverlay(input: StreamInput, size: StreamRect, frame: StreamRect, fit: Boolean) {
    val density = LocalDensity.current
    val picture = streamPictureSize(size, frame, fit)
    fun position(point: Offset, dx: Float, dy: Float): Modifier = Modifier.absoluteOffset {
        IntOffset(
            (size.width / 2f + (point.x - 0.5f) * picture.width - dx).roundToInt(),
            (size.height / 2f + (point.y - 0.5f) * picture.height - dy).roundToInt(),
        )
    }
    val person = input.remotePerson
    val shape = input.cursorShape?.takeIf { it.id == input.activeCursorShapeId }
    if (person != null) {
        if (shape != null) {
            val width = (shape.width * picture.width).coerceAtLeast(1f)
            val height = (shape.height * picture.height).coerceAtLeast(1f)
            Image(
                bitmap = shape.bitmap.asImageBitmap(),
                contentDescription = null,
                modifier = position(person, width * shape.hotspotX, height * shape.hotspotY)
                    .size(with(density) { width.toDp() }, with(density) { height.toDp() }),
            )
        } else {
            StreamPersonPointer(position(person, 3f * density.density, 2f * density.density))
        }
    }
    input.remoteAgent?.let { agent ->
        StreamAgentPointer(position(agent, 12f * density.density, 12f * density.density))
    }
}

@Composable
private fun StreamPersonPointer(modifier: Modifier) {
    Canvas(modifier.size(22.dp)) {
        val tip = Offset(3.dp.toPx(), 2.dp.toPx())
        val path = androidx.compose.ui.graphics.Path().apply {
            moveTo(tip.x, tip.y)
            lineTo(6.dp.toPx(), 18.dp.toPx())
            lineTo(10.dp.toPx(), 13.dp.toPx())
            lineTo(15.dp.toPx(), 20.dp.toPx())
            lineTo(19.dp.toPx(), 17.dp.toPx())
            lineTo(13.dp.toPx(), 10.dp.toPx())
            close()
        }
        drawPath(path, Color.White)
        drawPath(path, Color.Black, style = androidx.compose.ui.graphics.drawscope.Stroke(1.dp.toPx()))
    }
}

@Composable
private fun StreamAgentPointer(modifier: Modifier) {
    Canvas(modifier.size(24.dp)) {
        val center = Offset(size.width / 2f, size.height / 2f)
        drawCircle(Color(0xCCFFB000), 8.dp.toPx(), center)
        drawCircle(Color.Black, 8.dp.toPx(), center, style = androidx.compose.ui.graphics.drawscope.Stroke(1.5.dp.toPx()))
        drawCircle(Color.White, 2.dp.toPx(), center)
    }
}
