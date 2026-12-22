package dev.cmux.android

import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.RadioButtonUnchecked
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.horizontalDrag
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Reply
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.Alignment
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.layout.positionOnScreen
import androidx.compose.ui.unit.toSize
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** Preserve short bold spans in the same wrapping metrics as ordinary bubbles. */
internal fun chiefText(body: String) = buildAnnotatedString {
    val spans = Regex("\\*\\*(.+?)\\*\\*")
    var cursor = 0
    for (match in spans.findAll(body)) {
        append(body.substring(cursor, match.range.first))
        withStyle(SpanStyle(fontWeight = FontWeight.SemiBold)) { append(match.groupValues[1]) }
        cursor = match.range.last + 1
    }
    append(body.substring(cursor))
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun ChiefMessageRow(
    row: ChiefBubble, session: ChiefSession, quote: String?, accent: Color, zoom: Float,
    offset: Float, showRead: Boolean, reply: (() -> Unit)?, options: () -> Unit,
    failedRetry: (() -> Unit)? = null,
    selecting: Boolean = false, selected: Boolean = false, toggleSelection: () -> Unit = {},
    actionAnchor: ((Rect) -> Unit)? = null,
    translatedText: String? = null,
    translationCaption: String? = null,
    toggleTranslation: () -> Unit = {},
    quoteReplies: Int = 0, quoteMine: Boolean = false,
) {
    val colors = MaterialTheme.colorScheme
    val chiefColors = LocalChiefColors.current
    val dark = colors.background.luminance() < .5f
    val fallbackShade = if (row.mine) accent else if (dark) Color(0xff262628) else Color(0xffe9e9eb)
    val shade = chiefColors.bubble(row.mine, fallbackShade)
    val messageText = chiefColors.text(row.mine, shade, if (row.mine) Color.White else colors.onBackground)
    val dragReply by rememberUpdatedState(reply)
    // Only the lifted message needs window coordinates. Avoid observing every scroll.
    val anchor = if (actionAnchor == null) Modifier else Modifier.onGloballyPositioned {
        actionAnchor(Rect(it.positionOnScreen(), it.size.toSize()))
    }
    var replyOffset by remember(row.id) { mutableFloatStateOf(0f) }
    val view = LocalView.current
    val acceptsReply = !selecting && !row.retracted && (session.demo || row.seq != null)
    val swipe = if (selecting || reply == null) Modifier else Modifier.pointerInput(row.id, row.mine, acceptsReply) {
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false)
            var total = 0f
            // Like ConversationViewController, claim only a rightward reply.
            // Lock the first horizontal direction once slop is crossed. A
            // leftward pull exits this detector immediately, leaving the
            // transcript owner free to reveal timestamps. Waiting here would
            // let a later rightward reversal incorrectly become a reply.
            var start: androidx.compose.ui.input.pointer.PointerInputChange? = null
            while (start == null) {
                val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id }
                    ?: return@awaitEachGesture
                if (!change.pressed || change.isConsumed) return@awaitEachGesture
                val movement = change.position - down.position
                when (chiefHorizontalOwner(
                    movement.x / density, movement.y / density,
                    viewConfiguration.touchSlop / density,
                )) {
                    ChiefHorizontalOwner.LEFT -> return@awaitEachGesture
                    ChiefHorizontalOwner.UNDECIDED -> continue
                    ChiefHorizontalOwner.RIGHT -> {
                        if (!chiefReplyStarts(
                                row.mine, change.position.x / density, size.width / density,
                                movement.x / density, movement.y / density,
                            )
                        ) return@awaitEachGesture
                        // Keep the drag accumulator in px, matching
                        // horizontalDrag's deltas and updateReply's conversion.
                        total = (movement.x - viewConfiguration.touchSlop).coerceAtLeast(0f)
                        change.consume()
                        start = change
                    }
                }
            }
            var ready = false
            fun updateReply() {
                val distance = total / density
                val crossed = acceptsReply && distance > 40f
                if (ready != crossed) {
                    view.performHapticFeedback(android.view.HapticFeedbackConstants.CLOCK_TICK)
                    ready = crossed
                }
                replyOffset = chiefReplyOffset(distance, acceptsReply)
            }
            updateReply()
            val finished = try {
                horizontalDrag(start.id) { change ->
                    total += change.position.x - change.previousPosition.x
                    updateReply()
                    change.consume()
                }
            } finally {
                replyOffset = 0f
            }
            if (finished && ready) dragReply?.invoke()
        }
    }
    val returning by animateFloatAsState(replyOffset, tween(250, easing = FastOutSlowInEasing), label = "Return reply")
    val displacement = if (replyOffset > 0f) replyOffset else returning
    val rowTranslation = offset + displacement
    val side = if (row.mine) Alignment.End else Alignment.Start
    val displayText = translatedText ?: row.body
    val body = remember(displayText) { chiefText(displayText) }
    val connector = if (quote != null && quoteReplies > 0) {
        remember(row.id, quote, quoteMine, row.mine, dark) { ChiefReplyConnector(quoteMine, row.mine, dark) }
    } else null
    val measureReply = if (connector == null) Modifier else Modifier.onSizeChanged { connector.replyHeight = it.height }
    // Chief asks in the bubble. Replies use the regular composer, including Reply and swipe.
    Box(Modifier.fillMaxWidth()) {
        if (selecting && !row.retracted) {
            Icon(
                if (selected) Icons.Default.CheckCircle else Icons.Default.RadioButtonUnchecked,
                if (selected) "Selected message" else "Select message",
                Modifier.align(Alignment.CenterStart).padding(start = 1.dp).size(25.dp)
                    .clickable(onClickLabel = if (selected) "Deselect message" else "Select message", onClick = toggleSelection)
                    .semantics { contentDescription = if (selected) "Selected message" else "Select message" },
                tint = if (selected) colors.primary else colors.onSurfaceVariant,
            )
        }
        Column(Modifier.fillMaxWidth().padding(start = if (selecting) 32.dp else 0.dp)) {
        row.stamp?.let {
            Text(it, Modifier.align(Alignment.CenterHorizontally).padding(top = 4.dp, bottom = 8.dp),
                color = colors.onSurfaceVariant, fontSize = 12.sp)
        }
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            if (offset < -36f) Text(row.time, Modifier.align(Alignment.CenterEnd),
                fontSize = 12.sp, color = colors.onSurfaceVariant)
            val width = minOf(maxWidth * .76f, 460.dp)
            if (acceptsReply && displacement > 22f) {
                val progress = ((displacement - 22f) / 18f).coerceIn(0f, 1f)
                Icon(Icons.AutoMirrored.Filled.Reply, null, Modifier.align(Alignment.CenterStart)
                    .offset(x = if (row.mine) maxWidth - width - (12 * progress).dp else 4.dp)
                    .size(24.dp).graphicsLayer {
                        scaleX = .4f + .6f * progress
                        scaleY = scaleX
                        alpha = progress
                    }, tint = colors.onSurfaceVariant)
            }
            Column(
                Modifier.fillMaxWidth().graphicsLayer { translationX = rowTranslation.dp.toPx() }
                    .then(connector?.line ?: Modifier),
                horizontalAlignment = side,
            ) {
                if (quote != null) {
                    ChiefReplyQuote(quote, quoteReplies, quoteMine, width, displacement, connector)
                }
                if (row.body.isNotEmpty()) Box(
                    Modifier.widthIn(max = width).then(anchor).testTag("chief.message.${row.id}")
                        .then(measureReply)
                        .then(swipe)
                        .combinedClickable(onClick = { if (selecting) toggleSelection() },
                            onLongClick = if (selecting) null else options,
                            onLongClickLabel = "Message actions")
                        .semantics {
                            val owner = if (row.mine) "You" else "Chief"
                            contentDescription = buildString {
                                append(owner).append(": ").append(displayText)
                                if (row.time.isNotBlank()) append(". ").append(row.time)
                                if (row.delivery != null) append(". ").append(row.delivery)
                            }
                        }
                ) {
                    if (row.attachment == null && row.files.isEmpty()) Canvas(Modifier.align(if (row.mine) Alignment.BottomEnd else Alignment.BottomStart)
                        .offset(y = 7.dp).size(width = 24.dp, height = 20.dp)) {
                        val w = size.width
                        val h = size.height
                        fun x(a: Float) = if (row.mine) w * (1f - a) else a * w
                        drawPath(Path().apply {
                            moveTo(x(.12f), 0f)
                            cubicTo(x(.47f), h * .5f, x(.52f), h * .67f, x(.34f), h)
                            quadraticBezierTo(x(.49f), h, x(.89f), h * .65f)
                            lineTo(x(1f), 0f)
                            close()
                        }, shade)
                    }
                    Box(Modifier.clip(RoundedCornerShape(21.dp)).background(shade)
                        .padding(horizontal = 14.dp, vertical = 9.dp)) {
                        if (!row.mine && ("\n" in displayText || "](http" in displayText)) AgentMarkdown(displayText)
                        else Text(body, color = messageText,
                            fontSize = (17 * zoom).sp, lineHeight = (21 * zoom).sp, letterSpacing = (-.23).sp)
                    }
                }
                if (row.attachment != null) Box(
                    swipe.then(if (row.body.isEmpty()) anchor.then(measureReply) else Modifier)
                        .combinedClickable(onClick = { if (selecting) toggleSelection() },
                            onLongClick = if (selecting) null else options,
                            onLongClickLabel = "Message actions")
                        .testTag("chief.message.${row.id}.media")
                        .semantics { contentDescription = "${if (row.mine) "You" else "Chief"} attachment" },
                ) { ChiefMediaPreview(row.attachment, onClear = null) }
                row.localAttachments.drop(if (row.attachment == null) 0 else 1).forEachIndexed { index, uri ->
                    Box(
                        swipe.then(if (row.body.isEmpty() && row.attachment == null) anchor else Modifier)
                            .combinedClickable(onClick = { if (selecting) toggleSelection() },
                                onLongClick = if (selecting) null else options,
                                onLongClickLabel = "Message actions")
                            .testTag("chief.message.${row.id}.media.${index + 1}")
                            .semantics { contentDescription = "${if (row.mine) "You" else "Chief"} attachment" },
                    ) { ChiefMediaPreview(uri, onClear = null) }
                }
                if (!row.mine) ChiefMacRecordings(session, row.body)
                if (failedRetry != null) {
                    TextButton(
                        onClick = failedRetry,
                        modifier = Modifier.testTag("chief.retry.${row.id}"),
                    ) { Text("Try Again") }
                }
                row.files.forEachIndexed { index, file ->
                    Box(
                        swipe.then(if (index == 0 && row.body.isEmpty() && row.attachment == null) anchor.then(measureReply) else Modifier)
                            .combinedClickable(onClick = { if (selecting) toggleSelection() },
                                onLongClick = if (selecting) null else options,
                                onLongClickLabel = "Message actions")
                            .testTag("chief.message.${row.id}.file")
                            .semantics { contentDescription = "${if (row.mine) "You" else "Chief"} attachment" },
                    ) { ChiefRemoteAttachment(session, file) }
                }
                translationCaption?.let { caption ->
                    Text(
                        caption,
                        Modifier.padding(top = 3.dp).clickable(onClick = toggleTranslation)
                            .semantics { contentDescription = caption },
                        color = colors.primary,
                        fontSize = 12.sp,
                    )
                }
                if (showRead) Text(
                    buildAnnotatedString {
                        withStyle(SpanStyle(fontWeight = FontWeight.SemiBold)) { append("Read") }
                        row.readAt?.let { append(" "); append(it) }
                    },
                    Modifier.padding(top = 5.dp).testTag("chief.receipt"),
                    fontSize = 12.sp, color = colors.onSurfaceVariant,
                )
                if (row.delivery != null) Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(row.delivery, fontSize = 13.sp, color = if (row.retry) colors.error else colors.onSurfaceVariant)
                    if (row.retry) TextButton(onClick = { session.retry(row) }) { Text("Try Again") }
                }
            }
        }
        }
    }
}
