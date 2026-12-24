package dev.cmux.android

import android.text.format.DateUtils
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch

/** One Mac-scoped directory for the root menu, incoming links and New Message.
 * The old grid remains available to the dedicated gallery scenes. */
internal class ChiefDirectory(val inbox: ChiefHomeStore, val retry: () -> Unit)
internal val LocalChiefDirectory = staticCompositionLocalOf<ChiefDirectory?> { null }

@Composable
internal fun rememberChiefDirectory(start: String, mac: String?): ChiefDirectory {
    val demo = LocalDemo.current
    val live = LocalLive.current
    val identity = LocalIdentity.current
    val prefs = LocalPrefs.current
    val source = workspaceSource()
    val status by live.status.collectAsState()
    val connected = mac != null && status[mac] == LiveStatus.CONNECTED
    val name = source.macs.firstOrNull { it.id == mac }?.name
    var reload by remember { mutableIntStateOf(0) }
    val window = remember { HomeWindow() }
    val directory = remember(start, live, identity, prefs, name, connected, reload) {
        val scene = if (demo && reload > 0) "chief-home" else start
        val inbox = ChiefHomeStore(live, mac, name, prefs, demo, scene, window, identity, source.team)
        ChiefDirectory(inbox) { reload++ }
    }
    LaunchedEffect(directory) {
        // Seed only a pristine, explicit New Message demo. Production, stress
        // fixtures and user-edited demo workspaces retain their own tabs.
        if (demo && start.startsWith("chief-compose") && source.rows === WorkspaceDemo.items) {
            source.rows = newMessageSampleWorkspaces()
        }
        directory.inbox.listen()
    }
    return directory
}

