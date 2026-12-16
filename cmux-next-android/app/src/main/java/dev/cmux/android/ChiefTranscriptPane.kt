package dev.cmux.android

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.awaitHorizontalTouchSlopOrCancellation
import androidx.compose.foundation.gestures.horizontalDrag
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.*
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.*
import androidx.compose.ui.platform.testTag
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
    val focusManager = LocalFocusManager.current
    val leading: () -> Unit = { focusManager.clearFocus(); menu() }
    ChiefScrollEffects(ui, indexed)
    ChiefThreadList(ui, title, embedded, indexed, leading)
    if (rows.isEmpty()) ChiefThreadPlaceholder(session, offlineMac, open, reconnect)
    if (ui.list.isScrollInProgress) ChiefScrollTrack(ui, embedded, indexed)
    if (!ui.atEnd || session.hasNewer) ChiefCircle("Jump to latest", Icons.Default.KeyboardArrowDown, ui::jumpToEnd,
        Modifier.align(Alignment.BottomEnd).padding(12.dp))
    if (!embedded) ChiefThreadHeader(ui, title, leading, open, primary ?: session.primary, offlineMac)
}

@Composable
private fun ChiefScrollEffects(ui: ChiefThreadState, indexed: Map<String, ChiefBubble>) {
    val session = ui.session
    val demo = session.demo
    val rows = session.rows
    val newest = rows.lastOrNull()
    val list = ui.list
    LaunchedEffect(list, session, rows) {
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
        ui.reply?.let { if (indexed[it.id]?.retracted == true) ui.reply = null }
        ui.actions?.let { ui.actions = indexed[it.id]?.takeUnless { current -> current.retracted } }
    }
    LaunchedEffect(newest?.id, session.typing, session.stream) {
        // The committed copy of an old outgoing row or new typing dots must
        // not yank a reader off a history page. submit() jumps explicitly.
        if (ui.atEnd && !session.hasNewer) list.requestScrollToItem(0)
    }
}

@Composable
private fun ChiefThreadList(
    ui: ChiefThreadState, title: String, embedded: Boolean,
    indexed: Map<String, ChiefBubble>, leading: () -> Unit,
) {
    val session = ui.session
    val rows = session.rows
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
            Text(session.stream.ifEmpty { "•••" },
                Modifier.graphicsLayer { translationX = offset.dp.toPx() }
                    .clip(RoundedCornerShape(18.dp)).background(chiefCapsule).padding(14.dp, 9.dp)
                    .semantics { contentDescription = "$title is typing" },
                color = colors.onBackground)
        }
        items(rows.asReversed(), key = { it.id }) { row ->
            val quote = row.replyTo?.let { id -> indexed[id]?.body ?: "Original message" }
            CompositionLocalProvider(LocalChiefColors provides ui.paint) {
                ChiefMessageRow(
                    row, session, quote, ui.accent, ui.zoom, offset,
                    showRead = row.mine && row == newest && (row.seq ?: Long.MAX_VALUE) <= session.peerRead,
                    reply = { ui.answer(row) }, options = { ui.actions = row },
                )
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
