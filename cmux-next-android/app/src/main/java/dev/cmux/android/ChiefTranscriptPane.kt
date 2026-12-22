package dev.cmux.android

import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.awaitHorizontalTouchSlopOrCancellation
import androidx.compose.foundation.gestures.horizontalDrag
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.blur
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.*
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.*
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.*
import kotlinx.coroutines.flow.collectLatest

@Composable
internal fun BoxScope.ChiefTranscriptPane(
    ui: ChiefThreadState, title: String, embedded: Boolean, menu: () -> Unit,
    open: (String) -> Unit, reconnect: () -> Unit, primary: Boolean?,
) {
    val session = ui.session
    val demo = session.demo
    val rows = session.rows
    val indexed = remember(rows) { rows.associateBy { it.id } }
    val live = LocalLive.current
    val roster by live.macs.collectAsState()
    val offlineMac = if (demo) null else roster.firstOrNull { it.id == session.macId && !it.online }
        ?.let { workspaceMacReason(it.name, it.offlineReason) }
    LaunchedEffect(rows, ui.translations, ui.translations.translationSourceTag, ui.translations.translationAvailability) {
        if (ui.selecting) {
            ui.selectedIDs = ui.selectedIDs.intersect(rows.filterNot { it.retracted }.map { it.id }.toSet())
        }
        ui.translations.scheduleAutomaticTranslation()
    }
    val focusManager = LocalFocusManager.current
    val leading: () -> Unit = { focusManager.clearFocus(); menu() }
    ChiefScrollEffects(ui, indexed)
    val reply = ui.reply?.takeIf { it.valid(indexed) }
    // Keep the original list measured at its old anchor. The overlay is the
    // only transcript exposed to accessibility or allowed to receive input.
    val backing = if (reply == null) Modifier else Modifier.blur(10.dp).clearAndSetSemantics {}
    Box(Modifier.matchParentSize().then(backing)) {
        ChiefThreadList(ui, title, embedded, indexed, leading, reply)
    }
    if (reply != null) {
        key(reply.rootID) { ChiefReplyThread(ui, reply, embedded, indexed) }
    } else {
        if (rows.isEmpty()) ChiefThreadPlaceholder(session, offlineMac, open, reconnect)
        if (ui.list.isScrollInProgress) ChiefScrollTrack(ui, embedded, indexed)
        if (!ui.atEnd || session.hasNewer) ChiefCircle("Jump to latest", Icons.Default.KeyboardArrowDown, ui::jumpToEnd,
            Modifier.align(Alignment.BottomEnd).padding(12.dp))
    }
    if (!embedded) ChiefThreadHeader(ui, title, leading, open, primary ?: session.primary, offlineMac)
}

