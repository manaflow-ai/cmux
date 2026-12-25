package dev.cmux.android

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import android.widget.Toast
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import java.text.DateFormat
import java.util.Date
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private fun copyInspectorText(context: Context, text: String) {
    // Leave room for the UTF-16 string and metadata in Android's 1 MiB Binder transaction.
    if (text.length > 400_000) {
        Toast.makeText(context, "Too much to copy. Filter to fewer events.", Toast.LENGTH_LONG).show()
        return
    }
    val manager = context.applicationContext.getSystemService(ClipboardManager::class.java)
    val token = UUID.randomUUID().toString()
    val marker = "dev.cmux.android.inspector"
    val clip = ClipData.newPlainText("Event Inspector", text)
    clip.description.extras = PersistableBundle().apply {
        putBoolean("android.content.extra.IS_SENSITIVE", true)
        putString(marker, token)
    }
    if (manager == null || runCatching { manager.setPrimaryClip(clip) }.isFailure) {
        Toast.makeText(context, "Couldn’t copy the events.", Toast.LENGTH_SHORT).show()
        return
    }
    // Android can restrict clipboard access in the background. Never erase a subsequent copy.
    Handler(Looper.getMainLooper()).postDelayed({
        runCatching {
            if (manager.primaryClipDescription?.extras?.getString(marker) == token) manager.clearPrimaryClip()
        }
    }, 600_000L)
}

private data class InspectorActions(val copy: Boolean, val clear: Boolean)

@Composable
private fun InspectorMore(
    actions: InspectorActions, startOpen: Boolean, copy: () -> Unit, clear: () -> Unit,
) {
    // Only the two enabled states belong to the menu. The export itself is read on tap.
    var held by remember { mutableStateOf(actions.takeIf { startOpen }) }
    val choose = rememberMenuAction<Boolean> { export ->
        held = null
        if (export) copy() else clear()
    }
    Box {
        IconButton(onClick = { held = actions }, modifier = Modifier.testTag("chat.inspector.more")) {
            Icon(Icons.Default.MoreHoriz, "More")
        }
        DropdownMenu(expanded = held != null, onDismissRequest = { held = null }) {
            DropdownMenuItem(
                text = { Text("Copy as JSON Lines") }, leadingIcon = { Icon(Icons.Default.ContentCopy, null) },
                enabled = held?.copy == true, onClick = { choose(true) },
            )
            DropdownMenuItem(
                text = { Text("Clear") }, leadingIcon = { Icon(Icons.Default.DeleteOutline, null) },
                enabled = held?.clear == true, onClick = { choose(false) },
            )
        }
    }
}

@Composable
internal fun AgentEventInspector(
    journal: AgentEventJournal?,
    startWithMore: Boolean = false,
    copyText: ((String) -> Unit)? = null,
    close: () -> Unit,
) = key(journal) {
    var selected by remember { mutableStateOf<AgentInspectorEvent?>(null) }
    val context = LocalContext.current
    val copy = copyText ?: { text: String -> copyInspectorText(context, text) }
    val back: () -> Unit = { if (selected == null) close() else selected = null }
    Dialog(onDismissRequest = back, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize()) {
            Column(Modifier.fillMaxSize().imePadding()) {
                if (journal == null) {
                    InspectorHeading("Event Inspector", back) {}
                    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { Text("No events for this chat") }
                } else {
                    InspectorContent(journal, startWithMore, selected, { selected = it }, back, copy)
                }
            }
        }
    }
}

@Composable
private fun InspectorHeading(title: String, back: () -> Unit, action: @Composable () -> Unit) {
    Row(Modifier.fillMaxWidth().padding(8.dp), verticalAlignment = Alignment.CenterVertically) {
        IconButton(onClick = back, modifier = Modifier.testTag("chat.inspector.back")) {
            Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back")
        }
        Text(title, modifier = Modifier.weight(1f), style = MaterialTheme.typography.titleLarge,
            maxLines = 2, overflow = TextOverflow.Ellipsis)
        action()
    }
}

