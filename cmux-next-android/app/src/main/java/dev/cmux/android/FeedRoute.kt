package dev.cmux.android

import android.content.ActivityNotFoundException
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.collectIsDraggedAsState
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun FeedRoute(start: String, menu: () -> Unit, open: (String) -> Unit) {
    val scene = when {
        start.startsWith("diff") || start.startsWith("artifacts") -> "feed-$start"
        start.startsWith("artifact") -> "feed-artifacts-preview"
        else -> start
    }
    var page by rememberSaveable(scene) { mutableStateOf(scene) }
    var selected by rememberSaveable(scene) { mutableStateOf<String?>(null) }
    val returnToList: () -> Unit = {
        when {
            selected != null && page != "feed-chat" -> page = "feed-chat"
            start.startsWith("feed") -> { selected = null; page = "feed" }
            // Returning to the tab root by name restores its saved stack, including the
            // exact agent or terminal that opened this file.
            else -> open("workspaces")
        }
    }
    val saved = rememberSaveableStateHolder()
    val context = LocalFeed.current
    val demo = LocalDemo.current
    val key = feedScope(LocalPrefs.current)
    val model = if (demo && scene.startsWith("feed-") && !scene.startsWith("feed-artifact") &&
        !scene.startsWith("feed-diff") && !scene.startsWith("feed-notifications")) {
        rememberFeedModel(scene, key)
    } else context?.model
    if (demo && model != null && context != null && model !== context.model) {
        val count = model.posts.waitingCount(context.marks)
        DisposableEffect(context, count) {
            context.demoCount = count
            onDispose { context.demoCount = null }
        }
    }
    var feedArtifactRefs by remember { mutableStateOf(emptyList<FeedArtifact>()) }
    LaunchedEffect(page, model?.posts, model?.mac, demo) {
        if (!page.startsWith("feed-artifact")) {
            feedArtifactRefs = emptyList()
        } else {
            val posts = model?.posts.orEmpty()
            val macId = model?.mac ?: if (demo) "demo-mac" else null
            feedArtifactRefs = withContext(Dispatchers.Default) {
                feedArtifactsFromPosts(posts, macId)
            }
        }
    }
    val detail = selected != null || page.startsWith("feed-artifact") || page.startsWith("feed-diff") || page.startsWith("feed-notifications")
    val immersive = LocalImmersive.current
    DisposableEffect(immersive, page) {
        immersive(detail)
        onDispose { immersive(false) }
    }
    BackHandler(detail) { returnToList() }
    Box(Modifier.fillMaxSize().statusBarsPadding()) {
        when {
            page == "feed-chat" -> {
                val post = model?.posts?.firstOrNull { it.id == selected && !it.terminal && it.macRequest == null }
                FeedChat(post, returnToList, open = { next ->
                    when {
                        next.startsWith("artifacts") || next.startsWith("diff") -> page = "feed-$next"
                        else -> open(next)
                    }
                })
            }
            page.startsWith("feed-artifact") -> FeedArtifacts(
                page, returnToList,
                if (page.endsWith("-upload")) FeedArtifactSurface.Attachments else FeedArtifactSurface.Feed,
                references = feedArtifactRefs,
            )
            page.startsWith("feed-diff") -> {
                val candidate = model?.posts?.firstOrNull {
                    it.macRequest == null && it.sourceMac == model.mac && ("diff --git" in it.row.text || "```diff" in it.row.text)
                }
                val changes by produceState(emptyList<FeedDiffFile>(), candidate) {
                    value = candidate?.let { kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Default) {
                        feedDiffFiles(it.row.text)
                    } }.orEmpty()
                }
                FeedDiff(page, returnToList, changes)
            }
            page.startsWith("feed-notifications") -> FeedNotifications(page, returnToList, open)
            model != null && context != null -> saved.SaveableStateProvider("timeline") {
                Timeline(scene, model, context.marks, menu, openPost = { post ->
                    if (post.terminal) open(post.route) else {
                        selected = post.id
                        page = "feed-chat"
                    }
                })
            }
        }
    }
}