@Composable
private fun ChiefScrollEffects(ui: ChiefThreadState, indexed: Map<String, ChiefBubble>) {
    val session = ui.session
    val demo = session.demo
    val rows = session.rows
    val newest = rows.lastOrNull()
    val list = ui.list
    var previousReplyRoot by remember { mutableStateOf(ui.reply?.rootID) }
    LaunchedEffect(list, session, rows, ui.reply) {
        if (ui.reply != null) return@LaunchedEffect
        snapshotFlow { list.layoutInfo.visibleItemsInfo.mapNotNull { indexed[it.key as? String]?.seq } }.collectLatest { visible ->
            val first = visible.minOrNull()
            val last = visible.maxOrNull()
            session.anchor(if (ui.atEnd && !session.hasNewer) null else last)
            if (!demo && list.isScrollInProgress && !session.busy) {
                val bottom = rows.asReversed().firstNotNullOfOrNull { it.seq }
                val top = rows.firstOrNull()?.seq
                if (session.hasOlder && first != null && top != null && first - top <= 3) session.older()
                else if (session.hasNewer && last != null && bottom != null && last >= bottom - 3) session.newer()
                else if (session.hasOlder && first != null && top != null && first - top <= 20) session.prepareOlder()
            }
        }
    }
    DisposableEffect(session) { onDispose { session.anchor(null) } }
    // An unsend can arrive while a menu or reply is on screen. A removed
    // message must neither expose its old body nor remain a valid target.
    LaunchedEffect(rows) {
        if (ui.retryFor != newest?.id) ui.retryFor = null
        ui.reply?.let { if (!it.valid(indexed)) ui.reply = null }
        ui.actions?.let { ui.actions = indexed[it.id]?.takeUnless { current -> current.retracted } }
    }
    LaunchedEffect(newest?.id, session.typing, session.stream) {
        // The committed copy of an old outgoing row or new typing dots must
        // not yank a reader off a history page. submit() jumps explicitly.
        // Demo retries are an explicit submit too. Their delayed receipt can
        // briefly leave the list one frame short of `atEnd` before typing
        // starts, which otherwise strands the indicator just below the fold.
        val submittedDemoReply = session.demo && (
            session.typing || session.stream.isNotBlank() || newest?.replyTo != null
        )
        if (ui.reply == null && !session.hasNewer && (ui.atEnd || submittedDemoReply)) {
            list.requestScrollToItem(0)
        }
    }
    LaunchedEffect(ui.reply?.rootID) {
        val wasReply = previousReplyRoot != null
        previousReplyRoot = ui.reply?.rootID
        if (wasReply && ui.reply == null) {
            // The thread overlay owns a separate scroll position. Return to
            // the committed transcript at its latest row when it is dismissed.
            list.requestScrollToItem(0)
        }
    }
}

@Composable
private fun ChiefThreadList(
    ui: ChiefThreadState, title: String, embedded: Boolean,
    indexed: Map<String, ChiefBubble>, leading: () -> Unit, covering: ChiefReplyTarget?,
) {
    val session = ui.session
    val rows = session.rows
    val replyCounts = remember(indexed) { chiefReplyCounts(indexed) }
    val newest = rows.lastOrNull()
    val list = ui.list
    val colors = MaterialTheme.colorScheme
    val returnOffset by animateFloatAsState(ui.movement, label = "Send times")
    val offset = if (ui.movement != 0f) ui.movement else returnOffset
    val showMenu by rememberUpdatedState(leading)
    LazyColumn(
        state = list, reverseLayout = true,
        contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = if (embedded) 10.dp else 106.dp, bottom = 10.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp, Alignment.Bottom),
        modifier = Modifier.fillMaxSize().testTag("chief.transcript").pointerInput(embedded, session.primary) {
            awaitEachGesture {
                val down = awaitFirstDown(requireUnconsumed = false)
                var delta = 0f
                val horizontal = awaitHorizontalTouchSlopOrCancellation(down.id) { change, over ->
                    // Bubbles get the first chance at a reply. A rightward
                    // drag in empty space belongs to Teams at the root.
                    val left = change.position.x < down.position.x
                    if (left || !embedded && !session.primary && down.position.x <= 24.dp.toPx()) {
                        delta = over
                        change.consume()
                    }
                } ?: return@awaitEachGesture
                val timestamps = horizontal.position.x < down.position.x
                fun revealTimes() {
                    if (timestamps) ui.movement = (delta / density).coerceIn(-76f, 0f)
                }
                // Slop may be crossed by the only move before a hold or a lift.
                // Reveal on that event, then keep the original direction's owner.
                revealTimes()
                val finished = try {
                    horizontalDrag(horizontal.id) { change ->
                        delta += change.position.x - change.previousPosition.x
                        revealTimes()
                        change.consume()
                    }
                } finally {
                    if (timestamps) ui.movement = 0f
                }
                if (!timestamps && finished && delta >= 72.dp.toPx()) showMenu()
            }
        },
    ) {
        if (session.hasNewer) item {
            TextButton(onClick = { session.newer() }, enabled = !session.busy, modifier = Modifier.fillMaxWidth()) {
                Text(if (session.busy) "Loading…" else "Load newer messages")
            }
        }
        if (session.typing || session.stream.isNotBlank()) item {
            if (session.stream.isNotBlank()) {
                Text(session.stream,
                    Modifier.graphicsLayer { translationX = offset.dp.toPx() }
                        .clip(RoundedCornerShape(18.dp)).background(chiefCapsule).padding(14.dp, 9.dp)
                        .semantics { contentDescription = "$title is typing" },
                    color = colors.onBackground)
            } else {
                ChiefTypingIndicator(title, offset)
            }
        }
        itemsIndexed(rows.asReversed(), key = { _, row -> row.id }) { index, row ->
            val previous = rows.getOrNull(rows.lastIndex - index - 1)
            val quote = chiefInlineQuote(row, previous, indexed)
            val quoteReplies = if (quote == null) 0 else {
                val root = chiefReplyTarget(row.id, indexed)?.rootID
                replyCounts[root] ?: 1
            }
            val quoteMine = row.replyTo?.let { indexed[it]?.mine } ?: false
            val hidden = covering?.contains(row, indexed) == true
            Box(if (hidden) Modifier.drawWithContent {} else Modifier) {
                ChiefTranscriptMessage(ui, row, newest, offset, quote, quoteReplies, quoteMine, covered = covering != null)
            }
        }
        if (session.hasOlder) item {
            TextButton(onClick = session::older, enabled = !session.busy, modifier = Modifier.fillMaxWidth()) {
                Text(if (session.busy) "Loading…" else "Load earlier messages")
            }
        }
    }
}

