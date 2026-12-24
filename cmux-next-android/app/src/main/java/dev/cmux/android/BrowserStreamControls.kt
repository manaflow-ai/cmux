package dev.cmux.android

import androidx.compose.foundation.ScrollState
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.layout
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt

/** Distances in pixels from the two physical edges of the visible key strip. */
internal fun browserFade(offset: Int, maximum: Int, limit: Float, rtl: Boolean): Pair<Float, Float> {
    if (maximum <= 0 || maximum == Int.MAX_VALUE) return 0f to 0f
    val offsetPx = offset.coerceIn(0, maximum)
    val leading = minOf(limit, offsetPx.toFloat())
    val trailing = minOf(limit, (maximum - offsetPx).toFloat())
    return if (rtl) trailing to leading else leading to trailing
}

internal fun Modifier.browserKeyFade(scrollState: ScrollState): Modifier =
    graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen }.drawWithContent {
        drawContent()
        val (left, right) = browserFade(scrollState.value, scrollState.maxValue,
            minOf(24.dp.toPx(), size.width / 2), layoutDirection == LayoutDirection.Rtl)
        if (left > 0) drawRect(
            Brush.horizontalGradient(listOf(Color.Transparent, Color.Black), endX = left),
            blendMode = BlendMode.DstIn,
        )
        if (right > 0) drawRect(
            Brush.horizontalGradient(listOf(Color.Black, Color.Transparent), startX = size.width - right),
            blendMode = BlendMode.DstIn,
        )
    }

private val rgb = Regex("#[0-9a-fA-F]{6}")
internal fun browserBackground(raw: String?): Color? =
    raw?.takeIf { rgb.matches(it) }?.let { Color(0xff000000L or it.substring(1).toLong(16)) }

/** Width and top edge stay fixed while the old Mac frame runs behind the IME. */
internal fun browserPageHeight(width: Int, height: Int, picture: StreamRect?): Int {
    if (width <= 0 || picture == null || picture.width <= 0 || picture.height <= 0) return height
    return (width.toDouble() * picture.height / picture.width).roundToInt().coerceIn(1, 16384)
}

internal fun Modifier.browserPageFrame(picture: StreamRect?): Modifier = clipToBounds().layout { measurable, constraints ->
    if (!constraints.hasBoundedWidth || !constraints.hasBoundedHeight) {
        val child = measurable.measure(constraints)
        layout(child.width, child.height) { child.place(0, 0) }
    } else {
        val width = constraints.maxWidth
        val height = constraints.maxHeight
        val child = measurable.measure(Constraints.fixed(width, browserPageHeight(width, height, picture)))
        layout(width, height) { child.place(0, 0) }
    }
}

internal fun browserKeyboardShown(tabId: String, activeTabId: String?, requested: Boolean, connected: Boolean) =
    tabId == activeTabId && requested && connected
