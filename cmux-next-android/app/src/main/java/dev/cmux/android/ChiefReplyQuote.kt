package dev.cmux.android

import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** The quote belongs to the original sender. The reply can be on either side. */
@Composable
internal fun ChiefReplyQuote(
    body: String, count: Int, mine: Boolean, maxWidth: Dp, displacement: Float, connector: ChiefReplyConnector?,
) {
    val label = if (count > 0) pluralStringResource(R.plurals.chief_reply_count, count, count) else null
    val colors = MaterialTheme.colorScheme
    val quoteHeight = with(LocalDensity.current) { 26.sp.toDp() }
    Column(
        Modifier.fillMaxWidth().graphicsLayer { translationX = -displacement.dp.toPx() }
            .onSizeChanged { connector?.blockHeight = it.height }
            .semantics(mergeDescendants = true) {
                contentDescription = if (label == null) body else "$body, $label"
            },
        horizontalAlignment = if (mine) Alignment.End else Alignment.Start,
    ) {
        Box(
            Modifier.widthIn(min = 48.dp, max = maxOf(48.dp, maxWidth)).heightIn(min = quoteHeight)
                .onSizeChanged { connector?.quoteHeight = it.height }
                .border(1.dp, colors.onSurface.copy(alpha = .19f), CircleShape)
                .padding(horizontal = 10.dp),
            contentAlignment = Alignment.CenterStart,
        ) {
            Text(
                remember(body) { chiefText(body) }, color = colors.onSurfaceVariant,
                fontSize = 11.sp, lineHeight = 14.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
            )
        }
        if (label != null) {
            Text(
                label, Modifier.padding(start = 30.dp, end = 10.dp, top = 6.dp).testTag("chief.quoteReplies"),
                color = colors.primary, fontSize = 12.sp, lineHeight = 15.sp,
            )
        }
        Spacer(Modifier.height(10.dp))
    }
}

/** The three siblings are measured in one column. Read their heights only during drawing. */
internal class ChiefReplyConnector(private val quoteMine: Boolean, private val replyMine: Boolean, dark: Boolean) {
    var quoteHeight by mutableIntStateOf(0)
    var blockHeight by mutableIntStateOf(0)
    var replyHeight by mutableIntStateOf(0)
    private val ink = if (dark) Color.White.copy(alpha = .16f) else Color.Black.copy(alpha = .08f)

    val line = Modifier.drawBehind {
        if (quoteHeight == 0 || blockHeight == 0 || replyHeight == 0) return@drawBehind
        val stroke = 4.dp.toPx()
        val inset = 16.dp.toPx()
        val rtl = layoutDirection == LayoutDirection.Rtl
        val x = if (rtl) size.width - inset else inset
        val dx = 32.dp.toPx() * (if (rtl) -1 else 1)
        val drop = 2.dp.toPx()
        // Leave 7 dp of clear space outside a round cap, including its radius.
        val gap = 7.dp.toPx() + stroke / 2
        val start = if (quoteMine) quoteHeight / 2f + drop else quoteHeight + gap
        val end = if (replyMine) blockHeight + replyHeight / 2f + drop else blockHeight - gap
        if (end <= start) return@drawBehind
        val turn = minOf(32.dp.toPx(), (end - start) / if (quoteMine && replyMine) 2f else 1f)
        val path = Path().apply {
            if (quoteMine) {
                moveTo(x + dx, start)
                cubicTo(x + dx * .2f, start, x, start + turn * .2f, x, start + turn)
            } else moveTo(x, start)
            if (replyMine) {
                lineTo(x, end - turn)
                cubicTo(x, end - turn * .2f, x + dx * .2f, end, x + dx, end)
            } else lineTo(x, end)
        }
        drawPath(path, ink, style = Stroke(width = stroke, cap = StrokeCap.Round))
    }
}
