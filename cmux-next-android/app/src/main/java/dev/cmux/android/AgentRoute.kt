package dev.cmux.android

import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.tween
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.foundation.background
import androidx.compose.foundation.interaction.collectIsDraggedAsState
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
import androidx.compose.ui.graphics.Color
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
import androidx.compose.ui.window.Dialog
import kotlinx.coroutines.launch

@Composable
internal fun AgentRoute(
    start: String,
    tabId: String,
    open: (String) -> Unit,
    origin: AgentChatOrigin? = null,
    manageOriginBack: Boolean = true,
) {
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
    val directoryRoot = origin != null && start.startsWith("agent-list")
    if (directory) {
        val closeDirectory: () -> Unit = {
            if (directoryRoot) origin?.back?.invoke() else directory = false
        }
        BackHandler(onBack = closeDirectory)
        AgentDirectory(
            start = start,
            back = closeDirectory,
            standalone = directoryRoot,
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
    val owner = if (directoryRoot) origin?.copy(back = { directory = true }) else origin
    BackHandler(enabled = manageOriginBack && owner != null) { owner?.back?.invoke() }
    val sessionKey = "$demo/$mac/$selected/$scene"
    key(sessionKey) {
        sessions.SaveableStateProvider(sessionKey) {
            AgentConversation(
                scene, selected, mac, open, chats = { directory = true }, origin = if (selected == tabId) owner else owner?.let {
                    AgentChatOrigin(it.back, fromFeed = it.fromFeed)
                },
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
    start: String, tabId: String, mac: String?, open: (String) -> Unit, chats: () -> Unit, newTab: Boolean, origin: AgentChatOrigin?,
    seed: Pair<List<AgentRow>, AgentConfig>?,
    forkDemo: (List<AgentRow>, AgentConfig) -> Unit,
) {
    val demo = LocalDemo.current
    val palette = MaterialTheme.colorScheme
    val macAppearance by LocalMacAppearance.current.state.collectAsState()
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
    val parityController: AgentParityController? = remote ?: sample
    val team by live.teamId.collectAsState()
    val journal = remember(remote, team, remote?.sessionId) {
        if (demo) demoAgentJournal() else remote?.sessionId?.let(::AgentEventJournal)
    }
    LaunchedEffect(remote, journal, remote?.retry) {
        if (remote != null && journal != null) {
            restored = remote.sessionId
            remote.follow(journal)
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
    var showArtifacts by rememberSaveable { mutableStateOf(false) }
    val artifacts = rememberFeedArtifactBrowser({ showArtifacts = true }, FeedArtifactSurface.Agent)
    val initialConfig = if (newTab) LocalNewAgentSettings.current else seed?.second
    val demoPreset = if (demo) demoAgentPreset(
        prefs.getString("agent.harness", null), prefs.getString("agent.model", null),
        prefs.getString("agent.effort", null), prefs.getString("agent.mode", null),
    ) else AgentConfig()
    var config by remember { mutableStateOf(initialConfig ?: demoPreset) }
    LaunchedEffect(remote?.settings) { remote?.settings?.let { config = it } }
    var showConfig by rememberSaveable { mutableStateOf(demo && start == "agent-picker") }
    var find by rememberSaveable { mutableStateOf(demo && start == "agent-find") }
    var query by rememberSaveable { mutableStateOf("") }
    var voice by remember { mutableStateOf(demo && start == "agent-voice") }
    var speaking by remember { mutableStateOf<String?>(null) }
    var selected by remember { mutableStateOf<AgentRow?>(null) }
    var showMenu by rememberSaveable { mutableStateOf(false) }
    var showPermissions by rememberSaveable { mutableStateOf(demo && start == "agent-permissions-sheet") }
    var showHandoff by rememberSaveable { mutableStateOf(demo && start == "agent-handoff-sheet") }
    var showInspector by rememberSaveable { mutableStateOf(demo && start.startsWith("agent-event-inspector")) }
    var inspectorMore by rememberSaveable { mutableStateOf(demo && start == "agent-event-inspector-more") }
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
    var showingTurns by rememberSaveable { mutableStateOf(false) }
    var showingCopy by rememberSaveable { mutableStateOf(false) }
    var showingDisplay by rememberSaveable { mutableStateOf(false) }
    var allEdits by remember { mutableStateOf<List<AgentRow>?>(null) }
    val displayStore = remember(prefs) { AgentDisplayStore(prefs) }
    val displayOwner = if (demo) questionOwner(prefs.getString("activeTeam", "demo"), "demo", tabId) else remote?.draftOwner
    val savedDisplay = remember(displayStore, displayOwner) { displayStore.read(displayOwner) }
    var fontZoom by rememberSaveable(displayOwner) { mutableFloatStateOf(savedDisplay.zoom) }
    var fullWidth by rememberSaveable(displayOwner) { mutableStateOf(savedDisplay.fullWidth) }
    val canZoomOut = LocalTabCanZoomOut.current
    SideEffect { canZoomOut?.value = fontZoom > 1f }
    var shown by rememberSaveable { mutableIntStateOf(if (demo && start == "agent-long") 40 else Int.MAX_VALUE) }
    val turns = remember(rows, shown) { agentTurnPresentation(rows.takeLast(shown)) }
    val visible = turns.rows
    AgentReadingEffect(remote, list, showMenu || showConfig || preview.isNotEmpty() ||
        review != null || allEdits != null || detail != null || find || childPath.isNotEmpty() ||
        showingCopy || showingDisplay || showArtifacts || showPermissions || showHandoff || showInspector)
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
    BackHandler(enabled = showingTurns) { showingTurns = false }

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

    // A completed answer retries as a new prompt. Leave unrelated drafts, replies and
    // composer attachments alone. Failed sends retain their own idempotent resend path.
    fun retryAnswer(prompt: AgentRow) {
        val current = sample?.rows ?: remote?.transcript ?: return
        if (current != rows || sample?.busy == true || remote?.busy == true ||
            sample?.offline == true || (sample == null && remote?.online != true)
        ) return
        val local = sample?.localFiles?.get(prompt.id).orEmpty()
        if (!canReplayAgentPrompt(prompt, if (sample == null) null else local.size)) {
            error = "Couldn’t retry with all the original attachments. Attach them again to resend."
            return
        }
        if (sample != null) {
            sample.send(AgentDraft(prompt.text, local, prompt.replyingTo))
            scroll()
        } else {
            remote?.send(prompt.text, prompt.attachmentPaths, false, config) { scroll() }
        }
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
            AgentAction.REVIEW -> {
                val group = turns.files[row.id]
                if (group == null || row.kind != AgentRowKind.EDIT) review = row
                else allEdits = group
            }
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
        showingTurns = false
        shown = maxOf(rows.size, shown)
        find = true
    }
    fun navigateTurns() {
        if (find) closeFind()
        shown = maxOf(rows.size, shown)
        showingTurns = true
    }
    fun agentEdits() {
        val changes = rows.filter { it.kind == AgentRowKind.EDIT }
        if (changes.isEmpty()) detail = "Agent Edits" to "No changes yet"
        else allEdits = changes
    }
    WorkspacePageActions(
        "Agent Edits" to ::agentEdits,
        "Session Info" to ::showInfo,
        "Copy…" to { showingCopy = true },
        "Find in Chat…" to ::findInChat,
        "Jump to Turn…" to ::navigateTurns,
        "Text and Width…" to { showingDisplay = true },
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
        val held = selected
        AgentMenu(
            held, held != null && bookmarked(held), held?.let { promptFor(it) } != null,
            canMark = demo || (held?.kind == AgentRowKind.RESPONSE && remote?.controls?.canPin(held.turnId) == true)
                || remote?.controls?.canBookmark(held?.promptId) == true,
            parity = parityController != null,
            terminal = { TerminalChatReveal(remote) { next -> showMenu = false; open(next) } },
            dismiss = { showMenu = false },
        ) { action ->
            showMenu = false
            // Resolve by message identity at tap time. A stream may have completed the
            // answer or removed a failed prompt while the menu was visible.
            val current = held?.let { byId[it.id] }?.takeIf { it.kind == held?.kind }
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
                "Permissions" -> showPermissions = true
                "Continue in…" -> showHandoff = true
                "Copy transcript" -> clipboard.setText(AnnotatedString(rows.joinToString("\n\n") { it.text }))
                "Checkpoints" -> detail = "Checkpoints" to if (demo) {
                    rows.filter { it.kind == AgentRowKind.EDIT }.joinToString("\n") { it.text }.ifEmpty { "No checkpoints yet" }
                } else "Open Changes in cmux on your Mac to restore a checkpoint."
            }
        }
    }
    if (showPermissions) {
        AgentPermissionsSheet(parityController) { showPermissions = false }
    }
    if (showHandoff) {
        AgentHandoffSheet(parityController) { showHandoff = false }
    }
    if (showInspector) {
        AgentEventInspector(journal, startWithMore = inspectorMore) {
            showInspector = false
            inspectorMore = false
        }
    } else detail?.let { (heading, body) ->
        AgentDetail(heading, body, inspect = if (heading == "Session info") ({ showInspector = true }) else null) {
            detail = null
            remote?.cancelFullOutput()
        }
    }
    if (preview.isNotEmpty()) {
        FeedArtifactPreview(preview, 0) { preview = emptyList() }
        return
    }
    if (showingCopy) {
        val hostName = mac?.let { id -> source.macs.firstOrNull { it.id == id }?.name }
        AgentCopyChoices(rows, remote, hostName) { showingCopy = false }
    }
    if (showingDisplay) {
        AgentDisplay(fontZoom, fullWidth, change = { zoom, wide ->
            fontZoom = zoom
            fullWidth = wide
            displayStore.write(displayOwner, AgentDisplaySettings(zoom, wide))
        }, dismiss = { showingDisplay = false })
    }
    (allEdits ?: review?.let { listOf(it) })?.let { edits ->
        val changes = remember(edits, demo) {
            edits.flatMap { row ->
                if (demo && row.text.substringAfterLast('/') == "transport-report.html") feedDemoDiff(true)
                else listOf(FeedDiffFile.snippet(row.text, row.detail))
            }
        }
        val initialFile = if (allEdits == null) -1 else edits.indexOfFirst { it.id == review?.id }
        FeedDiff("diff", back = { review = null; allEdits = null }, changes = changes, initialFile = initialFile)
        return
    }

    // Keep the chat mounted while the session-scoped browser is shown over it.
    if (showArtifacts) {
        val closeArtifacts = remember(artifacts) { { artifacts.clear(); showArtifacts = false } }
        AgentArtifactsDialog(artifacts.references, closeArtifacts)
    }

    if (childPath.isNotEmpty()) {
        val first = byId[childPath.first()]
        val child = childPath.drop(1).fold(first) { parent, id ->
            parent?.childRows?.firstOrNull { it.id == id }
        }
        if (child != null) {
            fun leaveChild() { childPath = childPath.dropLast(1) }
            BackHandler { leaveChild() }
            val childWindow = remember(childPath) { SubagentTranscriptWindow(child.childRows) }
            LaunchedEffect(childWindow, child.childRows, child.resolved) {
                childWindow.update(child.childRows, running = child.resolved == "running")
            }
            val childRows = childWindow.rows
            val lastItem = childRows.lastIndex + if (child.detail.isNotBlank()) 1 else 0
            val childList = key(childPath) { rememberLazyListState(lastItem.coerceAtLeast(0)) }
            val dragging by childList.interactionSource.collectIsDraggedAsState()
            // Initial layout and our own scrolls never imply a change in reading intent.
            var settling by remember(childWindow) { mutableStateOf(false) }
            LaunchedEffect(childList, dragging, childList.isScrollInProgress) {
                if (dragging) {
                    settling = true
                    childWindow.moveAway()
                } else if (settling && !childList.isScrollInProgress) {
                    settling = false
                    if (!childList.canScrollForward) childWindow.moveToEnd()
                }
            }
            LaunchedEffect(childList, lastItem, childRows.lastOrNull(), childWindow.following) {
                if (childWindow.following && !dragging && lastItem >= 0) childList.scrollToItem(lastItem)
            }
            Column(Modifier.fillMaxSize().background(palette.background)) {
                Row(Modifier.fillMaxWidth().padding(end = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                    IconButton(onClick = ::leaveChild) { Icon(Icons.Outlined.ArrowBack, "Back to parent chat") }
                    Text(child.text, Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                    child.resolved?.let { Text(it, style = MaterialTheme.typography.labelMedium) }
                }
                if (childWindow.hasOlder) {
                    TextButton(onClick = { if (childWindow.pageOlder()) scope.launch { childList.scrollToItem(0) } }, modifier = Modifier.fillMaxWidth()) {
                        Text("Show older subagent messages")
                    }
                }
                if (childWindow.unseen > 0) {
                    TextButton(onClick = {
                        childWindow.jumpToEnd()
                    }, modifier = Modifier.fillMaxWidth()) {
                        Text("↓ ${childWindow.unseen} new")
                    }
                }
                key(child.id) {
                    LazyColumn(state = childList, modifier = Modifier.weight(1f),
                        contentPadding = PaddingValues(18.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        if (child.detail.isNotBlank()) item { Text(child.detail) }
                        items(childRows, key = { it.id }) { nested ->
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

    val displayAgent = displayAgentName(origin?.agent, config.harness, demo)
    MacAppearanceChatBackground(Modifier.fillMaxSize()) {
        Column(Modifier.fillMaxSize().background(
            if (macAppearance.chatLook == null) palette.background else Color.Transparent,
        )) {
        if (origin != null) {
            AgentChatHeader(
                origin = origin,
                title = title.ifBlank { origin.fallbackTitle?.takeIf { it.isNotBlank() } ?: "New chat" },
                agent = displayAgent,
                status = agentHeaderStatus(loading, offline, busy, rows),
                hasRows = rows.isNotEmpty(), hasChanges = rows.any { it.kind == AgentRowKind.EDIT },
                canStop = busy && !offline,
            ) { action ->
                when (action) {
                    AgentHeaderAction.Artifacts ->
                        artifacts(rows.flatMap { it.attachmentPaths + it.text }.joinToString("\n"), remote?.cwd)
                    AgentHeaderAction.Edits -> agentEdits()
                    AgentHeaderAction.Info -> showInfo()
                    AgentHeaderAction.Copy -> showingCopy = true
                    AgentHeaderAction.Find -> findInChat()
                    AgentHeaderAction.Turns -> navigateTurns()
                    AgentHeaderAction.Display -> showingDisplay = true
                    AgentHeaderAction.Model -> showConfig = true
                    AgentHeaderAction.Actions -> { selected = null; showMenu = true }
                    AgentHeaderAction.Share -> runCatching {
                        context.startActivity(agentShare(rows.joinToString("\n\n") { it.text }))
                    }.onFailure { error = "Unable to open sharing." }
                    AgentHeaderAction.Stop -> if (sample != null) sample.stop() else remote?.stop()
                }
            }
        }
        if (showingTurns) AgentTurnBar(visible, list, ::bookmarked) { showingTurns = false }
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
                rows.isEmpty() -> {
                    // AgentChatStore.isNewChat depends on the absence of turns
                    // once loading finishes. An attached session may still be empty.
                    val place = host ?: source.rows.singleOrNull { it.id == workspace && (demo || it.macId == mac) }
                    AgentEmptyState(
                        agent = displayAgent,
                        workspace = origin?.workspace ?: place?.name ?: if (demo) "cmux" else null,
                        mac = place?.mac ?: source.macs.firstOrNull { it.id == mac }?.name
                            ?: if (demo) "Mac Studio" else null,
                    )
                }
                else -> {
                    val density = LocalDensity.current
                    val scaled = remember(density, fontZoom) { Density(density.density, density.fontScale * fontZoom) }
                    CompositionLocalProvider(LocalDensity provides scaled) {
                        LazyColumn(
                            state = list, reverseLayout = true,
                            modifier = Modifier.align(Alignment.Center)
                                .then(if (fullWidth) Modifier else Modifier.widthIn(max = 720.dp))
                                .fillMaxSize().testTag("agent.transcript").graphicsLayer {
                                alpha = opacity.value
                                translationY = shift.value
                            }.pointerInput(Unit) {
                                awaitEachGesture {
                                    awaitFirstDown(requireUnconsumed = false)
                                    do {
                                        val event = awaitPointerEvent()
                                        if (event.changes.none { it.isConsumed } && event.changes.count { it.pressed } >= 2) {
                                            fontZoom = (fontZoom * event.calculateZoom()).coerceIn(AgentDisplayZoom.factors.first(), AgentDisplayZoom.factors.last())
                                            event.changes.forEach { it.consume() }
                                        }
                                    } while (event.changes.any { it.pressed })
                                }
                            },
                            contentPadding = PaddingValues(start = 20.dp, end = 20.dp, top = 10.dp, bottom = 26.dp),
                            verticalArrangement = Arrangement.spacedBy(14.dp, Alignment.Bottom),
                        ) {
                            items(presentation.asReversed(), key = { it.id }) { row ->
                                val edits = turns.files[row.id]
                                val retry = turns.retryPrompt?.takeIf {
                                    row.id == turns.retryFooter && !busy && !offline && !loading
                                }
                                AgentMessage(
                                    row, query, bookmarked(row), row.replyingTo?.let { byId[it]?.text },
                                    act = { act(byId[row.id] ?: row, it) },
                                    editedFiles = edits,
                                    openEdit = { file -> allEdits = edits; review = file },
                                    footerAction = { act(turns.answers[row.id] ?: byId[row.id] ?: row, it) },
                                    retryAnswer = retry?.let { prompt -> { retryAnswer(prompt) } },
                                    draftOwner = remote?.draftOwner,
                                    promptImages = if (LocalWorkspaceTabVisible.current) remote?.promptImages else null,
                                    open = open,
                                    preview = { path ->
                                        if (demo && path == "transport-report.html") review = row.copy(text = path)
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
                                        Text(if (remote?.fetching == true) "Loading…" else "Load earlier messages")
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
            showModelPicker = config.model.isNotBlank(),
            uploads = uploads,
            commands = if (demo) demoCommands else remote?.commands.orEmpty(),
            menu = { selected = null; showMenu = true },
        )
        }
    }
}

// The browser collected its references when it opened. This subtree reads no transcript
// state, so another turn streaming cannot rebuild the list or the open file's menu.
@Composable
private fun AgentArtifactsDialog(references: List<FeedArtifact>, close: () -> Unit) {
    Dialog(onDismissRequest = close) {
        Surface(Modifier.fillMaxSize(), shape = MaterialTheme.shapes.large) {
            FeedArtifacts("agent-artifacts", close, FeedArtifactSurface.Agent, references = references)
        }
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