@Composable
private fun InspectorContent(
    journal: AgentEventJournal,
    startWithMore: Boolean,
    selected: AgentInspectorEvent?,
    select: (AgentInspectorEvent) -> Unit,
    back: () -> Unit,
    copy: (String) -> Unit,
) {
    val scope = rememberCoroutineScope()
    val list = rememberLazyListState()
    var query by remember { mutableStateOf("") }
    var applied by remember { mutableStateOf("") }
    var frame by remember { mutableStateOf(journal.snapshot()) }
    var matches by remember { mutableStateOf(frame.events) }
    var openInitially by remember { mutableStateOf(startWithMore) }
    SideEffect { openInitially = false }
    val threshold = with(LocalDensity.current) { 24.dp.roundToPx() }
    val away by remember(threshold) { derivedStateOf {
        list.firstVisibleItemIndex > 0 || list.firstVisibleItemScrollOffset > threshold
    } }
    val heldAt = remember(away, applied) { if (away) matches.lastOrNull()?.sequence else null }
    val pending = if (heldAt == null) 0 else matches.count { it.sequence > heldAt }
    val filter = query.trim()
    LaunchedEffect(filter) {
        journal.changes.collect {
            // Read once per frame. For an unchanged query only new records need a body search.
            withFrameNanos { }
            val next = journal.snapshot()
            val old = matches
            val through = if (applied == filter) frame.events.lastOrNull()?.sequence else null
            val results = when {
                filter.isEmpty() -> next.events
                through == null || next.events.isEmpty() -> withContext(Dispatchers.Default) { next.matching(filter) }
                else -> withContext(Dispatchers.Default) {
                    old.dropWhile { it.sequence < next.events.first().sequence } +
                        next.events.filter { it.sequence > through && it.matches(filter) }
                }
            }
            if (applied != filter || !away) list.requestScrollToItem(0)
            frame = next
            matches = results
            applied = filter
        }
    }

    if (selected != null) {
        val detail by produceState<Pair<String, Int?>?>(null, selected) {
            value = withContext(Dispatchers.Default) { selected.detail() }
        }
        InspectorHeading(selected.title, back) {
            IconButton(onClick = { detail?.first?.let(copy) }, enabled = detail != null,
                modifier = Modifier.testTag("chat.inspector.copy")) {
                Icon(Icons.Default.ContentCopy, "Copy")
            }
        }
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp)) {
            detail?.second?.let { Text("Cut at 20,000 of $it characters", style = MaterialTheme.typography.labelMedium) }
            SelectionContainer {
                Text(detail?.first.orEmpty(), Modifier.testTag("chat.inspector.json"),
                    style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
            }
        }
        return
    }

    val filtering = filter != applied
    val total = frame.events.size
    InspectorHeading("Event Inspector", back) {
        InspectorMore(
            InspectorActions(matches.isNotEmpty() && !filtering, total > 0), openInitially,
            copy = {
                val current = journal.snapshot()
                scope.launch {
                    val text = withContext(Dispatchers.Default) { current.jsonLines(filter) }
                    if (text.isNotEmpty()) copy(text)
                }
            },
            clear = journal::clear,
        )
    }
    OutlinedTextField(
        value = query, onValueChange = { query = it }, singleLine = true, label = { Text("Filter") },
        leadingIcon = { Icon(Icons.Default.Search, null) },
        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp).testTag("chat.inspector.filter"),
    )
    val count = buildString {
        if (matches.size != total) append("${matches.size} of ")
        append("$total events")
        if (frame.dropped > 0) append(" · ${frame.dropped} older dropped")
        if (filtering) append(" · Filtering…")
    }
    Text(count, Modifier.testTag("chat.inspector.count").padding(horizontal = 16.dp, vertical = 12.dp),
        style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
    val clock = remember { DateFormat.getTimeInstance(DateFormat.MEDIUM) }
    val displayed = matches.asReversed()
    Box(Modifier.fillMaxSize()) {
        if (matches.isEmpty()) {
            Text(if (total == 0) "No events yet" else "No matching events", Modifier.align(Alignment.Center))
        }
        LazyColumn(Modifier.fillMaxSize(), state = list) {
            items(displayed, key = { it.sequence }) { event ->
                Column(Modifier.fillMaxWidth().testTag("chat.inspector.row").clickable { select(event) }
                    .padding(horizontal = 16.dp, vertical = 12.dp)) {
                    Text(event.title, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodyMedium,
                        maxLines = 2, overflow = TextOverflow.Ellipsis)
                    Text("${event.direction} · ${event.kind} · ${clock.format(Date(event.at))}",
                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                HorizontalDivider()
            }
        }
        if (pending > 0) {
            Button(onClick = { list.requestScrollToItem(0) },
                modifier = Modifier.align(Alignment.TopCenter).testTag("chat.inspector.newEvents")) {
                Text(if (pending == 1) "1 new event" else "$pending new events")
            }
        }
    }
}
