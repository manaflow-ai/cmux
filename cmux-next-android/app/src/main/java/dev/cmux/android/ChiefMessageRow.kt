package dev.cmux.android

import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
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
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** Preserve short bold spans in the same wrapping metrics as ordinary bubbles. */
private fun chiefText(body: String) = buildAnnotatedString {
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
    offset: Float, showRead: Boolean, move: (Float) -> Unit, reply: () -> Unit, options: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val chiefColors = LocalChiefColors.current
    val dark = colors.background.luminance() < .5f
    val fallbackShade = if (row.mine) accent else if (dark) Color(0xff262628) else Color(0xffe9e9eb)
    val shade = chiefColors.bubble(row.mine, fallbackShade)
    val messageText = chiefColors.text(row.mine, shade, if (row.mine) Color.White else colors.onBackground)
    val dragReply by rememberUpdatedState(reply)
    val dragTimes by rememberUpdatedState(move)
    var replyOffset by remember(row.id) { mutableFloatStateOf(0f) }
    val view = LocalView.current
    val acceptsReply = !row.retracted && (session.demo || row.seq != null)
    val swipe = Modifier.pointerInput(row.id, acceptsReply) {
        var total = 0f
        detectHorizontalDragGestures(
            onDragStart = { total = 0f; replyOffset = 0f },
            onDragCancel = {
                if (total < 0f) dragTimes(0f)
                replyOffset = 0f
            },
            onDragEnd = {
                val threshold = 40.dp.toPx()
                if (acceptsReply && total > threshold) dragReply()
                if (total < 0f) dragTimes(0f)
                replyOffset = 0f
            },
        ) { _, delta ->
            val wasReady = total > 40.dp.toPx()
            val wasRevealing = total < 0f
            total += delta
            if (acceptsReply && (total > 40.dp.toPx()) != wasReady) {
                view.performHapticFeedback(android.view.HapticFeedbackConstants.CLOCK_TICK)
            }
            if (total < 0f) {
                // Timestamp reveal belongs to the shared transcript offset. A
                // rightward reply swipe stays local to this row.
                replyOffset = 0f
                dragTimes((total / density).coerceIn(-76f, 0f))
            } else {
                if (wasRevealing) dragTimes(0f)
                replyOffset = chiefReplyOffset(total / density, acceptsReply)
            }
        }
    }
    val returning by animateFloatAsState(replyOffset, tween(250, easing = FastOutSlowInEasing), label = "Return reply")
    val displacement = if (replyOffset > 0f) replyOffset else returning
    val rowTranslation = offset + displacement
    val side = if (row.mine) Alignment.End else Alignment.Start
    val body = remember(row.body) { chiefText(row.body) }
    var selected by remember { mutableStateOf<String?>(null) }
    if (row.questions.isNotEmpty() && session.demo) {
        val answered = selected
        if (answered != null) Text(answered, color = colors.onSurfaceVariant)
        else AgentQuestionCard(AgentRow(row.id, AgentRowKind.QUESTION, row.body, questions = row.questions)) { answers ->
            selected = row.questions.flatMap { answers[it.id]?.labels(it).orEmpty() }.joinToString(" · ")
        }
        return
    }
    Column(Modifier.fillMaxWidth()) {
        row.pendingQuestions.forEach { question ->
            key(row.id, question.index) { ChiefQuestionView(session, row, question) }
        }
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
            Column(Modifier.fillMaxWidth().graphicsLayer { translationX = rowTranslation.dp.toPx() },
                horizontalAlignment = side) {
                if (quote != null) Text(quote, Modifier.graphicsLayer { translationX = -displacement.dp.toPx() }.widthIn(max = width).padding(horizontal = 8.dp, vertical = 4.dp),
                    color = colors.onSurfaceVariant, fontSize = 13.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                if (row.body.isNotEmpty()) Box(
                    Modifier.widthIn(max = width).testTag("chief.message.${row.id}")
                        .then(swipe)
                        .combinedClickable(onClick = {}, onLongClick = options,
                            onDoubleClick = { if (!row.retracted) session.react(row, "love") }, onLongClickLabel = "Message actions")
                        .semantics {
                            val owner = if (row.mine) "You" else "Chief"
                            contentDescription = buildString {
                                append(owner).append(": ").append(row.body)
                                if (row.tapback != null) append(". Reaction ").append(row.tapback)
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
                        if (!row.mine && ("\n" in row.body || "](http" in row.body)) AgentMarkdown(row.body)
                        else Text(body, color = messageText,
                            fontSize = (17 * zoom).sp, lineHeight = (21 * zoom).sp, letterSpacing = (-.23).sp)
                    }
                }
                if (row.attachment != null) Box(
                    swipe.combinedClickable(onClick = {}, onLongClick = options,
                        onDoubleClick = { if (!row.retracted) session.react(row, "love") },
                        onLongClickLabel = "Message actions")
                        .testTag("chief.message.${row.id}.media")
                        .semantics { contentDescription = "${if (row.mine) "You" else "Chief"} attachment" },
                ) { ChiefMediaPreview(row.attachment, onClear = null) }
                if (!row.mine) ChiefMacRecordings(session, row.body)
                row.files.forEach { file ->
                    Box(
                        swipe.combinedClickable(onClick = {}, onLongClick = options,
                            onDoubleClick = { if (!row.retracted) session.react(row, "love") },
                            onLongClickLabel = "Message actions")
                            .testTag("chief.message.${row.id}.file")
                            .semantics { contentDescription = "${if (row.mine) "You" else "Chief"} attachment" },
                    ) { ChiefRemoteAttachment(session, file) }
                }
                row.tapback?.let { Text(it, Modifier.padding(top = 3.dp), fontSize = 17.sp) }
                if (showRead) Text("Read", Modifier.padding(top = 5.dp), fontSize = 12.sp, color = colors.onSurfaceVariant)
                if (row.delivery != null) Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(row.delivery, fontSize = 13.sp, color = if (row.retry) colors.error else colors.onSurfaceVariant)
                    if (row.retry) TextButton(onClick = { session.retry(row) }) { Text("Try Again") }
                }
            }
        }
    }
}
