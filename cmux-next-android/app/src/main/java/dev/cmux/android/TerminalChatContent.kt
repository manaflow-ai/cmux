package dev.cmux.android

import android.content.ActivityNotFoundException
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.Terminal
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch

/** Only the newest request on this surface is actionable. The shared Feed model re-reads
 * both the ledger and the terminal screen before it sends a decision.
 */
internal fun terminalChatPost(posts: List<FeedPost>, place: TerminalPlace, session: String?): FeedPost? {
    val post = posts.firstOrNull {
        it.terminal && it.sourceMac == place.mac && it.tabId == place.surface.toString()
    } ?: return null
    return post.takeIf {
        (it.agentSession == null || it.agentSession == session) &&
            (it.needsYou || it.row.resolved != null || it.row.kind == AgentRowKind.FAILED)
    }
}

@Composable
private fun TerminalChatNotice(pair: TerminalChatPair, enabled: Boolean) {
    val place = pair.place ?: return
    val feed = LocalFeed.current
    val model = feed?.model ?: rememberFeedModel("feed", feedScope(LocalPrefs.current))
    val post = terminalChatPost(model.posts, place, pair.session) ?: return
    val marks = feed?.marks
    val scope = rememberCoroutineScope()
    val clipboard = LocalClipboardManager.current
    val context = LocalContext.current
    val live = LocalLive.current
    var revealed by remember(post.id) { mutableStateOf(false) }
    var removed by remember(post.id) { mutableStateOf(false) }
    var error by remember(post.id) { mutableStateOf<String?>(null) }
    if (removed) return

    fun submit(input: FeedSubmission) {
        if (!enabled || !model.canOpen(post) ||
            TerminalPlace.from(live.workspaces.value, place.mac, post.tabId) != place) {
            error = "Check the terminal on your Mac before answering."
            return
        }
        error = null
        scope.launch {
            if (model.submit(post, input)) marks?.mark(setOf(post.id))
        }
    }

    FeedCard(
        post, marks?.read?.contains(post.id) == true, post.id in model.pending, false, revealed,
        model.replies[post.id].orEmpty(), error ?: model.failures[post.id],
        reveal = { revealed = it },
        action = { action ->
            revealed = false
            when (action) {
                FeedAction.READ -> marks?.mark(setOf(post.id))
                FeedAction.UNREAD -> marks?.unread(post.id)
                FeedAction.DONE -> { marks?.archive(post.id); removed = true }
                FeedAction.MUTE -> { marks?.toggleMute(post.workspaceId); removed = true }
                FeedAction.COPY -> clipboard.setText(AnnotatedString(post.row.text))
                FeedAction.SHARE -> try {
                    context.startActivity(agentShare(post.row.text))
                } catch (_: ActivityNotFoundException) { error = "No sharing app available." }
                FeedAction.ALLOW, FeedAction.ALWAYS_ALLOW, FeedAction.DENY, FeedAction.DECLINE ->
                    submit(FeedSubmission.Decision(action))
                FeedAction.ALWAYS_DENY -> Unit // The terminal never advertises a lasting denial.
                FeedAction.OPEN, FeedAction.ANSWER, FeedAction.REPLY -> pair.swap()
            }
        },
        answer = { submit(FeedSubmission.Answers(it)) },
        reply = { submit(FeedSubmission.Reply(it)) },
    )
}

