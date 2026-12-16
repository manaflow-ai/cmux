package dev.cmux.android

import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.tween
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch

@Composable
internal fun AgentRoute(start: String, tabId: String, open: (String) -> Unit, standalone: Boolean = false) {
    val demo = LocalDemo.current
    val activeMac by LocalLive.current.macId.collectAsState()
    val workspaceMac = LocalWorkspaceMac.current
    val mac = if (demo) null else activeMac?.takeIf { workspaceMac == null || workspaceMac == it }
    var selected by rememberSaveable(tabId, mac) { mutableStateOf(tabId) }
    var scene by rememberSaveable(start, mac, tabId) {
        mutableStateOf(if (tabId.startsWith("new-")) "agent-new" else start)
    }
    var directory by rememberSaveable(start, mac) { mutableStateOf(start.startsWith("agent-list")) }
    val sessions = rememberSaveableStateHolder()
    val forks = remember { mutableStateMapOf<String, Pair<List<AgentRow>, AgentConfig>>() }
    if (directory) {
        BackHandler { directory = false }
        AgentDirectory(
            start = start,
            back = { directory = false },
            select = {
                selected = it
                scene = if (demo && it.startsWith("agent")) it else "agent"
                directory = false
            },
            create = {
                selected = "new-${java.util.UUID.randomUUID()}"
                scene = "agent-new"
                directory = false
            },
            openNewWorkspace = { open("workspace-new:$it") },
        )
        return
    }
    BackHandler(enabled = standalone) { open("workspaces") }
    val sessionKey = "$demo/$mac/$selected/$scene"
    key(sessionKey) {
        sessions.SaveableStateProvider(sessionKey) {
            AgentConversation(
                scene, selected, mac, open, chats = { directory = true }, standalone = standalone,
                newTab = selected == tabId && tabId.startsWith("new-"),
                seed = forks[selected],
                forkDemo = { rows, config ->
                    val id = "fork-${java.util.UUID.randomUUID()}"
                    forks[id] = rows.map { row ->
                        if (row.kind in setOf(AgentRowKind.PERMISSION, AgentRowKind.QUESTION) && row.resolved == null) {
                            row.copy(resolved = "Closed")
                        } else row
                    } to config
                    selected = id
                    scene = "agent-fork"
                },
            )
        }
    }
}

