package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Layers
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.flow.first

@Composable
internal fun WorkspacesRoute(
    start: String,
    menu: () -> Unit,
    immersive: (Boolean) -> Unit,
    open: (String) -> Unit = {},
    searchRequest: Int = 0,
    content: @Composable (kind: String, tabId: String) -> Unit,
) {
    val source = workspaceSource()
    // Cancel outstanding actions, selection and dialogs when the active team changes.
    key(source.team, source.demo) {
        var scene by rememberSaveable(start) { mutableStateOf(if (source.demo) start else "") }
        WorkspaceMacStartProvider(scene, demoConnected = { scene = "" }) {
            WorkspaceHome(source, start, scene, { scene = "" }, menu, immersive, open, searchRequest, content)
        }
    }
}

@Composable
private fun WorkspaceHome(
    source: WorkspaceSource,
    start: String,
    scene: String,
    clearScene: () -> Unit,
    menu: () -> Unit,
    immersive: (Boolean) -> Unit,
    open: (String) -> Unit,
    searchRequest: Int,
    content: @Composable (kind: String, tabId: String) -> Unit,
) {
    val live = LocalLive.current
    val prefs = LocalPrefs.current
    val demo = source.demo
    val owner = remember(live, source) { WorkspaceDaemon(live) }
    val scope = rememberCoroutineScope()
    val focus = LocalFocusManager.current
    val clipboard = LocalClipboardManager.current
    val noticeHost = remember { SnackbarHostState() }
    val state = rememberLazyListState()
    val team = source.team
    val plan = remember(source) { WorkspacePlan(demo) }
    val immersiveChanged by rememberUpdatedState(immersive)
    DisposableEffect(plan) {
        onDispose {
            plan.close()
            immersiveChanged(false)
        }
    }

    var pending by rememberSaveable(start, team) { mutableStateOf<String?>(start) }
    var readerKey by rememberSaveable(team) { mutableStateOf<String?>(null) }
    var readerOffset by rememberSaveable(team) { mutableIntStateOf(0) }
    var selectedId by rememberSaveable(team) { mutableStateOf<String?>(null) }
    var selectedMacId by rememberSaveable(team) { mutableStateOf<String?>(null) }
    var initialTab by rememberSaveable { mutableStateOf("workspaces") }
    var showingList by rememberSaveable { mutableStateOf(true) }
    var filterId by remember(team) { mutableStateOf(prefs.getString("workspaceMac.$team", null)) }
    var byFolder by remember { mutableStateOf(prefs.getBoolean("workspaceGroupFolder", false)) }
    val folds = source.history.state.folds
    var searching by rememberSaveable { mutableStateOf(start.startsWith("search")) }
    // A wide Search tap reveals the list without rebuilding the open workspace.
    // Consume its focus request once, even if we leave and return to this root.
    var handledSearch by rememberSaveable(team) { mutableIntStateOf(0) }
    var focusSearch by rememberSaveable(team) { mutableStateOf(start.startsWith("search")) }
    var query by rememberSaveable {
        mutableStateOf(when (scene) { "search-empty" -> "nothing found"; "search-results" -> "cmux"; else -> "" })
    }
    var page by remember { mutableStateOf<String?>(null) }
    var subject by remember { mutableStateOf<WsItem?>(null) }
    var dialogMacId by remember { mutableStateOf<String?>(null) }
    var dialogGroup by remember { mutableStateOf<WsSection?>(null) }
    val emptyDemoStart = remember(scene) {
        if (scene == "workspaces-empty") source.rows.mapTo(mutableSetOf()) { it.id } else emptySet()
    }
    var processing by remember { mutableStateOf(false) }
    var alert by remember { mutableStateOf<String?>(null) }
    var creationNotice by remember(scene) { mutableStateOf<CreationNotice?>(null) }
    LaunchedEffect(scene) {
        if (demo && scene == "workspaces-create-lost-link") {
            creationNotice = CreationNotice(workspaceCreationFailure("closed", "demo").reason) { clearScene() }
        }
    }
    var elapsed by remember { mutableLongStateOf(0L) }
    var refreshing by remember { mutableStateOf(false) }
    var sections by remember(source) { mutableStateOf(emptyList<WsSection>()) }
    var planning by remember(source) { mutableStateOf(true) }
    val network by LinkTransport.network.collectAsState()
    val disconnected = if (demo) scene in setOf("workspaces-offline", "workspaces-error") else network == null
    val loading = source.loading || scene in listOf("workspaces-loading", "workspaces-offline", "search-loading", "workspaces-reconnecting",
        "workspaces-starting", "workspaces-restoring")
    val offlinePreview = scene.startsWith("workspaces-offline-")
    val failed = source.failed || scene == "workspaces-error" || scene == "workspace-error"
    val macs = when (scene) {
        "workspaces-no-macs", "workspaces-error", "workspaces-loading", "search-loading" -> emptyList()
        "workspaces-empty" -> source.macs.filter { it.online }
        "workspaces-offline", "workspace-error" -> emptyList()
        "workspaces-offline-macs" -> source.macs.map { it.copy(online = false) }
        "workspaces-starting", "workspaces-restoring" -> source.macs.take(1)
        else -> if (offlinePreview) source.macs.take(1).map {
            it.copy(online = false, offlineReason = scene.removePrefix("workspaces-offline-").replace('-', '_'))
        } else source.macs
    }
    val rows = remember(source.rows, scene) {
        when (scene) {
            "workspaces-empty" -> source.rows.filterNot { it.id in emptyDemoStart }
            "workspaces-loading", "workspaces-no-macs", "workspaces-error",
            "search-loading", "workspaces-starting", "workspaces-restoring" -> emptyList()
            "workspaces-offline", "workspace-error" -> emptyList()
            "workspaces-offline-macs" -> source.rows.map { it.copy(offline = true, waiting = false, unread = false, busy = false) }
            "group" -> WorkspaceDemo.withTabGroup(source.rows)
            "overview" -> if (demo) source.rows.map(WorkspaceDemo::overviewItem) else source.rows
            "workspace-empty" -> source.rows.mapIndexed { i, row ->
                if (i == 0) row.copy(tabs = emptyList(), active = null) else row
            }
            else -> if (offlinePreview) emptyList() else source.rows
        }
    }
    val sidebar by live.sidebar.collectAsState()
    val personal by live.personal.collectAsState()
    val selectedMac = macs.find { it.id == filterId }
    LaunchedEffect(selectedMac?.id, selectedMac?.online, source) {
        if (!demo && selectedMac?.online == true) live.selectMac(selectedMac.id)
    }
    val knownEmpty = rows.isEmpty() && if (selectedMac != null) selectedMac.id in source.knownMacs
        else macs.isNotEmpty() && macs.all { it.id in source.knownMacs }
    val target = selectedMac ?: macs.find { it.id == source.preferredMac } ?: macs.find { it.online } ?: macs.firstOrNull()
    val selected = rows.find { it.id == selectedId && it.macId == selectedMacId }?.let { row ->
        val id = source.selectedTabs[row.macId to row.id]
        val active = id?.takeIf { chosen -> row.tabs.any { it.id == chosen } } ?: row.active
        val tabs = row.tabs.map { tab ->
            if (tab.kind == "browser" && source.macBrowserTabs[row.browserKey(tab.id)] == true)
                tab.copy(kind = "stream-browser") else tab
        }
        row.copy(tabs = tabs, active = active)
    }
    val current by rememberUpdatedState(selected)
    val filteredRows = remember(rows, query) {
        if (query.isBlank()) rows else rows.filter { it.matchesQuery(query) }
    }
    val offline = remember(filteredRows, selectedMac, macs, query, loading, failed) {
        if (filteredRows.isEmpty() && (loading || failed)) emptyMap()
        else macs.filter { !it.online && (selectedMac == null || selectedMac == it) }
            .associateWith { mac -> filteredRows.filter { it.macId == mac.id } }
            .filterValues { query.isBlank() || it.isNotEmpty() }
    }
    LaunchedEffect(filteredRows, selectedMac, folds, byFolder, source.groups, source, sidebar, personal, macs, query) {
        planning = true
        try {
            val (docs, personalDocs) = withContext(Dispatchers.Default) {
                val online = macs.filter { it.online }.mapTo(mutableSetOf()) { it.id }
                if (query.isNotBlank()) online.retainAll(filteredRows.map { it.macId }.toSet())
                val personalDocs = personal.mapValues { it.value.toString().toByteArray() }
                val docs = sidebar.filterKeys { it in online }.mapValues { it.value.toString().toByteArray() }
                docs to personalDocs
            }
            val visible = plan.sections(filteredRows.filterNot { it.offline }, selectedMac?.id, folds, docs, personalDocs)
            source.history.learn(visible)
            val next = arrangeWorkspaceSections(visible, byFolder, source.groups.takeIf { query.isBlank() }.orEmpty())
            if (sections.isNotEmpty() && prefs.getString("devswitch.workspaces.fastScrollHold", "off") != "off") {
                snapshotFlow { state.isScrollInProgress }.first { !it }
            }
            sections = next
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            alert = "Couldn't load the workspace list. Try refreshing."
        } finally { planning = false }
    }
    LaunchedEffect(loading, rows.isEmpty()) {
        elapsed = 0
        if (loading && rows.isNotEmpty()) {
            delay(WORKSPACE_UPDATE_DELAY)
            elapsed = WORKSPACE_UPDATE_DELAY
        }
    }

    fun search(show: Boolean) {
        searching = show
        focusSearch = show
        if (!show) {
            focus.clearFocus()
            query = ""
            if (scene.startsWith("search")) clearScene()
        }
    }
    fun setFolds(next: Set<String>) = source.history.setFolds(next)
    fun dialog(name: String, row: WsItem?) {
        dialogGroup = null
        dialogMacId = row?.macId ?: target?.id
        // A tap can land while Rust is preparing the next frame. Resolve
        // actions against the current row, keeping the same daemon identity.
        subject = row?.let { shown -> rows.firstOrNull { it.sameDaemonRow(shown) } ?: shown }
        page = name
    }
    fun show(row: WsItem, entry: String = "workspaces") {
        if (row.offline) {
            dialog("offline", row)
            return
        }
        if (!demo && source.preferredMac != row.macId) live.selectMac(row.macId)
        focus.clearFocus()
        source.reads.open(row)
        source.rememberTab(row)
        selectedId = row.id
        selectedMacId = row.macId
        initialTab = entry
        showingList = true
    }
    fun back() {
        selectedId = null
        selectedMacId = null
        initialTab = "workspaces"
        showingList = true
    }
    fun refresh() {
        if (demo) clearScene() else live.refresh()
    }
    fun pull() {
        if (refreshing) return
        refreshing = true
        scope.launch {
            try {
                if (demo) clearScene() else live.pullWorkspaces()
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                noticeHost.showSnackbar("Couldn't refresh workspaces. Try again.")
            } finally {
                refreshing = false
            }
        }
    }
    fun operate(block: suspend () -> Unit) {
        if (processing) return
        processing = true
        scope.launch {
            try { block() }
            catch (e: CancellationException) { throw e }
            catch (e: LiveError) { alert = e.message }
            catch (_: Exception) {
                alert = if (demo) "This action is unavailable in the demo."
                    else "The Mac couldn't complete that action. Check the connection and try again."
            } finally { processing = false }
        }
    }

    suspend fun openBrowser(url: String, background: Boolean): String? {
        val old = current ?: return null
        val origin = old.tabs.firstOrNull { it.id == old.active } ?: return null
        if (old.offline || processing) return null
        val address = StreamWire.remoteAddress(url) ?: terminalMacFileAddress(origin.kind, url) ?: return null
        val stream = address.startsWith("view-source:") || origin.kind == "browser" || origin.kind == "stream-browser" ||
            address.startsWith("file:") && !BrowserUrlPolicy.isHtmlFile(address)
        val kind = if (stream) "stream-browser" else "browser"
        val title = BrowserUrlPolicy.label(address.removePrefix("view-source:"))
        val tab = WsTab("new-${java.util.UUID.randomUUID()}", title, kind,
            pane = origin.pane, url = address)
        val next = old.insertingTab(tab).let { if (background) it.copy(active = old.active) else it }
        if (demo) {
            source.rows = source.rows.map { if (it.macId == old.macId && it.id == old.id) next else it }
            source.rememberTab(next)
            return tab.id
        }
        processing = true
        try {
            val surface = owner.update(old, next) ?: return null
            if (stream) source.macBrowserTabs[old.browserKey(surface)] = true
            if (!background) source.rememberTab(old.copy(active = surface))
            live.relistWorkspaces(old.macId)
            return surface
        } finally {
            processing = false
        }
    }

    fun perform(
        action: String, value: String, row: WsItem?, mac: WsMac?, group: String?,
        groupId: String?, confirmed: List<WsItem>, creationKey: String? = null,
    ) {
        if ((action == "read" || action == "unread") && row != null && mac != null) {
            // A menu read waits for the Mac to come back. Other workspaces
            // and a subsequent Mark as Unread must stay usable meanwhile.
            scope.launch {
                try {
                    val unread = action == "unread"
                    source.reads.mark(row, unread) {
                        if (demo) source.applyDemoAction(action, value, row, mac, group)
                        else {
                            owner.perform(action, row)
                            // Bridge the delay between a successful explicit
                            // Unread and the next list event. Keep newer rows.
                            if (unread) source.rows = source.rows.map {
                                if (it.sameDaemonRow(row)) it.copy(unread = true) else it
                            }
                            live.relistWorkspaces(mac.id)
                        }
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Exception) {
                    alert = if (action == "read") "Couldn't mark this workspace as read."
                        else "Couldn't mark this workspace as unread."
                }
            }
            return
        }
        operate {
            if (mac == null) {
                alert = "Connect a Mac to open a workspace."
                return@operate
            }
            // Match WorkspaceCreator.begin. An explicit choice becomes recent
            // when creation starts and grants no permission to read the folder.
            if (mac.online && (action == "directory" || action == "agent-directory") &&
                workspaceFolderRefusal(value, mac.name) == null
            ) source.history.use(mac.id, value)
            if (demo) {
                source.applyDemoAction(action, value, row, mac, group)?.let { show(it) }
                return@operate
            }
            val closed = mutableListOf<WsItem>()
            val id = try {
                owner.perform(action, row, value, mac.id, group, groupId, creationKey, confirmed) { closed += it }
            } catch (error: WorkspaceCreationFailure) {
                creationNotice = CreationNotice(error.reason, error.retryKey?.let { key ->
                    { perform(action, value, row, mac, group, groupId, confirmed, key) }
                })
                return@operate
            } finally {
                // A bulk close may have succeeded for only some rows. Forget their tabs
                // on the UI thread after the daemon coroutine has finished.
                source.forgetWorkspaces(closed)
            }
            live.relistWorkspaces(mac.id)
            if (id != null) {
                // A reply can beat the list event. Never substitute a similarly named row
                // or a workspace on another Mac.
                val created = withTimeoutOrNull(15_000L) {
                    snapshotFlow { source.rows.firstOrNull {
                        it.macId == mac.id && (it.id == id || it.publicId == id)
                    } }.first { it != null }
                }
                if (created != null) show(created)
                else alert = "The workspace hasn't appeared yet. Refresh the list."
            }
        }
    }

    fun rowAction(action: String, row: WsItem) {
        val mac = macs.singleOrNull { it.id == row.macId }
        when {
            row.offline || mac?.online != true -> dialog("offline", row)
            action == "group" -> dialog("group", row)
            else -> perform(action, "", row, mac, null, null, rows.filter { it.macId == mac.id })
        }
    }

    LaunchedEffect(rows, pending, loading, failed, source) {
        val request = pending
        if (request != null) {
            val matching = if (!demo && request.substringBefore(':') in setOf("agent", "terminal") &&
                request.contains(':') && source.preferredMac != null
            ) {
                // A daemon surface number is only unique on its Mac.
                rows.filter { it.macId == source.preferredMac }
            } else rows
            val row = findWorkspace(matching, request, demo)
            when {
                request.startsWith("workspace-new:") -> {
                    val session = request.substringAfter(':')
                    val origin = macs.firstOrNull { it.id == source.preferredMac } ?: target.takeIf { demo }
                    if (origin == null && loading) return@LaunchedEffect
                    perform("agent-session", session, null, origin, null, null, emptyList())
                }
                request == "workspace-new" || demo && request == "workspace-new-folders-older" -> dialog("create", null)
                demo && request.startsWith("workspace-new-folders") -> dialog("browse", null)
                request == "workspaces-closed" -> alert = "This workspace was closed on the Mac."
                row != null -> show(row, if (request == "group") "group:Development" else request)
                loading -> return@LaunchedEffect
                request.contains(':') -> alert = "This workspace or tab is no longer available."
            }
            pending = null
        } else if (workspaceClosed(selectedMacId, selectedId, rows, loading, failed)) {
            back()
            alert = "This workspace was closed on the Mac."
        }
    }
    val window = LocalConfiguration.current
    val layout = WorkspaceLayout(window.screenWidthDp, window.screenHeightDp, selected, showingList)
    LaunchedEffect(searchRequest, layout.wide) {
        if (layout.wide && searchRequest != handledSearch) {
            handledSearch = searchRequest
            if (searchRequest != 0) {
                showingList = true
                search(true)
            }
        }
    }
    val hideNavigation = layout.immersive || (searching && !layout.wide)
    LaunchedEffect(hideNavigation) { immersiveChanged(hideNavigation) }
    LaunchedEffect(layout.showList, state) {
        if (!layout.showList) return@LaunchedEffect
        snapshotFlow { planning }.first { !it }
        readerKey?.let { key ->
            workspaceReaderIndex(sections, folds, key)?.let { state.requestScrollToItem(it, readerOffset) }
        }
        snapshotFlow {
            val index = state.firstVisibleItemIndex
            val key = state.layoutInfo.visibleItemsInfo.firstOrNull { it.index == index }?.key as? String
            key to state.firstVisibleItemScrollOffset
        }.collect { (key, offset) ->
            if (key != null && key != "message") {
                readerKey = key.takeUnless { state.firstVisibleItemIndex == 0 && offset == 0 }
                readerOffset = offset
            }
        }
    }
    BackHandler(searching && selectedId == null) { search(false) }
    BackHandler(selectedId != null) { back() }

    val notice = workspaceNotice(
        connection = when {
            disconnected -> "Offline"
            scene == "workspaces-reconnecting" -> "Reconnecting…"
            else -> null
        },
        loading = loading || scene == "workspaces-updating", hasRows = rows.isNotEmpty(),
        pulling = refreshing, elapsedMs = if (scene == "workspaces-updating") WORKSPACE_UPDATE_DELAY else elapsed,
    )
    Box(Modifier.fillMaxSize().statusBarsPadding()) {
        val wide = layout.wide
        Row(Modifier.fillMaxSize()) {
            if (layout.showList) {
                Box(if (wide) Modifier.width(layout.listWidth.dp) else Modifier.weight(1f)) {
                    WorkspaceList(
                        // The offline Mac footer can arrive before the first Rust plan. If it
                        // becomes the first lazy item, the keyboard-sized list stays anchored
                        // to it when the online rows arrive above it. Publish both together.
                        state, macs, selectedMac, byFolder, layout, sections,
                        if (planning && sections.isEmpty()) emptyMap() else offline, folds, searching, query,
                        loading || planning, failed, notice, menu,
                        onFilter = { next ->
                            filterId = next?.id
                            prefs.edit().putString("workspaceMac.$team", filterId).apply()
                            if (!demo && next?.online == true) live.selectMac(next.id)
                        },
                        onFolder = { byFolder = it; prefs.edit().putBoolean("workspaceGroupFolder", it).apply() },
                        onSearch = ::search, onQuery = { query = it }, onRefresh = ::refresh,
                        onFold = { id ->
                            val section = sections.firstOrNull { it.id == id }
                            if (section != null) setFolds(folds.withWorkspaceFold(id, !section.isFolded(folds)))
                        },
                        onOpen = { show(source.opening(it)) }, onDialog = { action, row ->
                            if (row != null && (action == "read" || action == "unread")) rowAction(action, row)
                            else dialog(action, row)
                        }, onPair = { open("pair") },
                        onGroup = { section ->
                            dialog("group:${section.group}", section.rows.firstOrNull())
                            dialogGroup = section
                            if (section.macId != null) dialogMacId = section.macId
                        },
                        createTarget = target, knownEmpty = knownEmpty, onAccount = { open("settings-account") },
                        onPull = ::pull, pullReading = refreshing, disconnected = disconnected,
                        focusSearch = focusSearch, onSearchFocused = { focusSearch = false },
                        showsUnread = source.reads::showsUnread,
                    )
                }
            }
            if (layout.showDetail && selected == null) {
                Box(Modifier.weight(1f).fillMaxHeight().testTag("workspaces.detail.empty"),
                    contentAlignment = Alignment.Center) {
                    val available = rows.any { !it.offline }
                    Column(Modifier.padding(horizontal = 20.dp).widthIn(max = 300.dp),
                        horizontalAlignment = Alignment.CenterHorizontally) {
                        Icon(Icons.Outlined.Layers, null, Modifier.size(28.dp), tint = MaterialTheme.colorScheme.onBackground)
                        Text(if (available) "No Workspace Selected" else "Workspaces",
                            Modifier.padding(top = 16.dp), fontWeight = FontWeight.SemiBold, fontSize = 17.sp,
                            lineHeight = 21.sp, textAlign = TextAlign.Center)
                        Text(if (available) "Choose a workspace in the list." else "Workspace tabs will appear here.",
                            Modifier.padding(top = 6.dp), fontSize = 15.sp, lineHeight = 18.sp,
                            textAlign = TextAlign.Center, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
            }
            if (selected != null) {
                Box(Modifier.weight(1f).fillMaxHeight()) {
                    key(selected.macId, selected.id) {
                        CompositionLocalProvider(
                            LocalAgentWorkspace provides selected.id,
                            LocalWorkspaceMac provides selected.macId,
                            LocalWorkspaceAction provides ::rowAction,
                            LocalOpenStreamTab provides { url, background -> openBrowser(url, background) },
                        ) {
                            WorkspaceTabs(selected, initialTab, ::back, onChange = { next ->
                                val old = current
                                if (old != null && next.id == old.id && next.macId == old.macId) {
                                    if (demo) {
                                        source.rows = source.rows.map {
                                            if (it.id == next.id && it.macId == next.macId) next else it
                                        }
                                        if (scene == "workspace-empty" || scene == "group") clearScene()
                                        source.rememberTab(next)
                                    } else if (old.tabs == next.tabs && old.active != next.active) {
                                        // Selecting a tab on the phone must not move focus on the Mac.
                                        source.rememberTab(next)
                                    } else operate {
                                        val reply = workspaceTabUpdate(old, next) { owner.update(old, next) }
                                        if (reply is WorkspaceTabResult.Refused) {
                                            scope.launch {
                                                noticeHost.currentSnackbarData?.dismiss()
                                                noticeHost.showSnackbar(reply.reason)
                                            }
                                            return@operate
                                        }
                                        val createdTab = (reply as WorkspaceTabResult.Applied).surface
                                        if (createdTab != null && next.tabs.any { it.id == next.active && it.kind == "stream-browser" }) {
                                            source.macBrowserTabs[old.browserKey(createdTab)] = true
                                        }
                                        source.rememberTab(next.copy(active = createdTab ?: next.active))
                                        if (next.tabs != old.tabs) live.relistWorkspaces(old.macId)
                                    }
                                }
                            }, toggleList = if (wide) WorkspaceListToggle(showingList) {
                                showingList = !showingList
                            } else null, content = content)
                        }
                    }
                }
            }
        }
        SnackbarHost(noticeHost, Modifier.align(Alignment.TopCenter))
        creationNotice?.let { notice ->
            CreationNoticeCard(notice, Modifier.align(Alignment.TopCenter).statusBarsPadding()) {
                creationNotice = null
            }
        }
        if (processing) LinearProgressIndicator(Modifier.fillMaxWidth().align(Alignment.TopCenter))
    }

    page?.let { name ->
        val row = subject
        val mac = macs.find { it.id == dialogMacId }
        val group = name.removePrefix("group:").takeIf { name.startsWith("group:") }
        // Keep destructive actions limited to the rows shown when the menu opened.
        val forMac = remember(name, row?.id, mac?.id) { rows.filter { it.macId == mac?.id }.workspaceMenuOrder() }
        val groupSections = sections.filter { it.group != null && (it.macId == mac?.id || it.macId == null && demo) }
        val groups = workspaceGroupChoices(forMac, groupSections, source.groups.takeIf { demo })
        val subjectGroup = dialogGroup
        WorkspaceDialogs(
            name, row, mac, forMac, groups, moveToGroup = { choice ->
                page = null
                perform("group-move", choice.name, row, mac, null, choice.id, forMac)
            }, dismiss = { page = null },
            act = { action, value ->
                page = null
                when (action) {
                    "open" -> if (row != null) show(row.copy(active = value.takeIf { it.isNotBlank() } ?: row.active))
                    "copy" -> clipboard.setText(AnnotatedString(value))
                    "chief" -> if (row != null) {
                        if (!demo) live.selectMac(row.macId)
                        source.keepChiefDraft("chief", "[${row.name}](cmux://workspace/${row.publicId ?: row.id}) ", row.macId.takeUnless { demo })
                        open("chief")
                    }
                    "create-mac" -> {
                        if (!demo) live.selectMac(value) else source.preferredMac = value
                        dialogMacId = value
                        page = "create"
                    }
                    "mac" -> {
                        filterId = value
                        prefs.edit().putString("workspaceMac.$team", value).apply()
                        if (!demo) live.selectMac(value)
                    }
                    "retry" -> refresh()
                    "pair" -> open("pair")
                    "group-toggle" -> subjectGroup?.let { section ->
                        setFolds(folds.withWorkspaceFold(section.id, !section.isFolded(folds)))
                    }
                    "group-collapse-all", "group-expand-all", "group-collapse-others" -> {
                        val targets = groupSections.filter { action != "group-collapse-others" || it.id != subjectGroup?.id }
                        setFolds(targets.fold(folds) { currentFolds, section ->
                            currentFolds.withWorkspaceFold(section.id, action != "group-expand-all")
                        })
                    }
                    else -> perform(action, value, row, mac, group, subjectGroup?.groupId, forMac)
                }
            },
            scene = scene,
            folded = subjectGroup?.isFolded(folds) == true,
            groupId = subjectGroup?.groupId,
            createAgentOn = { macId, path ->
                page = null
                val destination = macs.firstOrNull { it.id == macId && it.online }
                perform("agent-directory", path, null, destination, null, null, emptyList())
            },
        )
    }
    alert?.let { message ->
        val dismiss = { alert = null }
        AlertDialog(
            onDismissRequest = dismiss,
            title = { Text("Workspaces") }, text = { Text(message) },
            confirmButton = { TextButton(onClick = dismiss) { Text("OK") } },
        )
    }
}