/** A Feed chat is a nested destination. A session can outlive its original tab. */
@Composable
private fun FeedChat(post: FeedPost?, back: () -> Unit, open: (String) -> Unit) {
    val demo = LocalDemo.current
    val mac by LocalLive.current.macId.collectAsState()
    Column(Modifier.fillMaxSize()) {
        if (post == null || !demo && post.sourceMac != mac) {
            IconButton(onClick = back) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "Back to Feed") }
            Text("Reconnect to the Mac that posted this event.", Modifier.padding(16.dp))
            return@Column
        }
        val workspace = post.workspaceId.removePrefix("${post.sourceMac}:").takeUnless { it.startsWith("chat:") }
        CompositionLocalProvider(
            LocalWorkspaceMac provides post.sourceMac,
            LocalAgentWorkspace provides workspace,
        ) {
            val destination = when {
                !demo -> "agent"
                post.row.kind == AgentRowKind.QUESTION -> "agent-question"
                post.row.kind == AgentRowKind.PERMISSION -> "agent-permission"
                else -> "agent"
            }
            AgentRoute(destination, post.tabId, open, origin = AgentChatOrigin(
                back = back, fromFeed = true, workspace = post.workspace,
                agent = post.name, fallbackTitle = post.tabTitle,
                openWorkspace = if (demo || workspace != null) ({ open(post.route) }) else null,
            ))
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Timeline(
    start: String, model: FeedModel, marks: FeedMarks, menu: () -> Unit,
    openPost: (FeedPost) -> Unit,
) {
    val demo = LocalDemo.current
    val posts = model.posts
    val shell = rememberCoroutineScope()
    val snack = remember { SnackbarHostState() }
    val context = LocalContext.current
    val external = LocalUriHandler.current
    val clipboard = LocalClipboardManager.current
    val focus = LocalFocusManager.current
    val palette = MaterialTheme.colorScheme
    val muted = palette.onSurfaceVariant
    val count = posts.waitingCount(marks)
    var filter by rememberSaveable(start) { mutableStateOf(when (start) {
        "feed-ask" -> FeedFilter.NEEDS_YOU
        "feed-errors" -> FeedFilter.ERRORS
        "feed-finished" -> FeedFilter.FINISHED
        else -> FeedFilter.ALL
    }) }
    var limit by rememberSaveable { mutableIntStateOf(24) }
    var revealed by remember { mutableStateOf(if (demo && start == "feed-swipe") "f-permission" else null) }
    var replying by rememberSaveable { mutableStateOf(if (demo && start == "feed-reply") "f-pricing" else null) }
    var openStacks by remember {
        mutableStateOf(if (demo && start == "feed-stack") setOf("f-run-4") else emptySet<String>())
    }
    // The iOS permission capture scrolls the All timeline to the pending
    // command. Keep the earlier events, the badge and upward navigation intact.
    val focusPermission = demo && start == "feed-permission"
    var positionCommand by rememberSaveable(start) { mutableStateOf(focusPermission) }
    val list = rememberLazyListState(
        initialFirstVisibleItemIndex = if (focusPermission) posts.indexOfFirst { it.id == "f-permission" } + 1 else 0,
    )
    val atTop by remember { derivedStateOf { !list.canScrollBackward } }
    var unseen by remember { mutableStateOf(emptySet<String>()) }
    var previous by remember { mutableStateOf<List<FeedPost>?>(null) }
    var jumping by remember { mutableStateOf(false) }

    val active = model.pending + model.failures.keys + listOfNotNull(replying)
    val stacks = remember(posts, filter, marks.done, marks.muted, active) {
        feedStacks(posts, filter, marks.done, marks.muted, active)
    }
    var previousFilter by rememberSaveable { mutableStateOf(filter) }
    LaunchedEffect(filter) {
        if (filter == previousFilter) return@LaunchedEffect
        previousFilter = filter
        limit = 24
        revealed = null
        list.requestScrollToItem(0)
    }
    LaunchedEffect(posts) {
        val old = previous
        if (old != null && old.isNotEmpty() && !atTop) {
            val latest = old.first().createdAt
            val ids = old.mapTo(mutableSetOf()) { it.id }
            unseen = unseen + posts.filter {
                it.createdAt >= latest && it.id !in ids && it.workspaceId !in marks.muted && filter.accepts(it)
            }.map { it.id }
        }
        previous = posts
    }
    LaunchedEffect(atTop) { if (atTop) unseen = emptySet() }
    val dragging by list.interactionSource.collectIsDraggedAsState()
    // A resolved decision can move from a standalone card into a group. Asking
    // the old list to scroll synchronously selects the next card at that index.
    // Wait for the updated groups and expand only the one holding the receipt.
    var decisionReceipt by remember { mutableStateOf<String?>(null) }
    decisionReceipt?.let { id ->
        LaunchedEffect(id, stacks, openStacks, dragging) {
            val position = feedEventPosition(stacks, openStacks, id)
            when {
                dragging || position == null || position.stack >= limit -> decisionReceipt = null
                position.expand != null -> openStacks = openStacks + position.expand
                else -> {
                    list.scrollToItem(position.item)
                    decisionReceipt = null
                }
            }
        }
    }
    // Notification actions are process-local capabilities. Do not persist the
    // decoded action or event through rotation, task switching, or saved state.
    val actionLink = remember(start, demo) { if (!demo) feedActionLink(start) else null }
    val answerLink = remember(start, demo) { if (!demo) feedAnswerLink(start) else null }
    var pendingAction by remember(start, demo) { mutableStateOf(actionLink?.action?.name) }
    var pendingAnswer by remember(start, demo) { mutableStateOf(answerLink?.index) }
    var pendingEvent by remember(start, demo) {
        mutableStateOf((actionLink?.token ?: answerLink?.token ?: start).takeIf { !demo && it.startsWith("feed-") })
    }
    pendingEvent?.let { token ->
        val snapshots by LocalLive.current.macRequests.snapshots.collectAsState()
        LaunchedEffect(token, stacks, posts, snapshots, openStacks, limit, dragging, filter, pendingAnswer) {
            // Stop following a late arrival when the reader takes over.
            if (dragging || filter != FeedFilter.ALL || replying != null || revealed != null) {
                pendingEvent = null
                return@LaunchedEffect
            }
            val target = feedEventPost(token, posts) ?: return@LaunchedEffect
            if (!model.canReveal(target)) return@LaunchedEffect
            val answer = pendingAnswer
            if (answer != null) {
                if (model.submitQuestionOption(token, answer)) marks.mark(setOf(target.id))
                pendingAnswer = null
                pendingEvent = null
                return@LaunchedEffect
            }
            val requested = pendingAction?.let { name -> FeedAction.entries.firstOrNull { it.name == name } }
            if (requested != null) {
                // Mark only after the reducer accepts the exact live request.
                // A stale notification still opens no authority and remains
                // unread so the user can inspect the current Feed state.
                if (model.submitAction(token, requested)) marks.mark(setOf(target.id))
                pendingAction = null
                pendingEvent = null
                return@LaunchedEffect
            }
            val position = feedEventPosition(stacks, openStacks, target.id)
            when {
                position == null -> pendingEvent = null // muted or already done
                position.stack >= limit -> limit = position.stack + 1
                position.expand != null -> openStacks = openStacks + position.expand
                else -> {
                    list.requestScrollToItem(position.item)
                    pendingEvent = null
                }
            }
        }
    }
    LaunchedEffect(dragging) {
        if (dragging) {
            revealed = null
            focus.clearFocus()
        }
    }
    LaunchedEffect(start) {
        if (start == "feed-new" && demo) {
            withFrameNanos { }
            list.scrollToItem(3)
            model.demoArrivals()
        }
    }
    BackHandler(replying != null || revealed != null) {
        if (revealed != null) revealed = null else {
            focus.clearFocus()
            replying = null
        }
    }

    fun notify(message: String) {
        snack.currentSnackbarData?.dismiss()
        shell.launch { snack.showSnackbar(message) }
    }

    fun submit(post: FeedPost, submission: FeedSubmission) {
        if (post.id in model.pending) return
        // Returning from Rust projection or transport can resume on a worker
        // under the Compose test clock. Clearing Android focus requires Main.
        shell.launch(kotlinx.coroutines.Dispatchers.Main.immediate) {
            if (model.submit(post, submission)) {
                marks.mark(setOf(post.id))
                if (submission is FeedSubmission.Decision && !list.isScrollInProgress &&
                    list.layoutInfo.visibleItemsInfo.any { it.key == "event:${post.id}" }) {
                    decisionReceipt = post.id
                }
                if (replying == post.id) {
                    focus.clearFocus()
                    replying = null
                }
            }
        }
    }

    fun dispatch(post: FeedPost, action: FeedAction) {
        val id = post.id
        revealed = null
        when (action) {
            FeedAction.READ -> marks.mark(setOf(id))
            FeedAction.UNREAD -> marks.unread(id)
            FeedAction.OPEN, FeedAction.ANSWER -> {
                marks.mark(setOf(id))
                val request = post.macRequest
                when {
                    request != null && request.url == null -> notify("Continue on ${post.mac}.")
                    !model.canOpen(post) -> notify("Reconnect to the Mac that posted this event.")
                    request != null -> try {
                        external.openUri(requireNotNull(request.url))
                    } catch (_: IllegalArgumentException) {
                        notify("No app can open this link.")
                    } catch (_: ActivityNotFoundException) {
                        notify("No app can open this link.")
                    }
                    else -> openPost(post)
                }
            }
            FeedAction.DONE -> {
                if (replying == id) replying = null
                marks.archive(id)
                snack.currentSnackbarData?.dismiss()
                shell.launch {
                    if (snack.showSnackbar("Marked as done", actionLabel = "Undo",
                            duration = SnackbarDuration.Short) == SnackbarResult.ActionPerformed) marks.undo(id)
                }
            }
            FeedAction.MUTE -> marks.toggleMute(post.workspaceId)
            FeedAction.COPY -> {
                clipboard.setText(AnnotatedString(post.row.text))
                notify("Copied")
            }
            FeedAction.SHARE -> try {
                context.startActivity(agentShare(post.row.text))
            } catch (_: ActivityNotFoundException) {
                notify("No sharing app available")
            }
            FeedAction.REPLY -> {
                if (replying == id) focus.clearFocus()
                replying = if (replying == id) null else id
            }
            FeedAction.ALLOW, FeedAction.ALWAYS_ALLOW, FeedAction.DENY, FeedAction.ALWAYS_DENY, FeedAction.DECLINE ->
                submit(post, FeedSubmission.Decision(action))
        }
    }

    fun LazyListScope.event(post: FeedPost) {
        item(key = "event:${post.id}") {
            FeedCard(
                post, post.id in marks.read, post.id in model.pending,
                replying == post.id, revealed == post.id, model.replies[post.id].orEmpty(), model.failures[post.id],
                reveal = { revealed = if (it) post.id else null },
                action = { dispatch(post, it) },
                answer = { submit(post, FeedSubmission.Answers(it)) },
                reply = { submit(post, FeedSubmission.Reply(it)) },
                initiallyExpanded = demo && start == "feed-show-more" && post.id == "f-long",
                permissionAnchor = if (positionCommand && post.id == "f-permission") { offset ->
                    val index = list.layoutInfo.visibleItemsInfo.firstOrNull { it.key == "event:${post.id}" }?.index
                    if (index != null && positionCommand) {
                        positionCommand = false
                        list.requestScrollToItem(index, offset)
                    }
                } else null,
            )
        }
    }

    Column(Modifier.fillMaxSize()) {
        Box(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp)) {
            IconButton(onClick = menu, modifier = Modifier.align(Alignment.CenterStart).size(44.dp)
                .background(palette.surface, CircleShape)) {
                Icon(Icons.Outlined.Menu, "Teams", Modifier.size(22.dp))
            }
            Text("Feed", Modifier.align(Alignment.Center), fontWeight = FontWeight.SemiBold, fontSize = 17.sp)
            Box(Modifier.align(Alignment.CenterEnd)) {
                FeedFilterMenu(start == "feed-menu", filter, model, marks) { filter = it }
            }
        }
        Box(Modifier.weight(1f)) {
            PullToRefreshBox(model.refreshing, onRefresh = { shell.launch { model.refresh() } }, modifier = Modifier.fillMaxSize()) {
                LazyColumn(Modifier.fillMaxSize().testTag("feed.list"), state = list) {
                    item(key = "header") {
                        Row(
                            Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(16.dp, 2.dp),
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            FeedFilter.entries.forEach { kind ->
                                Box(Modifier.testTag("feed.chip.${kind.name}").heightIn(min = 44.dp).selectable(
                                    selected = filter == kind, role = Role.Tab, onClick = { filter = kind },
                                ), contentAlignment = Alignment.Center) {
                                    Row(
                                        Modifier.clip(CircleShape)
                                            .background(if (kind == filter) palette.surfaceVariant else Color.Transparent)
                                            .heightIn(min = 36.dp).padding(horizontal = 14.dp, vertical = 6.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                    ) {
                                        Text(kind.title, fontSize = 15.sp, fontWeight = FontWeight.Medium)
                                        if (kind == FeedFilter.NEEDS_YOU && count > 0) {
                                            Spacer(Modifier.width(10.dp))
                                            Box(Modifier.background(palette.onBackground, CircleShape)
                                                .sizeIn(minWidth = 18.dp, minHeight = 18.dp).padding(6.dp, 1.dp),
                                                contentAlignment = Alignment.Center) {
                                                Text(count.toString(), fontWeight = FontWeight.Bold, color = palette.background,
                                                    fontSize = 12.sp, lineHeight = 16.sp)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        model.error?.let { explanation ->
                            Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                                Icon(Icons.Outlined.WarningAmber, null, tint = muted)
                                Text(explanation, Modifier.weight(1f).padding(start = 8.dp), color = muted, fontSize = 13.sp)
                                TextButton(
                                    onClick = { shell.launch { model.retry() } },
                                    modifier = Modifier.testTag("feed.retry"),
                                ) { Text(stringResource(R.string.ios_design_recovery_retry)) }
                                IconButton(onClick = { model.clearError() }) { Icon(Icons.Outlined.Close, "Dismiss") }
                            }
                        }
                    }
                    if (stacks.isEmpty()) {
                        item {
                            Column(Modifier.fillMaxWidth().padding(top = 160.dp, start = 24.dp, end = 24.dp),
                                horizontalAlignment = Alignment.CenterHorizontally,
                                verticalArrangement = Arrangement.spacedBy(if (model.connecting) 10.dp else 6.dp)) {
                                if (model.connecting) {
                                    CmuxSpinner(Modifier.size(24.dp), strokeWidth = 2.dp, role = "connecting")
                                    Text("Connecting to your Mac…", color = muted, fontSize = 15.sp)
                                } else {
                                    val all = filter == FeedFilter.ALL
                                    Icon(if (all) Icons.Outlined.Forum else Icons.Outlined.FilterList, null,
                                        Modifier.padding(bottom = 10.dp).size(28.dp))
                                    Text(if (all) "No events" else "No matching events", fontWeight = FontWeight.SemiBold,
                                        fontSize = 17.sp, lineHeight = 22.sp)
                                    Text(if (all) "Agent updates, questions and finished tasks show up here." else "Try another filter.",
                                        Modifier.widthIn(max = 300.dp), color = muted, textAlign = TextAlign.Center,
                                        fontSize = 15.sp, lineHeight = 20.sp)
                                    if (!all) Button(onClick = { filter = FeedFilter.ALL },
                                        modifier = Modifier.padding(top = 14.dp),
                                        colors = ButtonDefaults.buttonColors(containerColor = palette.onBackground,
                                            contentColor = palette.background)) { Text("Show all") }
                                }
                            }
                        }
                    }
                    for ((head, older) in stacks.take(limit)) {
                        event(head)
                        if (older.isNotEmpty()) {
                            val expanded = head.id in openStacks || older.any { it.id in openStacks }
                            item(key = "fold:${head.id}") {
                                Row(Modifier.fillMaxWidth().testTag("feed.fold.${head.id}").clickable {
                                    openStacks = if (expanded) openStacks - older.map { it.id }.toSet() - head.id
                                        else openStacks + head.id
                                }.padding(start = 68.dp, top = 12.dp, bottom = 12.dp),
                                    verticalAlignment = Alignment.CenterVertically) {
                                    Icon(if (expanded) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore, null, tint = muted)
                                    Text("${older.size} earlier update" + if (older.size == 1) "" else "s", color = muted)
                                }
                            }
                            if (expanded) older.forEach { event(it) }
                        }
                    }
                    if (stacks.size > limit) item(key = "page:$limit") {
                        LaunchedEffect(limit) { limit += 24 }
                        CmuxSpinner(Modifier.size(24.dp))
                    }
                }
            }
            if (unseen.isNotEmpty() && (!atTop || jumping)) {
                FilledTonalButton(onClick = {
                    if (!jumping) shell.launch {
                        jumping = true
                        try { list.animateScrollToItem(0) } finally { jumping = false }
                    }
                }, modifier = Modifier.align(Alignment.TopCenter).testTag("feed.newPill").padding(top = 8.dp)) {
                    Icon(Icons.Outlined.ArrowUpward, null, Modifier.size(17.dp))
                    Text("${unseen.size} new")
                }
            }
            SnackbarHost(snack, Modifier.align(Alignment.BottomCenter))
        }
    }
}