@Composable
internal fun TerminalChatContent(
    pair: TerminalChatPair,
    open: (String) -> Unit,
    enabled: Boolean,
    artifactBrowser: FeedArtifactBrowserState? = null,
) {
    val palette = MaterialTheme.colorScheme
    val clipboard = LocalClipboardManager.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val files = artifactBrowser ?: rememberFeedArtifactBrowser(open, FeedArtifactSurface.Terminal)
    val live = LocalLive.current
    val session = pair.remote
    val sample = pair.demo
    val rows = pair.rows
    val list = pair.scroll
    val showLatest by remember(list) { derivedStateOf { list.firstVisibleItemIndex > 0 } }
    var find by remember(pair) { mutableStateOf(false) }
    var query by remember(pair) { mutableStateOf("") }
    var detail by remember(pair) { mutableStateOf<Pair<String, String>?>(null) }
    var error by remember(pair) { mutableStateOf<String?>(null) }
    var review by remember(pair, session) { mutableStateOf<AgentRow?>(null) }
    var selected by remember(pair, session) { mutableStateOf<AgentRow?>(null) }
    var speaking by remember(pair, session) { mutableStateOf<String?>(null) }
    val controls = session?.controls
    val bookmarks = remember(pair, session) { mutableStateMapOf<String, Boolean>() }
    val displayed = agentPacedRows(rows, session?.busy == true && !find)

    fun closeFind() { find = false; query = "" }
    fun copyTranscript() { clipboard.setText(AnnotatedString(rows.joinToString("\n\n") { it.text })) }
    fun jump(top: Boolean) {
        scope.launch {
            val index = if (!top) 0 else (list.layoutInfo.totalItemsCount - 1).coerceAtLeast(0)
            list.scrollToItem(index)
        }
    }
    fun marked(row: AgentRow): Boolean = when {
        sample != null -> bookmarks[row.id] == true
        row.kind == AgentRowKind.RESPONSE -> controls?.pinned(row.turnId) == true
        else -> controls?.bookmarked(row.promptId) == true
    }
    WorkspacePageActions(
        "Find…" to { find = true },
        "Jump to top" to { jump(true) },
        "Copy transcript" to ::copyTranscript,
    )
    AgentReadingEffect(session, list, !pair.verified || !enabled || detail != null ||
        review != null || selected != null || find)

    BackHandler { if (find) closeFind() else pair.swap() }

    fun respond(row: AgentRow, allow: Boolean, answers: Map<String, AgentAnswer>? = null) {
        if (!enabled || (sample == null && !pair.verified) || row !in pair.rows) {
            error = "Reconnect to answer this request."
            return
        }
        if (sample != null) {
            val summary = when {
                answers != null -> row.questions.joinToString("\n") { question ->
                    question.header + " · " + answers[question.id]?.labels(question).orEmpty().joinToString()
                }
                allow -> "Allowed once"
                else -> "Denied"
            }
            sample.resolve(row, summary, allow)
        } else if (session != null && session.online) {
            session.respond(row, allow, answers)
        } else {
            error = "Open the terminal to answer this request."
        }
    }

    fun act(row: AgentRow, action: AgentAction) {
        when (action) {
            AgentAction.APPROVE -> respond(row, true)
            AgentAction.DENY -> respond(row, false)
            AgentAction.REPLY -> pair.swap()
            AgentAction.COPY -> clipboard.setText(AnnotatedString(row.text))
            AgentAction.SHARE -> try {
                context.startActivity(agentShare(row.text))
            } catch (_: ActivityNotFoundException) { error = "No sharing app available." }
            AgentAction.RETRY -> session?.reconnect()
            AgentAction.ATTACHMENT -> if (sample != null || live.macId.value == pair.place?.mac) {
                files((row.attachmentPaths + row.text).joinToString("\n"), pair.place?.cwd)
            } else error = "Select this Mac before browsing its files."
            AgentAction.REVIEW -> review = row
            AgentAction.VIEW -> if (row.outputCut != null && session != null) {
                detail = "Full output" to "Loading the full output…"
                session.loadFullOutput(row) { full ->
                    detail = "Full output" to (full?.detail?.ifBlank { "No output" }
                        ?: "Couldn’t load the full output. Dismiss and open Full output to retry.")
                }
            } else detail = "Full output" to row.detail
            AgentAction.THREAD -> detail = "Thread" to row.text
            AgentAction.MORE -> selected = rows.firstOrNull { it.id == row.id }
        }
    }

    review?.let { row ->
        BackHandler { review = null }
        val changes = remember(row) { listOf(FeedDiffFile.snippet(row.text, row.detail)) }
        FeedDiff("diff", back = { review = null }, changes = changes)
        return
    }
    selected?.let { row ->
        val reply = row.kind == AgentRowKind.RESPONSE
        val canMark = sample != null || (enabled && pair.verified && session?.online == true &&
            if (reply) controls?.canPin(row.turnId) == true else controls?.canBookmark(row.promptId) == true)
        AgentMenu(row, marked(row), hasPrompt = false, canMark = canMark,
            viewOnly = true, dismiss = { selected = null }) { action ->
            selected = null
            when (action) {
                "Copy" -> act(row, AgentAction.COPY)
                "Share" -> act(row, AgentAction.SHARE)
                "Select text" -> detail = "Select text" to row.text
                "Read aloud" -> speaking = row.text
                "Bookmark", "Pin reply", "Remove bookmark", "Unpin reply" -> if (canMark) {
                    val on = action == "Bookmark" || action == "Pin reply"
                    if (sample != null) bookmarks[row.id] = on
                    else if (reply) controls?.pin(row.turnId, on)
                    else controls?.mark(row.promptId, on)
                }
                "Find in chat" -> find = true
                "Jump to top" -> jump(true)
                "Jump to bottom" -> jump(false)
                "Session info" -> detail = "Session info" to listOfNotNull(
                    session?.title, pair.harness, session?.settings?.model, session?.contextUsage,
                ).filter { it.isNotBlank() }.joinToString("\n")
                "Copy transcript" -> copyTranscript()
            }
        }
    }
    detail?.let { (title, body) -> AgentDetail(title, body) {
        detail = null
        session?.cancelFullOutput()
    } }
    Column(Modifier.fillMaxSize().background(palette.background)) {
        if (find) AgentFind(rows, list, query, { query = it }, ::closeFind)
        else Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically) {
            IconButton(onClick = { pair.swap() }) {
                Icon(Icons.Outlined.Terminal, "Show Terminal")
            }
            val title = session?.title?.takeIf { it.isNotBlank() } ?: pair.harness.orEmpty().replaceFirstChar { it.uppercase() }
            Text(title, Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(if (sample != null) "Demo" else "View only", color = palette.onSurfaceVariant, fontSize = 12.sp)
            IconButton(onClick = { find = true }) { Icon(Icons.Outlined.Search, "Find in chat") }
        }
        speaking?.let { text ->
            AgentReader(text) { speaking = null }
            TextButton(onClick = { speaking = null }) { Text("Stop reading") }
        }
        val message = error ?: session?.error ?: controls?.error
        if (message != null) TextButton(onClick = { error = null; session?.error = null; controls?.clearError() }) {
            Text(message, color = palette.error)
        }
        if (!enabled || session != null && (!pair.verified || !session.loading && !session.online)) {
            Text("Not connected to your Mac.", Modifier.padding(horizontal = 16.dp), color = palette.onSurfaceVariant)
        }
        Box(Modifier.weight(1f).fillMaxWidth()) {
            LazyColumn(
                state = list, reverseLayout = true, modifier = Modifier.fillMaxSize(),
                verticalArrangement = Arrangement.spacedBy(14.dp, Alignment.Bottom),
                contentPadding = PaddingValues(vertical = 10.dp),
            ) {
                if (!find && sample == null) item("terminal-ledger") { TerminalChatNotice(pair, enabled && pair.verified) }
                items(displayed.asReversed(), key = { "turn-" + it.id }) { row ->
                    Box(Modifier.fillMaxWidth().padding(horizontal = 15.dp)) {
                        AgentMessage(
                            row, query, marked(row), null, { act(row, it) }, { respond(row, true, it) },
                            draftOwner = session?.takeIf { pair.verified && it.sessionId == pair.chat }?.draftOwner,
                            promptImages = if (enabled && pair.verified && pair.shown && LocalWorkspaceTabVisible.current &&
                                session != null && session.sessionId == pair.chat) session.promptImages else null,
                        )
                    }
                }
                if (session?.hasEarlier == true) item("older") {
                    TextButton(
                        onClick = { scope.launch { session.earlier() } },
                        enabled = !session.fetching && session.online, modifier = Modifier.fillMaxWidth(),
                    ) { Text(if (session.fetching) "Loading…" else "Load older messages") }
                }
            }
            if (rows.isEmpty()) {
                if (enabled && pair.verified && session?.loading == true) {
                    CircularProgressIndicator(Modifier.align(Alignment.Center))
                } else Text("No messages yet", Modifier.align(Alignment.Center), color = palette.onSurfaceVariant)
            }
            AgentScrollIndicator(list, rows.size, Modifier.align(Alignment.CenterEnd).width(12.dp).fillMaxHeight())
            if (showLatest) FilledTonalIconButton(
                modifier = Modifier.align(Alignment.BottomEnd).padding(12.dp),
                onClick = { scope.launch { list.animateScrollToItem(0) } },
            ) { Icon(Icons.Outlined.KeyboardArrowDown, "Jump to bottom") }
        }
    }
}