@Composable
internal fun ChiefHomeRoute(
    start: String,
    menu: () -> Unit,
    select: (id: String, title: String, draft: String) -> Unit,
    onBack: () -> Unit,
    open: (String) -> Unit,
    promoted: (id: String, title: String) -> Unit,
    initialDraft: String = "",
) {
    val demo = LocalDemo.current
    val live = LocalLive.current
    val directory = requireNotNull(LocalChiefDirectory.current)
    val inbox = directory.inbox
    val activeId = LocalChiefInbox.current?.session?.conversationId
    val focused by live.macId.collectAsState()
    val mac = if (demo) null else focused
    val source = workspaceSource()
    val workspaces = remember(source.rows, demo, mac) {
        if (demo) source.rows else source.rows.filter { it.macId == mac }
    }
    val palette = MaterialTheme.colorScheme
    key(start) {
        val scope = rememberCoroutineScope()
        val directCompose = start.startsWith("chief-compose")
        var composing by rememberSaveable { mutableStateOf(directCompose) }
        var searching by rememberSaveable { mutableStateOf(start == "chief-home-search") }
        var query by remember { mutableStateOf(if (demo && searching) "Build" else "") }
        var unread by rememberSaveable { mutableStateOf(start == "chief-home-unread") }
        var sentTo by remember { mutableStateOf<HomeRecipient?>(null) }
        var generation by remember { mutableIntStateOf(0) }
        fun conversations() {
            promoted("", "Chief")
            sentTo = null
            composing = false
            if (directCompose) onBack()
        }
        val close: () -> Unit = {
            when {
                sentTo?.main == false -> conversations()
                sentTo != null -> onBack()
                composing && !directCompose -> composing = false
                searching -> { query = ""; searching = false }
                else -> onBack()
            }
        }
        val choose: (String, String, String) -> Unit = { id, title, draft ->
            if (demo || live.macId.value == mac) {
                if (id.startsWith("agent:")) {
                    source.keepChiefDraft(id.removePrefix("agent:"), draft, mac)
                }
                val main = inbox.rows.any { it.id == id && it.isPrimary(activeId) }
                select(if (main) "" else id, title, draft)
            }
        }
        BackHandler(onBack = close)
        Column(Modifier.fillMaxSize().background(palette.background).statusBarsPadding()) {
            if (composing) {
                val recipients = remember(inbox.rows, workspaces, activeId, inbox.loading, inbox.notice) {
                    val rows = if (activeId != null && inbox.rows.isEmpty() && (inbox.loading || inbox.notice != null)) {
                        // The root stays addressable while the Mac's directory is pending.
                        listOf(HomeConversation(activeId, "Chief", chief = true, main = true))
                    } else inbox.rows
                    val now = System.currentTimeMillis()
                    homeRecipients(rows, workspaces, activeId) { activity ->
                        DateUtils.getRelativeTimeSpanString(minOf(activity.toEpochMilli(), now), now,
                            DateUtils.SECOND_IN_MILLIS).toString()
                    }
                }
                key(generation) {
                    ChiefHomeCompose(
                        start, recipients, inbox.loading, inbox.notice,
                        retry = directory.retry, onBack = close, choose = choose,
                        sentTo = sentTo,
                        promote = { target ->
                            if (target.main) {
                                // The primary outbox belongs to the root, which already holds the sent row.
                                select("", target.name, "")
                            } else {
                                sentTo = target
                                promoted(target.id, target.name)
                            }
                        },
                        menu = if (sentTo?.main == false) ::conversations else menu,
                        initialDraft = initialDraft,
                        open = { destination ->
                            when (destination) {
                                "chief-compose" -> {
                                    sentTo = null
                                    generation++
                                }
                                "chief-home" -> conversations()
                                else -> open(destination)
                            }
                        },
                    )
                }
            } else {
                Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                    IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back to Chief") }
                    IconButton(onClick = menu) { Icon(Icons.Filled.Menu, "Open teams") }
                    Text(stringResource(R.string.ios_chief_mobile_chief_tab_conversations), Modifier.weight(1f), fontWeight = FontWeight.SemiBold,
                        textAlign = TextAlign.Center, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    IconToggleButton(checked = unread, onCheckedChange = { unread = it }) {
                        Icon(Icons.Filled.FilterList, "Unread only", tint = if (unread) palette.primary else palette.onBackground)
                    }
                    IconButton(onClick = { composing = true }) {
                        Icon(Icons.Filled.Edit, "New Message")
                    }
                }
                if (searching) {
                    Row(
                        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp)
                            .background(palette.surface, CircleShape).padding(start = 12.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Icon(Icons.Filled.Search, null, tint = palette.onSurfaceVariant)
                        BasicTextField(
                            query, { query = it }, Modifier.weight(1f).padding(horizontal = 8.dp), singleLine = true,
                            textStyle = MaterialTheme.typography.bodyLarge.copy(color = palette.onSurface),
                            cursorBrush = SolidColor(palette.primary),
                            decorationBox = { inner ->
                                if (query.isEmpty()) Text("Search", color = palette.onSurfaceVariant)
                                inner()
                            },
                        )
                        IconButton(onClick = { if (query.isEmpty()) searching = false else query = "" }) {
                            Icon(Icons.Filled.Close, if (query.isEmpty()) "Close search" else "Clear search")
                        }
                    }
                } else {
                    TextButton(onClick = { searching = true }, modifier = Modifier.padding(horizontal = 8.dp)) {
                        Icon(Icons.Filled.Search, null, Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("Search")
                    }
                }
                ChiefHomeStatus(inbox.loading || inbox.saving, inbox.notice, directory.retry)
                val visible = inbox.visibleRows
                val hiddenCount = inbox.rows.size - visible.size
                val sections = remember(query, unread, visible) { homeSections(visible, query, unread) }
                Box(Modifier.weight(1f).fillMaxWidth()) {
                    if (sections.pinned.isNotEmpty() || sections.rows.isNotEmpty()) {
                        ChiefHomeList(sections.pinned, sections.rows,
                            revealSearch = { searching = true },
                            choose = { choose(it.id, it.title, "") },
                            togglePin = { row -> scope.launch { inbox.pin(row) } },
                            toggleRead = { row -> scope.launch { inbox.toggleRead(row) } },
                            hide = { row -> scope.launch { inbox.setHidden(row) } },
                        )
                    } else if (!inbox.loading && inbox.notice == null) {
                        Column(Modifier.align(Alignment.Center).padding(20.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                            Icon(Icons.Filled.Forum, null, Modifier.size(44.dp), tint = palette.onSurfaceVariant)
                            Spacer(Modifier.height(10.dp))
                            Text(when {
                                query.isNotBlank() -> "No results"
                                unread -> "No unread conversations"
                                else -> "No conversations"
                            }, fontWeight = FontWeight.SemiBold, fontSize = 19.sp)
                            TextButton(onClick = { composing = true }) { Text("New Message") }
                        }
                    }
                }
                if (hiddenCount > 0) {
                    TextButton(
                        modifier = Modifier.fillMaxWidth(),
                        enabled = !inbox.saving,
                        onClick = { scope.launch { inbox.setHidden(null) } },
                    ) {
                        Text(if (hiddenCount == 1) "Show 1 Hidden Conversation"
                            else "Show $hiddenCount Hidden Conversations")
                    }
                }
            }
        }
    }
}

@Composable
internal fun ChiefHomeStatus(loading: Boolean, notice: String?, retry: () -> Unit) {
    if (loading) LinearProgressIndicator(Modifier.fillMaxWidth())
    if (notice != null) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(notice, Modifier.weight(1f), color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 14.sp)
            TextButton(onClick = retry) { Text("Try Again") }
        }
    }
}

/** A one-shot handoff within the active team's workspace scope. Keep typed
 * text out of routes, persisted preferences and external intents. */
internal fun WorkspaceSource.keepChiefDraft(tabId: String, text: String, mac: String?) {
    chiefDraft = if (text.isNotBlank()) "${mac.orEmpty()}\u0000$tabId" to text else null
}

internal fun WorkspaceSource.takeChiefDraft(tabId: String): String? {
    val pending = chiefDraft ?: return null
    if (pending.first != "${preferredMac.orEmpty()}\u0000$tabId") return null
    chiefDraft = null
    return pending.second
}
