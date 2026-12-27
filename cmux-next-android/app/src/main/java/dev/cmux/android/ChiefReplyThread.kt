package dev.cmux.android

import android.os.Build
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

// Match ConversationRunPlan's limit for cyclic or corrupted reply chains.
private const val MAX_REPLY_DEPTH = 64

/** Keep the wire target separate from the loaded root. Neither holds stale
 * message content, and loading older history never changes the open root. */
internal data class ChiefReplyTarget(val id: String, val rootID: String) {
    fun valid(indexed: Map<String, ChiefBubble>): Boolean {
        // An unsend or a history window change can break a nested thread even
        // when both endpoints are still on screen. Stop at the original root.
        var next: String? = id
        repeat(MAX_REPLY_DEPTH) {
            val row = indexed[next] ?: return false
            if (row.retracted) return false
            if (row.id == rootID) return true
            next = row.replyTo
        }
        return false
    }

    fun contains(row: ChiefBubble, indexed: Map<String, ChiefBubble>): Boolean {
        if (row.id == rootID) return true
        var next = row.replyTo
        repeat(MAX_REPLY_DEPTH) {
            val parent = next ?: return false
            if (parent == rootID) return true
            next = indexed[parent]?.replyTo
        }
        return false
    }
}

internal fun chiefReplyTarget(id: String, rows: List<ChiefBubble>): ChiefReplyTarget? {
    val indexed = rows.associateBy { it.id }
    var root = indexed[id]?.takeUnless { it.retracted } ?: return null
    repeat(MAX_REPLY_DEPTH) {
        val parent = indexed[root.replyTo] ?: return ChiefReplyTarget(id, root.id)
        if (parent.retracted) return null
        root = parent
    }
    return ChiefReplyTarget(id, id)
}

/** An inline quote needs the actual original, even when a swipe can open partial history. */
private fun ChiefBubble.quoteRoot(indexed: Map<String, ChiefBubble>): ChiefBubble? {
    var next = replyTo ?: return null
    repeat(MAX_REPLY_DEPTH) {
        val parent = indexed[next] ?: return null
        if (parent.retracted || parent.isNotice) return null
        next = parent.replyTo ?: return parent
    }
    return null
}

internal fun chiefInlineQuote(
    row: ChiefBubble, previous: ChiefBubble?, indexed: Map<String, ChiefBubble>,
): ChiefBubble? {
    val root = row.quoteRoot(indexed) ?: return null
    if (previous?.id == root.id || previous?.quoteRoot(indexed)?.id == root.id) return null
    return root
}

internal fun chiefReplyCounts(indexed: Map<String, ChiefBubble>): Map<String, Int> {
    val counts = mutableMapOf<String, Int>()
    for (row in indexed.values) {
        if (row.isNotice || row.retracted) continue
        val root = row.quoteRoot(indexed) ?: continue
        counts[root.id] = (counts[root.id] ?: 0) + 1
    }
    return counts
}

internal fun chiefReplyHeading(
    row: ChiefBubble, zone: ZoneId = ZoneId.systemDefault(), today: LocalDate = LocalDate.now(zone),
): String? {
    row.stamp?.let { return it }
    if (row.time.isBlank()) return null
    val date = row.createdAtMs?.let { Instant.ofEpochMilli(it).atZone(zone).toLocalDate() }
    val prefix = when (date) {
        null, today -> "Today"
        today.minusDays(1) -> "Yesterday"
        else -> date.format(DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM))
    }
    return "$prefix ${row.time}"
}

@Composable
internal fun BoxScope.ChiefReplyThread(
    ui: ChiefThreadState, target: ChiefReplyTarget, embedded: Boolean, indexed: Map<String, ChiefBubble>,
) {
    // The Teams drawer reserves the leading 20 dp above the whole app. While
    // replying, the transcript owns that margin for outside taps and swipes.
    val enableDrawer = LocalDrawerEnabled.current
    DisposableEffect(enableDrawer) {
        enableDrawer(false)
        onDispose { enableDrawer(true) }
    }
    val rows = ui.session.rows
    val thread = remember(rows, target) { rows.filter { target.contains(it, indexed) } }
    val latest = thread.lastOrNull { it.mine && !it.retracted && it.seq != null }
    val list = rememberLazyListState()
    val last = thread.lastOrNull()
    var previous by remember { mutableStateOf(last?.id) }
    LaunchedEffect(last?.id) {
        if (previous != last?.id && (last?.mine == true ||
                list.firstVisibleItemIndex == 0 && list.firstVisibleItemScrollOffset == 0)) {
            list.requestScrollToItem(0)
        }
        previous = last?.id
    }
    // ConversationVeilBlur.reply. RenderEffect blur is unavailable before
    // Android 12, so use an opaque background there to keep text legible.
    val dark = chiefDarkMode
    val wash = if (dark) Color.Black else Color.White
    val opacity = if (Build.VERSION.SDK_INT < 31) 1f else if (dark) .41f else .58f
    Box(Modifier.matchParentSize().background(wash.copy(alpha = opacity))
        .testTag("chief.replyThread").semantics { paneTitle = "Reply transcript" }
        .pointerInput(target) {
            detectTapGestures { if (!ui.selecting) ui.reply = null }
        }) {
        LazyColumn(
            state = list, reverseLayout = true, modifier = Modifier.fillMaxSize().testTag("chief.transcript"),
            verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.Bottom),
            contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = if (embedded) 56.dp else 106.dp, bottom = 6.dp),
        ) {
            items(thread.asReversed(), key = { it.id }) { row ->
                ChiefTranscriptMessage(ui, row, latest,
                    stamp = if (row.id == target.rootID) chiefReplyHeading(row) else null)
            }
        }
        if (embedded) ChiefCircle("Cancel reply", Icons.Default.Close, { ui.reply = null },
            Modifier.align(Alignment.TopEnd).padding(horizontal = 16.dp, vertical = 6.dp))
    }
}