@Composable
internal fun ChiefTranscriptMessage(
    ui: ChiefThreadState, row: ChiefBubble, latest: ChiefBubble?, offset: Float = 0f,
    quote: String? = null, quoteReplies: Int = 0, quoteMine: Boolean = false,
    covered: Boolean = false, stamp: String? = row.stamp,
) {
    val display = if (stamp == row.stamp) row else row.copy(stamp = stamp)
    val failedRetry = ui.retryTurn?.takeIf {
        row.id == latest?.id && row.failedTurn != null && ui.session.canSend && !ui.selecting
    }?.let { retry ->
        {
            if (ui.session.agreed) {
                if (ui.session.send(retry)) ui.jumpToEnd()
            } else {
                ui.retryFor = row.id
            }
        }
    }
    CompositionLocalProvider(LocalChiefColors provides ui.paint) {
        ChiefMessageRow(
            display, ui.session, quote, ui.accent, ui.zoom, offset,
            showRead = chiefShouldShowRead(row, latest, ui.session.peerRead),
            reply = if (ui.reply == null) ({ ui.answer(row) }) else null,
            failedRetry = failedRetry,
            selecting = ui.selecting,
            selected = row.id in ui.selectedIDs,
            toggleSelection = { ui.toggleSelection(row) },
            options = {
                if (!row.retracted) {
                    ui.actionBounds = null
                    ui.actions = row
                }
            },
            actionAnchor = if (!covered && ui.actions?.id == row.id) { rect -> ui.actionBounds = rect } else null,
            translatedText = ui.translations.translatedText(row),
            translationCaption = ui.translations.translationCaption(row),
            toggleTranslation = { ui.translations.toggleTranslation(row) },
            quoteReplies = quoteReplies,
            quoteMine = quoteMine,
        )
    }
}