@Composable
private fun AgentConversation(
    start: String, tabId: String, mac: String?, open: (String) -> Unit, chats: () -> Unit, newTab: Boolean, standalone: Boolean,
    seed: Pair<List<AgentRow>, AgentConfig>?,
    forkDemo: (List<AgentRow>, AgentConfig) -> Unit,
) {
    val demo = LocalDemo.current
    val palette = MaterialTheme.colorScheme
    val scope = rememberCoroutineScope()
    val sample = remember { if (demo) AgentDemoSession(start, scope, seed?.first) else null }
    val list = rememberLazyListState()
    val context = LocalContext.current
    val clipboard = LocalClipboardManager.current
    val focus = LocalFocusManager.current
    val prefs = LocalPrefs.current
    val live = LocalLive.current
    val identity = LocalIdentity.current
    val workspace = LocalAgentWorkspace.current
    val tab = LocalWorkspaceTab.current
    val pane = tab?.pane?.toLongOrNull()
    val newChat = LocalOpenAgentTab.current
    val unboundSurface = if (newTab && tab?.agentSession == null) tab?.surface?.toIntOrNull() else null
    var restored by rememberSaveable(mac, workspace) {
        mutableStateOf(tabId.takeUnless { start == "agent-new" || it.startsWith("new-") })
    }
    val remote = remember(live, identity, mac, workspace) {
        if (mac == null || demo) null else AgentSession(
            live, identity, mac, workspace, scope, restored, unboundSurface, pane,
        )
    }
    LaunchedEffect(remote, remote?.sessionId, remote?.retry) {
        if (remote != null) {
            restored = remote.sessionId
            remote.follow()
        }
    }
    LaunchedEffect(remote, remote?.sessionId) {
        if (remote != null) remote.keepRecent()
    }
    val onBound = LocalAgentTabBound.current
    var bound by rememberSaveable { mutableStateOf(false) }
    val delivered = remote?.online == true && remote.rows.any { it.kind == AgentRowKind.PROMPT }
    LaunchedEffect(newTab, delivered, onBound) {
        val id = remote?.sessionId
        if (newTab && !bound && delivered && id != null && onBound != null) {
            bound = true
            onBound(id)
        }
    }
    val busy = sample?.busy ?: (remote?.busy == true)
    val rows = sample?.rows ?: remote?.transcript.orEmpty()
    val loading = sample?.loading ?: (remote?.loading == true)
    val offline = sample?.offline ?: (remote?.online != true && !loading)
    val title = if (demo && rows.isNotEmpty() && start != "agent-new") "Refactor transport layer"
        else remote?.title.orEmpty()
    var draft by rememberSaveable { mutableStateOf("") }
    val source = workspaceSource()
    LaunchedEffect(source, tabId, mac) {
        if (demo || mac != null) source.takeChiefDraft(tabId)?.let {
            draft = if (draft.isBlank()) it else "$draft\n$it"
        }
    }
    var attachments by remember { mutableStateOf<List<Uri>>(emptyList()) }
    val uploads = rememberFeedArtifactUploads(attachments, macId = mac)
    var preview by remember { mutableStateOf<List<Uri>>(emptyList()) }
    val artifacts = rememberFeedArtifactBrowser(open)
    val initialConfig = if (newTab) LocalNewAgentSettings.current else seed?.second
    var config by remember {
        mutableStateOf(
            initialConfig ?: if (demo) AgentConfig(
                prefs.getString("agent.harness", "").orEmpty(),
                prefs.getString("agent.model", "").orEmpty(),
                prefs.getString("agent.effort", "").orEmpty(),
                prefs.getString("agent.mode", "").orEmpty(),
            ) else AgentConfig(),
        )
    }
    LaunchedEffect(remote?.settings) { remote?.settings?.let { config = it } }
    var showConfig by rememberSaveable { mutableStateOf(demo && start == "agent-picker") }
    var find by rememberSaveable { mutableStateOf(demo && start == "agent-find") }
    var query by rememberSaveable { mutableStateOf("") }
    var voice by remember { mutableStateOf(demo && start == "agent-voice") }
    var speaking by remember { mutableStateOf<String?>(null) }
    var selected by remember { mutableStateOf<AgentRow?>(null) }
    var showMenu by rememberSaveable { mutableStateOf(false) }
    var detail by remember { mutableStateOf<Pair<String, String>?>(null) }
    var childPath by remember { mutableStateOf(emptyList<String>()) }
    var reply by remember { mutableStateOf<AgentRow?>(null) }
    var bookmarks by remember { mutableStateOf(emptySet<String>()) }
    var review by remember { mutableStateOf<AgentRow?>(null) }
    fun bookmarked(row: AgentRow) = when {
        demo -> row.id in bookmarks
        row.kind == AgentRowKind.RESPONSE -> remote?.controls?.pinned(row.turnId) == true
        else -> remote?.controls?.bookmarked(row.promptId) == true
    }
    fun mark(row: AgentRow, selected: Boolean) {
        if (demo) bookmarks = if (selected) bookmarks + row.id else bookmarks - row.id
        else if (row.kind == AgentRowKind.RESPONSE) remote?.controls?.pin(row.turnId, selected)
        else remote?.controls?.mark(row.promptId, selected)
    }
    var error by remember { mutableStateOf<String?>(null) }
    var fontZoom by rememberSaveable { mutableFloatStateOf(1f) }
    val canZoomOut = LocalTabCanZoomOut.current
    SideEffect { canZoomOut?.value = fontZoom > 1f }
    var shown by rememberSaveable { mutableIntStateOf(if (demo && start == "agent-long") 40 else Int.MAX_VALUE) }
    val visible = remember(rows, shown) { rows.takeLast(shown) }
    AgentReadingEffect(remote, list, showMenu || showConfig || preview.isNotEmpty() ||
        review != null || detail != null || find || childPath.isNotEmpty())
    val presentation = agentPacedRows(visible, busy && !find)
    val byId = remember(rows) { rows.associateBy { it.id } }
    val opacity = remember { Animatable(1f) }
    var jumping by remember { mutableStateOf(false) }
    var deciding by remember { mutableStateOf(false) }
    val pagesAhead = !BuildConfig.DEBUG || prefs.getString("devswitch.chat.pagesAhead", "on") == "on"
    val jumpStyle = if (BuildConfig.DEBUG) prefs.getString("devswitch.chat.jumpTop", "pages") else "pages"
    val shift = remember { Animatable(0f) }
    LaunchedEffect(remote, remote?.hasEarlier, busy, rows.firstOrNull()?.id, pagesAhead) {
        if (pagesAhead && !busy && remote?.hasEarlier == true) remote.earlier(prefetch = true)
    }
    // As on iOS, jump only to the top of pages already traversed. Never start a network read
    // here, and never insert rows above the resting reader until they ask for another page.
    LaunchedEffect(jumping) {
        if (!jumping) {
            opacity.snapTo(1f)
            shift.snapTo(0f)
            return@LaunchedEffect
        }
        try {
            withFrameNanos { }
            val top = agentSeekIndex(visible.size, 0f)
            val reduced = !android.animation.ValueAnimator.areAnimatorsEnabled()
            when {
                reduced -> list.scrollToItem(top)
                jumpStyle == "pages" -> list.animateScrollToItem(top)
                else -> {
                    val height = list.layoutInfo.viewportSize.height.toFloat()
                    when (jumpStyle) {
                        "swap" -> shift.animateTo(height, tween(110))
                        "fade" -> opacity.animateTo(0f, tween(100))
                    }
                    list.scrollToItem(top)
                    shift.snapTo(-height * when (jumpStyle) {
                        "swap" -> 1f
                        "fade" -> 1f / 3f
                        else -> .2f
                    })
                    launch { opacity.animateTo(1f, tween(140)) }
                    shift.animateTo(0f, tween(180))
                }
            }
        } finally {
            jumping = false
        }
    }

    fun demoResolve(row: AgentRow, summary: String, approved: Boolean = false) {
        if (sample == null || deciding) return
        if (BuildConfig.DEBUG && prefs.getBoolean("developer.slowApproval", false)) {
            deciding = true
            scope.launch {
                kotlinx.coroutines.delay(2_000L)
                sample.resolve(row, summary, approved)
                deciding = false
            }
        } else sample.resolve(row, summary, approved)
    }

    LaunchedEffect(sample) {
        if (sample != null && tabId in prefs.getStringSet("demo.agentChats.stopped", emptySet()).orEmpty()) {
            if (sample.busy) sample.stop()
        } else sample?.begin()
    }
    val tail = rows.lastOrNull()
    // A send changes the reversed transcript and must scroll after the new keyed
    // rows have been measured. A synchronous request from the click callback can
    // be consumed by the old layout and leave the permission offscreen.
    var scrollRequest by remember { mutableIntStateOf(0) }
    LaunchedEffect(scrollRequest) {
        if (scrollRequest > 0) {
            // BoxWithConstraints may launch this effect while a parent is measuring.
            // Force a new measure only on the next frame, once per explicit request.
            withFrameNanos { }
            list.scrollToItem(0)
        }
    }
    var wasBusy by remember { mutableStateOf(false) }
    LaunchedEffect(tail?.id, tail?.duration, voice, busy) {
        if (voice && wasBusy && !busy && tail?.kind == AgentRowKind.RESPONSE && tail.text.isNotBlank()) {
            speaking = tail.text
        }
        wasBusy = busy
    }

    fun scroll() {
        scrollRequest++
    }

    fun closeFind() {
        find = false
        query = ""
        focus.clearFocus()
    }
    BackHandler(enabled = find) { closeFind() }

    fun send() {
        if (draft.isBlank() && attachments.isEmpty()) return
        if (uploads.blocksSend) {
            error = "Finish preparing your attachments before sending."
            return
        }
        if (offline || loading) {
            error = "Connect to your Mac to send this message."
            return
        }
        if (sample == null) {
            val sending = draft
            val files = attachments
            if (files.size != uploads.paths.size) {
                error = "An attachment is unavailable. Remove it or retry."
                return
            }
            val body = reply?.let { "> " + it.text.replace("\n", "\n> ") + "\n\n" + sending } ?: sending
            val decline = reply?.takeIf { it.kind == AgentRowKind.PERMISSION && it.resolved == null }
            remote?.send(body, uploads.paths, prefs.getString("followUp", "queue") == "steer", config, decline) {
                if (draft == sending) draft = ""
                if (attachments == files) attachments = emptyList()
                reply = null
                error = null
                scroll()
            }
            return
        }
        val pending = sample.pending
        if (pending?.kind == AgentRowKind.PERMISSION && pending.id == reply?.id) {
            sample.resolve(pending, "Denied")
        }
        sample.send(
            AgentDraft(draft, attachments, reply?.id),
            steer = prefs.getString("followUp", "queue") == "steer",
        )
        draft = ""
        attachments = emptyList()
        reply = null
        error = null
        scroll()
    }

    fun promptFor(row: AgentRow): AgentRow? = rows.take(rows.indexOf(row) + 1)
        .lastOrNull { it.kind == AgentRowKind.PROMPT }

    fun act(row: AgentRow, action: AgentAction) {
        when (action) {
            AgentAction.MORE -> { selected = row; showMenu = true }
            AgentAction.COPY -> clipboard.setText(AnnotatedString(row.text))
            AgentAction.SHARE -> runCatching { context.startActivity(agentShare(row.text)) }
                .onFailure { error = "Unable to open sharing." }
            AgentAction.REPLY -> reply = row
            AgentAction.RETRY -> if (remote?.resend(row) != true) promptFor(row)?.let { draft = it.text }
            AgentAction.REVIEW -> if (demo && row.text == "transport-report.html") open("diff-report") else review = row
            AgentAction.VIEW -> if (row.kind == AgentRowKind.SUBAGENT) childPath = childPath + row.id
                else if (row.outputCut != null && remote != null) {
                    detail = "Full output" to "Loading the full output…"
                    remote.loadFullOutput(row) { full ->
                        detail = "Full output" to (full?.detail?.ifBlank { "No output" }
                            ?: "Couldn’t load the full output. Dismiss and open Full output to retry.")
                    }
                } else detail = "Full output" to row.detail
            AgentAction.THREAD -> detail = "Thread" to listOfNotNull(
                row.replyingTo?.let { byId[it]?.text }, row.text,
            ).joinToString("\n\n")
            AgentAction.ATTACHMENT -> {
                val picked = sample?.localFiles?.get(row.id)
                if (!picked.isNullOrEmpty()) preview = picked
                else artifacts((row.attachmentPaths + row.text).joinToString("\n"), remote?.cwd)
            }
            AgentAction.APPROVE -> if (sample == null) remote?.respond(row, true)
                else demoResolve(row, "Allowed once", approved = true)
            AgentAction.DENY -> if (sample == null) remote?.respond(row, false) else demoResolve(row, "Denied")
        }
    }

    remote?.trust?.let { ask ->
        val action = if (ask.home) "Start in home folder" else "Trust folder"
        AlertDialog(
            onDismissRequest = { remote.trustFolder(ask, false, ::send) },
            title = { Text("$action?") },
            text = {
                Text("The agent will be able to read and change files here.\n\n${ask.path}")
            },
            confirmButton = {
                TextButton(onClick = { remote.trustFolder(ask, true, ::send) }) { Text(action) }
            },
            dismissButton = {
                TextButton(onClick = { remote.trustFolder(ask, false, ::send) }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) }
            },
        )
    }

    fun showInfo() {
        detail = "Session info" to listOf(
            title.ifBlank { "New session" }, config.harness, config.model, config.effort,
            remote?.contextUsage.orEmpty(),
            "${rows.count { it.kind == AgentRowKind.PROMPT }} prompts",
            "${rows.count { it.kind == AgentRowKind.TOOL }} tools",
            "${remote?.controls?.bookmarkCount ?: bookmarks.size} bookmarks",
        ).filter { it.isNotBlank() }.joinToString("\n")
    }
    fun findInChat() {
        shown = maxOf(rows.size, shown)
        find = true
    }
    val changes = rows.lastOrNull { it.kind == AgentRowKind.EDIT }
    WorkspacePageActions(
        "Agent Edits" to {
            if (changes != null) act(changes, AgentAction.REVIEW)
            else detail = "Agent Edits" to "No changes yet"
        },
        "Session Info" to ::showInfo,
        "Copy…" to { clipboard.setText(AnnotatedString(rows.joinToString("\n\n") { it.text })) },
        "Find in Chat…" to ::findInChat,
        "Jump to Top" to { jumping = true },
    )
    var choosingFork by remember { mutableStateOf(false) }
    val host = if (tab == null || demo) null else source.rows.singleOrNull { it.id == workspace && it.macId == mac }
    val forkTab = host?.tabs?.singleOrNull {
        it.id == tab?.id && it.agentSession != null && it.agentSession == remote?.sessionId
    }
    if (choosingFork && host != null && forkTab != null && remote != null) {
        AlertDialog(
            onDismissRequest = { choosingFork = false },
            title = { Text("Fork Conversation") },
            text = {
                LazyColumn {
                    items(listOf("right" to "To the Right", "left" to "To the Left", "up" to "Above",
                        "down" to "Below", "column" to "In a New Column", "tab" to "In a New Tab",
                        "workspace" to "In a New Workspace")) { (destination, label) ->
                        TextButton(onClick = {
                            choosingFork = false
                            remote.fork(host, forkTab, destination, open)
                        }, modifier = Modifier.fillMaxWidth()) { Text(label) }
                    }
                }
            },
            confirmButton = {},
            dismissButton = { TextButton({ choosingFork = false }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
        )
    }
    if (showConfig) {
        AgentPicker(
            config = if (newChat == null && rows.isNotEmpty() && demo && config.harness.isBlank()) config.copy(harness = "claude") else config,
            canSwitchAgent = newChat != null || (rows.isEmpty() && (demo || remote?.sessionId == null)),
            commit = { choice ->
                val current = config.harness.ifBlank { if (demo) "claude" else "" }
                val switchAgent = rows.isNotEmpty() && current.isNotBlank() && current != choice.harness
                if (switchAgent && newChat != null) newChat(choice)
                else if (!demo) remote?.configure(choice) { config = choice }
                if (demo && !switchAgent) {
                    config = choice
                    prefs.edit().putString("agent.harness", choice.harness)
                        .putString("agent.model", choice.model)
                        .putString("agent.effort", choice.effort)
                        .putString("agent.mode", choice.mode).apply()
                }
                showConfig = false
            },
            dismiss = { showConfig = false },
            // A pushed standalone chat has no workspace tab action that can host a fork.
            fork = if (rows.isEmpty() || newChat == null || (!demo && forkTab == null)) null else { choice ->
                showConfig = false
                if (demo) forkDemo(rows, choice)
                else choosingFork = true
            },
        )
    }
    if (showMenu) {
        val current = selected
        AgentMenu(
            current, current != null && bookmarked(current), current?.let { promptFor(it) } != null,
            canMark = demo || (current?.kind == AgentRowKind.RESPONSE && remote?.controls?.canPin(current.turnId) == true)
                || remote?.controls?.canBookmark(current?.promptId) == true,
            terminal = { TerminalChatReveal(remote) { next -> showMenu = false; open(next) } },
            dismiss = { showMenu = false },
        ) { action ->
            showMenu = false
            when (action) {
                "Copy" -> current?.let { act(it, AgentAction.COPY) }
                "Share" -> current?.let { act(it, AgentAction.SHARE) }
                "Select text" -> current?.let { detail = "Select text" to it.text }
                "Retry" -> current?.let { act(it, AgentAction.RETRY) }
                "Edit and resend" -> current?.let { draft = it.text }
                "Read aloud" -> speaking = current?.text
                "Reply" -> reply = current
                "Bookmark", "Pin reply" -> current?.let { mark(it, true) }
                "Remove bookmark", "Unpin reply" -> current?.let { mark(it, false) }
                "Find in chat" -> findInChat()
                "Agent chats" -> chats()
                "Model and effort" -> showConfig = true
                "Jump to bottom" -> scroll()
                "Jump to top" -> jumping = true
                "Session info" -> showInfo()
                "Copy transcript" -> clipboard.setText(AnnotatedString(rows.joinToString("\n\n") { it.text }))
                "Checkpoints" -> detail = "Checkpoints" to if (demo) {
                    rows.filter { it.kind == AgentRowKind.EDIT }.joinToString("\n") { it.text }.ifEmpty { "No checkpoints yet" }
                } else "Open Changes in cmux on your Mac to restore a checkpoint."
            }
        }
    }
        detail?.let { (heading, body) -> AgentDetail(heading, body) {
            detail = null
            remote?.cancelFullOutput()
        } }
    if (preview.isNotEmpty()) {
        FeedArtifactPreview(preview, 0) { preview = emptyList() }
        return
    }
    review?.let { row ->
        BackHandler { review = null }
        val changes = remember(row) { listOf(FeedDiffFile.snippet(row.text, row.detail)) }
        FeedDiff("diff", back = { review = null }, changes = changes)
        return
    }

    if (childPath.isNotEmpty()) {
        val first = byId[childPath.first()]
        val child = childPath.drop(1).fold(first) { parent, id ->
            parent?.childRows?.firstOrNull { it.id == id }
        }
        if (child != null) {
            fun leaveChild() { childPath = childPath.dropLast(1) }
            BackHandler { leaveChild() }
            Column(Modifier.fillMaxSize().background(palette.background)) {
                Row(Modifier.fillMaxWidth().padding(end = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                    IconButton(onClick = ::leaveChild) { Icon(Icons.Outlined.ArrowBack, "Back to parent chat") }
                    Text(child.text, Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                    child.resolved?.let { Text(it, style = MaterialTheme.typography.labelMedium) }
                }
                key(child.id) {
                    LazyColumn(Modifier.weight(1f), contentPadding = PaddingValues(18.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        if (child.detail.isNotBlank()) item { Text(child.detail) }
                        items(child.childRows, key = { it.id }) { nested ->
                            AgentMessage(nested, "", false, null, act = { action ->
                                when (action) {
                                    AgentAction.MORE -> detail = "Select text" to nested.text
                                    AgentAction.VIEW, AgentAction.COPY, AgentAction.SHARE,
                                    AgentAction.REVIEW, AgentAction.ATTACHMENT -> act(nested, action)
                                    else -> Unit
                                }
                            }, answer = {}, open = open, preview = { artifacts(it, remote?.cwd) })
                        }
                    }
                }
            }
            return
        } else LaunchedEffect(childPath) { childPath = emptyList() }
    }

    Column(Modifier.fillMaxSize().background(palette.background)) {
        if (standalone) {
            var menu by remember { mutableStateOf(false) }
            Row(Modifier.fillMaxWidth().padding(horizontal = 6.dp)
                .testTag("agent.standalone.header"), verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = { open("workspaces") }) { Icon(Icons.Outlined.ArrowBack, "Back to Workspaces") }
                TextButton(onClick = { selected = null; showMenu = true }, modifier = Modifier.weight(1f)) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        Text(title.ifBlank { "New chat" }, style = MaterialTheme.typography.titleMedium,
                            color = palette.onSurface, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                            val waiting = rows.any { it.resolved == null && it.kind in setOf(AgentRowKind.QUESTION, AgentRowKind.PERMISSION) }
                            val dot = when {
                                offline -> palette.outline
                                busy || waiting -> androidx.compose.ui.graphics.Color(0xffe99a25)
                                else -> androidx.compose.ui.graphics.Color(0xff36ad62)
                            }
                            Box(Modifier.size(6.dp).background(dot, CircleShape))
                            val agent = when (config.harness) {
                                "", "claude" -> "Claude Code"
                                "codex" -> "Codex"
                                else -> config.harness
                            }
                            Text(listOfNotNull(agent, host?.name ?: if (demo) "cmux" else null).joinToString(" · "),
                                color = palette.onSurfaceVariant, style = MaterialTheme.typography.bodySmall, maxLines = 1)
                        }
                    }
                }
                Box {
                    IconButton({ menu = true }) { Icon(Icons.Outlined.MoreHoriz, stringResource(R.string.ios_chief_mobile_chief_menu_more)) }
                    DropdownMenu(menu, { menu = false }) {
                        DropdownMenuItem({ Text("Files and Artifacts") }, onClick = {
                            menu = false
                            artifacts(rows.flatMap { it.attachmentPaths + it.text }.joinToString("\n"), remote?.cwd)
                        })
                        DropdownMenuItem({ Text("Share Transcript") }, onClick = {
                            menu = false
                            runCatching { context.startActivity(agentShare(rows.joinToString("\n\n") { it.text })) }
                                .onFailure { error = "Unable to open sharing." }
                        }, enabled = rows.isNotEmpty())
                        DropdownMenuItem({ Text("Stop Agent") }, onClick = {
                            menu = false
                            if (sample != null) sample.stop() else remote?.stop()
                        }, enabled = busy)
                    }
                }
            }
        }
        if (deciding) LinearProgressIndicator(Modifier.fillMaxWidth())
        if (find) AgentFind(visible, list, query, { query = it }, ::closeFind)
        if (offline) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                Text("Not connected to your Mac.", Modifier.weight(1f), fontSize = 14.sp)
                TextButton(onClick = {
                    when {
                        sample != null -> sample.retryConnection()
                        remote != null -> remote.reconnect()
                        else -> open("pair")
                    }
                }) {
                    Text(if (sample == null && remote == null) "Connect" else "Retry")
                }
            }
        }
        Box(Modifier.fillMaxWidth().weight(1f)) {
            when {
                loading && rows.isEmpty() -> Column(
                    Modifier.align(Alignment.Center), horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    CmuxSpinner(Modifier.size(24.dp), role = "page")
                    Text("Loading chat…", Modifier.padding(10.dp))
                    if (sample != null) TextButton(onClick = sample::retryConnection) { Text(stringResource(R.string.ios_design_recovery_retry)) }
                }
                rows.isEmpty() -> Column(
                    Modifier.align(Alignment.Center), horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    Text("New chat", style = MaterialTheme.typography.titleLarge)
                    TextButton(onClick = { showConfig = true }) { Text(config.model.ifBlank { "Choose an agent" }) }
                    TextButton(onClick = chats) { Text("Agent chats") }
                }
                else -> {
                    val density = LocalDensity.current
                    val scaled = remember(density, fontZoom) { Density(density.density, density.fontScale * fontZoom) }
                    CompositionLocalProvider(LocalDensity provides scaled) {
                        LazyColumn(
                            state = list, reverseLayout = true,
                            modifier = Modifier.fillMaxSize().testTag("agent.transcript").graphicsLayer {
                                alpha = opacity.value
                                translationY = shift.value
                            }.pointerInput(Unit) {
                                awaitEachGesture {
                                    awaitFirstDown(requireUnconsumed = false)
                                    do {
                                        val event = awaitPointerEvent()
                                        if (event.changes.none { it.isConsumed } && event.changes.count { it.pressed } >= 2) {
                                            fontZoom = (fontZoom * event.calculateZoom()).coerceIn(.8f, 1.8f)
                                            event.changes.forEach { it.consume() }
                                        }
                                    } while (event.changes.any { it.pressed })
                                }
                            },
                            contentPadding = PaddingValues(start = 20.dp, end = 20.dp, top = 10.dp, bottom = 26.dp),
                            verticalArrangement = Arrangement.spacedBy(14.dp, Alignment.Bottom),
                        ) {
                            items(presentation.asReversed(), key = { it.id }) { row ->
                                AgentMessage(
                                    row, query, bookmarked(row), row.replyingTo?.let { byId[it]?.text },
                                    act = { act(byId[row.id] ?: row, it) },
                                    draftOwner = remote?.draftOwner,
                                    promptImages = if (LocalWorkspaceTabVisible.current) remote?.promptImages else null,
                                    open = open,
                                    preview = { path ->
                                        if (demo && path == "transport-report.html") open("diff-report")
                                        else artifacts(path, remote?.cwd)
                                    },
                                    answer = { answers ->
                                        val summary = row.questions.joinToString("\n") { item ->
                                            item.header + " · " + answers[item.id]?.labels(item).orEmpty().joinToString()
                                        }
                                        if (sample == null) remote?.respond(row, true, answers)
                                        else demoResolve(row, summary)
                                    },
                                )
                            }
                            if (rows.size > shown || remote?.hasEarlier == true) {
                                item("older") {
                                    TextButton(
                                        onClick = {
                                            if (rows.size > shown) shown += 40
                                            else if (remote != null) scope.launch {
                                                if (remote.earlier()) shown = maxOf(shown, remote.rows.size)
                                            }
                                        },
                                        enabled = remote?.fetching != true, modifier = Modifier.fillMaxWidth(),
                                    ) {
                                        Text(if (remote?.fetching == true) "Loading…" else "Show older messages")
                                    }
                                }
                            }
                        }
                    }
                    AgentScrollIndicator(
                        list, visible.size, Modifier.align(Alignment.CenterEnd).fillMaxHeight().width(16.dp),
                    )
                    val away by remember {
                        derivedStateOf { list.firstVisibleItemIndex > 0 || list.firstVisibleItemScrollOffset > 80 }
                    }
                    if (away) {
                        FilledTonalIconButton(
                            onClick = { scroll() }, modifier = Modifier.align(Alignment.BottomCenter).padding(4.dp),
                            shape = CircleShape,
                        ) { Icon(Icons.Outlined.ArrowDownward, "Jump to bottom") }
                    }
                }
            }
        }
        (error ?: remote?.error)?.let { message ->
            Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(horizontal = 16.dp)) {
                Text(message, Modifier.weight(1f), color = palette.error)
                IconButton(onClick = { error = null; remote?.error = null }) { Icon(Icons.Outlined.Close, "Dismiss") }
            }
        }
        speaking?.let { message ->
            AgentReader(message) { speaking = null }
            TextButton(onClick = { speaking = null }) { Text("Stop reading") }
        }
        val elevation = remote?.elevation
        if (remote != null && elevation != null) {
            AgentElevationCard(elevation, config.harness, remote.responding) {
                remote.answerElevation(elevation, it)
            }
            return@Column
        }
        if (seed != null) Text("Chat forked", Modifier.padding(horizontal = 16.dp).testTag("agent.forked"))
        if (remote != null) AgentLiveQueue(remote.controls)
        if (sample != null && sample.queue.isNotEmpty()) {
            AgentQueue(sample) { item -> draft = item.text; attachments = item.attachments; reply = item.reply?.let { byId[it] } }
        }
        reply?.let {
            Row(Modifier.padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Outlined.Reply, null)
                Text(it.text, Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                IconButton(onClick = { reply = null }) { Icon(Icons.Outlined.Close, "Cancel reply") }
            }
        }
        if (attachments.isNotEmpty()) FeedArtifactStrip(uploads, remove = { attachments = attachments - it })
        AgentComposer(
            title, draft, { draft = it }, busy, attachments,
            attach = { if (it !in attachments) attachments = attachments + it },
            remove = { attachments = attachments - it },
            send = ::send,
            stop = { if (sample != null) sample.stop() else remote?.stop() },
            options = { showConfig = true },
            voice = voice,
            setVoice = { enabled -> voice = enabled; if (!enabled) speaking = null },
            model = config.model,
            commands = if (demo) demoCommands else remote?.commands.orEmpty(),
            menu = { selected = null; showMenu = true },
        )
    }
}

@Composable
private fun AgentQueue(session: AgentDemoSession, edit: (AgentDraft) -> Unit) {
    LazyColumn(Modifier.fillMaxWidth().heightIn(max = 128.dp).padding(horizontal = 14.dp)) {
        if (!session.busy) item { TextButton(onClick = session::resume) { Text("Resume queue") } }
        items(session.queue.size) { index ->
            val item = session.queue[index]
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(item.text, Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                IconButton(onClick = { session.move(index, -1) }, enabled = index > 0) {
                    Icon(Icons.Outlined.KeyboardArrowUp, "Move up")
                }
                IconButton(onClick = { session.move(index, 1) }, enabled = index < session.queue.lastIndex) {
                    Icon(Icons.Outlined.KeyboardArrowDown, "Move down")
                }
                IconButton(onClick = { edit(item); session.remove(index) }) {
                    Icon(Icons.Outlined.Edit, "Edit queued message")
                }
                IconButton(onClick = { session.remove(index) }) { Icon(Icons.Outlined.Delete, "Remove") }
            }
        }
    }
}