@Composable
private fun ChiefTypingIndicator(title: String, offset: Float) {
    val bubble = chiefCapsule
    val transition = rememberInfiniteTransition(label = "Chief typing")
    val elapsed by transition.animateFloat(
        initialValue = 0f,
        targetValue = 1000f,
        animationSpec = infiniteRepeatable(tween(1000, easing = LinearEasing), RepeatMode.Restart),
        label = "Chief typing phase",
    )
    val colors = MaterialTheme.colorScheme
    Canvas(
        Modifier.graphicsLayer { translationX = offset.dp.toPx() }
            .size(width = 58.dp, height = 47.dp)
            .testTag("chief.typing")
            .semantics { contentDescription = "$title is typing" },
    ) {
        val density = size.width / 58.dp.toPx()
        val left = 0f
        val top = 0f
        val width = 57.5f * density
        val height = 35f * density
        drawRoundRect(bubble, androidx.compose.ui.geometry.Offset(left, top),
            androidx.compose.ui.geometry.Size(width, height), androidx.compose.ui.geometry.CornerRadius(18f * density))
        val tail = Path().apply {
            moveTo(7f * density, height - 1f * density)
            cubicTo(4f * density, height + 8f * density, 1f * density, height + 10f * density, -2f * density, height + 11f * density)
            cubicTo(4f * density, height + 11f * density, 9f * density, height + 8f * density, 12f * density, height + 4f * density)
            close()
        }
        drawPath(tail, bubble)
        val centerY = 17.5f * density
        val radius = 4.25f * density
        for (i in 0..2) {
            val phase = ((elapsed - i * 250f + 1000f) % 1000f) / 1000f
            val pulse = if (phase < .5f) phase * 2f else 2f - phase * 2f
            drawCircle(colors.onSurface.copy(alpha = .2f + .25f * pulse), radius,
                androidx.compose.ui.geometry.Offset((20f + i * 12.5f) * density, centerY))
        }
    }
}

@Composable
private fun BoxScope.ChiefThreadPlaceholder(
    session: ChiefSession, offlineMac: WorkspaceMacMessage?, open: (String) -> Unit, reconnect: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    Column(Modifier.align(Alignment.Center).padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        when (session.state) {
            ChiefState.LOADING -> CmuxSpinner(Modifier.size(24.dp), role = "page")
            ChiefState.OFFLINE -> {
                Icon(Icons.Default.Computer, null, Modifier.size(42.dp), tint = colors.onSurfaceVariant)
                Text(offlineMac?.title ?: "Waiting for your Mac…", Modifier.padding(top = 14.dp),
                    fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
                offlineMac?.let { Text(it.text, textAlign = TextAlign.Center, color = colors.onSurfaceVariant) }
                TextButton(onClick = { open("devices") }) { Text("Devices") }
                TextButton(onClick = reconnect) { Text("Try Again") }
            }
            ChiefState.FAILED -> {
                Text("Open Chief on your Mac, then try again.", textAlign = TextAlign.Center)
                TextButton(onClick = reconnect) { Text("Try Again") }
            }
            else -> Text("Start a conversation", color = colors.onSurfaceVariant)
        }
    }
}

@Composable
private fun ChiefScrollTrack(ui: ChiefThreadState, embedded: Boolean, indexed: Map<String, ChiefBubble>) {
    val session = ui.session
    val list = ui.list
    val reached = if (session.demo) ChiefExtent().include(session.rows) else session.extent
    val colors = MaterialTheme.colorScheme
    val thumb = colors.onBackground.copy(alpha = .45f)
    Canvas(Modifier.fillMaxSize()
        .padding(top = if (embedded) 0.dp else 98.dp, end = 3.dp).testTag("chief.scrollTrack")) {
        val visible = list.layoutInfo.visibleItemsInfo.mapNotNull { indexed[it.key as? String]?.seq }
        if (visible.isEmpty()) return@Canvas
        val range = reached.thumb(visible.min(), visible.max())
        val height = ((range.endInclusive - range.start) * size.height).coerceAtLeast(20.dp.toPx())
        val y = (range.start * size.height).coerceAtMost((size.height - height).coerceAtLeast(0f))
        drawRoundRect(thumb, androidx.compose.ui.geometry.Offset(size.width - 3.dp.toPx(), y),
            androidx.compose.ui.geometry.Size(3.dp.toPx(), height), androidx.compose.ui.geometry.CornerRadius(2.dp.toPx()))
    }
}
