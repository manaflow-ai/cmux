package dev.cmux.android

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import uniffi.cmux_mobile_link_ffi.ClosedTabPlace
import uniffi.cmux_mobile_link_ffi.closeLandingTab
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeoutOrNull
import java.util.UUID

internal val LocalTabCanZoomOut = staticCompositionLocalOf<MutableState<Boolean>?> { null }
internal val LocalOpenAgentTab = staticCompositionLocalOf<((AgentConfig) -> Unit)?> { null }
internal val LocalNewAgentSettings = staticCompositionLocalOf<AgentConfig?> { null }
internal val LocalAgentTabBound = staticCompositionLocalOf<((String) -> Unit)?> { null }
internal val LocalWorkspaceTab = staticCompositionLocalOf<WsTab?> { null }
internal data class ShellRestart(val busy: Boolean, val restart: () -> Unit)
internal val LocalShellRestart = compositionLocalOf<ShellRestart?> { null }

internal fun WsItem.reorderTab(id: String, to: String): WsItem {
    val fromIndex = tabs.indexOfFirst { it.id == id }
    val toIndex = tabs.indexOfFirst { it.id == to }
    if (fromIndex < 0 || toIndex < 0 || fromIndex == toIndex) return this
    val ordered = tabs.toMutableList()
    ordered.add(toIndex, ordered.removeAt(fromIndex))
    return copy(tabs = ordered)
}

internal fun WsItem.insertingTab(tab: WsTab, after: String? = active): WsItem {
    if (tabs.any { it.id == tab.id }) return this
    val place = tabs.indexOfFirst { it.id == after }
    val ordered = tabs.toMutableList()
    ordered.add(if (place < 0) ordered.size else place + 1, tab)
    return copy(active = tab.id, tabs = ordered)
}

private fun landing(closed: String, before: List<WsTab>, after: List<WsTab>): String? {
    fun places(tabs: List<WsTab>) = tabs.map { ClosedTabPlace(it.id, it.pane) }
    return closeLandingTab(closed, places(before), places(after))
}

/** Session-local draft and viewer state. Scoped to the signed-in team, Mac and workspace. */
internal class WorkspaceLocalTabs(
    val generation: String? = null,
    val session: String? = null,
    val publicId: String? = null,
) {
    val panes = WorkspacePaneMemory()
    val savedGroups = mutableMapOf<String, List<WsTab>>()
    val agents = mutableStateMapOf<String, AgentConfig>()
    val bindings = mutableStateMapOf<String, String>()
    val local = mutableStateOf(emptyList<PhoneTab>())
}

/** A phone-only tab stays next to the same Mac tab across a refresh or reorder.
 * If the anchor closed, append its remaining drafts in their original order. */
internal data class PhoneTab(val tab: WsTab, val after: String?)

internal fun WsItem.withPhoneTabs(local: List<PhoneTab>): List<WsTab> {
    if (local.isEmpty()) return tabs
    val anchors = local.groupBy { it.after }.toMutableMap()
    return buildList {
        fun appendAfter(id: String?) {
            anchors.remove(id)?.forEach { add(it.tab) }
        }
        appendAfter(null)
        tabs.forEach { add(it); appendAfter(it.id) }
        anchors.values.forEach { group -> group.forEach { add(it.tab) } }
    }
}

internal data class TabUpdate(val remote: WsItem, val phone: List<PhoneTab>, val picked: String?)

internal fun WsItem.partitionTabUpdate(next: WsItem): TabUpdate {
    val supplied = tabs.mapTo(hashSetOf()) { it.id }
    val phone = mutableListOf<PhoneTab>()
    val mac = mutableListOf<WsTab>()
    for (tab in next.tabs) {
        if (tab.id !in supplied && tab.surface == null && (tab.kind == "agent" || tab.kind == "screen-sharing")) {
            phone += PhoneTab(tab, mac.lastOrNull()?.id)
        } else mac += tab
    }
    val picked = next.active?.takeIf { id -> phone.any { it.tab.id == id } }
    val remoteActive = if (picked == null) next.active else active?.takeIf { id -> mac.any { it.id == id } }
    return TabUpdate(next.copy(tabs = mac, active = remoteActive), phone, picked)
}

/** A restarted daemon can reuse a numeric surface. Never attach a prior
 * draft, pane history, or tab preview to that new surface. */
internal fun WorkspaceSource.tabMemory(workspace: WsItem): WorkspaceLocalTabs {
    val id = workspace.macId to workspace.id
    val saved = localTabs[id]
    if (saved != null && saved.generation == workspace.generation &&
        saved.session == workspace.session && saved.publicId == workspace.publicId) return saved
    return WorkspaceLocalTabs(workspace.generation, workspace.session, workspace.publicId).also { localTabs[id] = it }
}

private enum class TabPage { Detail, Overview, New, Panes, Group }

@Composable
internal fun WorkspaceTabs(
    workspace: WsItem,
    start: String,
    onBack: () -> Unit,
    onChange: (WsItem) -> Unit,
    toggleList: WorkspaceListToggle? = null,
    content: @Composable (kind: String, tabId: String) -> Unit,
) {
    val demo = LocalDemo.current
    val source = workspaceSource()
    val live = LocalLive.current
    val additions = remember(source, workspace.macId, workspace.id, workspace.generation,
        workspace.session, workspace.publicId) { source.tabMemory(workspace) }
    val agents = additions.agents
    val bindings = additions.bindings
    var local by additions.local
    var picked by remember(additions) { mutableStateOf<String?>(null) }
    val combined = workspace.copy(tabs = workspace.withPhoneTabs(local), active = picked ?: workspace.active)

    // The phone owns Screen Sharing and unsent agent drafts. Keep their IDs out of
    // daemon requests. A started chat joins the Mac's list under its real session ID.
    LaunchedEffect(additions, workspace.tabs, bindings.toMap()) {
        for ((draft, real) in bindings.toMap()) {
            val bound = workspace.tabs.firstOrNull { it.kind == "agent" && (it.agentSession ?: it.id) == real }
                ?: continue
            if (picked == draft) {
                picked = null
                source.rememberTab(workspace.copy(active = bound.id))
            }
            local = local.filterNot { it.tab.id == draft }
            bindings.remove(draft)
            agents.remove(draft)
        }
    }
    fun changed(next: WsItem) {
        if (demo) {
            agents.keys.toList().filter { id -> next.tabs.none { it.id == id } }.forEach { agents.remove(it) }
            return onChange(next)
        }
        val (remote, phone, selection) = workspace.partitionTabUpdate(next)
        val remaining = phone.mapTo(hashSetOf()) { it.tab.id }
        for ((tab) in local) {
            if (tab.id !in remaining) {
                agents.remove(tab.id)
                bindings.remove(tab.id)
            }
        }
        local = phone
        picked = selection
        if (remote != workspace) onChange(remote)
    }
    key(source, workspace.session, workspace.generation, workspace.publicId) {
        CompositionLocalProvider(LocalTerminalChatMenus provides remember { TerminalChatMenus() }) {
            WorkspaceTabHost(
                combined, start, onBack, ::changed, toggleList,
                configure = { id, choice -> agents[id] = choice },
                content = { kind, tabId ->
                    val bind: ((String) -> Unit)? =
                        if (!demo && kind == "agent" && tabId.startsWith("new-")) {
                            { id ->
                                if (id.isNotBlank() && !id.startsWith("new-") && bindings[tabId] != id) {
                                    bindings[tabId] = id
                                    live.relistWorkspaces(workspace.macId)
                                }
                            }
                        } else null
                    CompositionLocalProvider(
                        LocalNewAgentSettings provides agents[tabId],
                        LocalAgentTabBound provides bind,
                    ) { content(kind, tabId) }
                },
            )
        }
    }
}

@Composable
private fun WorkspaceTabHost(
    workspace: WsItem,
    start: String,
    onBack: () -> Unit,
    onChange: (WsItem) -> Unit,
    toggleList: WorkspaceListToggle?,
    configure: (String, AgentConfig) -> Unit,
    content: @Composable (kind: String, tabId: String) -> Unit,
) {
    val demo = LocalDemo.current
    val prefs = LocalPrefs.current
    val source = workspaceSource()
    val live = LocalLive.current
    val focus = LocalFocusManager.current
    val haptics = LocalHapticFeedback.current
    val keyboard = LocalSoftwareKeyboardController.current
    val pages = rememberSaveableStateHolder()
    val actions = remember(workspace.id) { WorkspaceQuickActions() }
    val dock = remember(workspace.id) { WorkspaceQuickDock() }
    val previewScope = rememberCoroutineScope()
    val previews = rememberWorkspaceTabPreviews(workspace.id)
    val tabs = workspace.tabs
    val ink = MaterialTheme.colorScheme
    val index = tabs.indexOfFirst { it.id == workspace.active }.coerceAtLeast(0)
    val selected = tabs.getOrNull(index)
    var page by rememberSaveable(start) {
        mutableStateOf(when (start.substringBefore(':')) {
            "overview", "group" -> TabPage.Overview
            "panes", "pane" -> TabPage.Panes
            "new-tab" -> TabPage.New
            else -> TabPage.Detail
        })
    }
    var returnPage by rememberSaveable { mutableStateOf(TabPage.Detail) }
    var groupId by rememberSaveable { mutableStateOf("") }
    var tabWrite by remember { mutableStateOf<WorkspaceTabEdit?>(null) }
    val statuses by live.status.collectAsState()
    val connected = demo || statuses[workspace.macId] == LiveStatus.CONNECTED &&
        live.linkedForFeed(source.team, workspace.macId)
    val latest by rememberUpdatedState(workspace)
    var menuId by rememberSaveable { mutableStateOf<String?>(null) }
    var historyOpen by rememberSaveable { mutableStateOf(false) }
    var history by rememberSaveable { mutableStateOf(arrayListOf<String>()) }
    var closing by remember { mutableStateOf(emptySet<String>()) }
    var previous by remember { mutableStateOf(workspace) }
    var moving by remember { mutableStateOf<String?>(null) }
    val snackbar = remember { SnackbarHostState() }

    LaunchedEffect(workspace) {
        val before = previous
        previous = workspace
        val ids = tabs.mapTo(hashSetOf()) { it.id }
        before.tabs.filterNot { it.id in ids }.forEach {
            pages.removeState(it.id)
            previews.forget(it.id)
        }
        if (menuId?.let { it !in ids } == true) menuId = null
        if (closing.isNotEmpty()) closing = closing.intersect(ids)
        val closed = before.active
        if (closed != null && closed !in ids && before.tabs.any { it.id == closed }) {
            if (!closed.startsWith("new-") && !closed.startsWith("local-screen-")) {
                val choice = landing(closed, before.tabs, tabs)
                if (choice != null && choice != workspace.active) onChange(workspace.copy(active = choice))
            }
            if (!closed.startsWith("new-") && closed != moving) snackbar.showSnackbar("Tab closed", duration = SnackbarDuration.Short)
        }
    }
    LaunchedEffect(selected?.id) {
        val id = selected?.id ?: return@LaunchedEffect
        history = ArrayList((listOf(id) + history.filterNot { it == id }).take(60))
    }
    fun dismissKeyboard() {
        focus.clearFocus()
        keyboard?.hide()
    }
    fun back() {
        dismissKeyboard()
        onBack()
    }
    fun navigate(to: TabPage) {
        if (to == TabPage.New) {
            val reason = workspaceNewTabBlockReason(
                workspace, demo = demo, status = if (demo) null else live.status.value[workspace.macId],
            )
            if (reason != null) {
                previewScope.launch { snackbar.showSnackbar(reason) }
                return
            }
        }
        if (to != TabPage.Detail) dock.clear()
        previews.freeze(previewScope)
        dismissKeyboard()
        if (to == TabPage.New || to == TabPage.Group) returnPage = page
        page = to
    }
    fun leave() {
        dismissKeyboard()
        when (page) {
            TabPage.Detail -> back()
            TabPage.New, TabPage.Group -> page = returnPage
            else -> page = TabPage.Detail
        }
    }
    fun select(tab: WsTab) {
        historyOpen = false
        navigate(TabPage.Detail)
        if (selected?.id == tab.id) return
        dock.select(tab.id)
        if (prefs.getBoolean("haptics", true)) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
        onChange(workspace.copy(active = tab.id))
    }
    fun close(group: List<WsTab>) {
        closing = group.mapTo(mutableSetOf()) { it.id }
    }
    fun create(tab: WsTab) {
        navigate(TabPage.Detail)
        onChange(workspace.insertingTab(tab))
    }
    fun menu(tab: WsTab) {
        dismissKeyboard()
        menuId = tab.id
    }
    fun moveTab(tab: WsTab, destination: WsItem?) {
        if (moving != null) return
        moving = tab.id
        previewScope.launch {
            try {
                val name = if (demo) {
                    source.moveDemoTab(workspace, tab, destination).name
                } else {
                    live.moveWorkspaceTab(workspace, tab, destination)
                    live.relistWorkspaces(workspace.macId)
                    destination?.name ?: "a new workspace"
                }
                if (tabs.size == 1) back()
                else snackbar.showSnackbar("Moved ${tab.title} to $name.", duration = SnackbarDuration.Short)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                snackbar.showSnackbar("Couldn't move this tab. Refresh the workspace list and try again.")
            } finally {
                moving = null
            }
        }
    }
    fun renderUpdate(next: WsItem) {
        menuId = null
        if (next != workspace) onChange(next)
    }
    fun notifyTab(message: String) {
        previewScope.launch {
            snackbar.currentSnackbarData?.dismiss()
            snackbar.showSnackbar(message)
        }
    }
    fun applyTabEdit(target: WorkspaceTabTarget, edit: WorkspaceTabEdit) {
        if (tabWrite != null) return
        val held = target.workspace
        if (source.team != target.team || !held.sameDaemonRow(latest) || latest.offline || !connected) {
            notifyTab("Reconnect to this Mac to change its tabs.")
            return
        }
        tabWrite = edit
        previewScope.launch {
            try {
                val next = if (demo) {
                    if (held.tabs != latest.tabs) throw LiveError("stale_tab")
                    source.editDemoGroup(target, edit).also { onChange(it) }
                } else {
                    val opened = live.editWorkspaceTab(target, edit)
                    live.relistWorkspaces(held.macId)
                    if (opened != null) {
                        // A tab created on the Mac is already present in its next list.
                        // Only select it. Feeding it to onChange would create a second tab.
                        val listed = withTimeoutOrNull(15_000) {
                            snapshotFlow { source.rows.firstOrNull { row ->
                                row.sameDaemonRow(held) && row.tabs.any { it.id == opened && it.groupId == target.tab.groupId }
                            } }.first { it != null }
                        } ?: throw LiveError("missing_tab")
                        live.requireWorkspaceTabLink(target.team, held.macId)
                        source.rememberTab(listed.copy(active = opened))
                    }
                    null
                }
                when (edit.action) {
                    WorkspaceTabOp.NewTab -> if (page == TabPage.Group) navigate(TabPage.Detail)
                    WorkspaceTabOp.Close, WorkspaceTabOp.Ungroup, WorkspaceTabOp.Promote, WorkspaceTabOp.Workspace -> {
                        if (next?.tabs?.isEmpty() == true ||
                            (edit.action != WorkspaceTabOp.Ungroup && target.members.size == held.tabs.size)) back()
                        else if (page == TabPage.Group) leave()
                        if (edit.action == WorkspaceTabOp.Promote || edit.action == WorkspaceTabOp.Workspace) {
                            notifyTab("Moved ${target.tab.group} to ${edit.destination?.name ?: "a new workspace"}.")
                        }
                    }
                    else -> Unit
                }
            } catch (error: Exception) {
                if (error is CancellationException) throw error
                if (!demo && live.teamId.value == target.team) live.relistWorkspaces(held.macId)
                notifyTab(edit.action.failure(error))
            } finally {
                tabWrite = null
            }
        }
    }
    fun mutate(ws: WsItem, tab: WsTab, action: WorkspaceTabOp) {
        applyTabEdit(WorkspaceTabTarget(source.team, ws, tab), WorkspaceTabEdit(action))
    }
    val backSwipeState = rememberComposerBackSwipeState()
    ComposerBackSwipeHandler(backSwipeState, enabled = true, onBack = ::leave)
    val pageContent: @Composable (String, String) -> Unit = { kind, tabId ->
        val tab = tabs.find { it.id == tabId }
        CompositionLocalProvider(
            LocalWorkspaceTab provides tab,
            LocalShellRestart provides if (tab?.shellEnded == true && tab.kind == "terminal" && connected &&
                !workspace.offline && !workspace.isHome && (demo || tab.surface != null)) {
                ShellRestart(tabWrite != null) { mutate(workspace, tab, WorkspaceTabOp.Restart) }
            } else null,
            LocalWorkspaceQuickActions provides actions,
            LocalOpenAgentTab provides { config ->
                val id = "new-" + UUID.randomUUID()
                configure(id, config)
                create(WsTab(id, "New Agent Chat", "agent", pane = tab?.pane, panePublicId = tab?.panePublicId))
            },
            LocalWorkspaceTabVisible provides (page == TabPage.Detail && selected?.id == tabId &&
                menuId == null && !historyOpen && closing.isEmpty()),
            LocalBrowserOverview provides { navigate(TabPage.Overview) },
        ) {
            pages.SaveableStateProvider(tabId) {
                content(kind, if (kind == "agent") tab?.agentSession ?: tabId else tabId)
            }
        }
    }
    val toolbar: @Composable () -> Unit = {
        if (selected != null && selected.kind != "screen-sharing") {
            val dark = ink.background.luminance() < .5f
            val scheme = if (!dark && workspaceToolbarDark(selected.kind, dark)) darkColorScheme() else ink
            MaterialTheme(colorScheme = scheme) {
                WorkspaceTabToolbar(
                    workspace, selected, index, ::back, ::select, ::menu,
                    toggleList = toggleList,
                    drawerOpen = menuId != null,
                    onDock = { dock.hover(it?.id) },
                    onHistory = { historyOpen = true },
                    onOverview = { navigate(TabPage.Overview) },
                    onNew = { navigate(TabPage.New) },
                )
            }
        }
    }
    Box(Modifier.composerBackSwipeSurface(backSwipeState).fillMaxSize().background(ink.background)
        .testTag("workspace.tabs.surface")) {
        when (page) {
            TabPage.Detail -> if (selected == null) {
                EmptyWorkspaceTabs(workspace.name, ::back, toggleList) { navigate(TabPage.New) }
            } else {
                val bottom = prefs.getString("devswitch.shell.toolbarPlacement", "top") == "bottom"
                Column(Modifier.fillMaxSize()) {
                    if (!bottom) toolbar()
                    if (workspace.offline) {
                        Text("${workspace.mac} is offline", Modifier.fillMaxWidth()
                            .background(ink.errorContainer).padding(12.dp), color = ink.onErrorContainer)
                    }
                    Box(Modifier.fillMaxWidth().weight(1f)) {
                        val canZoom = remember(selected.id) { mutableStateOf(false) }
                        CompositionLocalProvider(LocalTabCanZoomOut provides canZoom) {
                            WorkspaceSwipeArea(
                                selected, index, tabs,
                                enabled = prefs.getString("devswitch.tabs.contentPaging", "on") != "off",
                                onSelect = ::select, onBack = ::back, modifier = Modifier.fillMaxSize()
                                    .workspaceTabPreview(previews, selected.id,
                                        if (selected.kind in listOf("agent", "terminal", "terminal-chat"))
                                            ({ navigate(TabPage.Overview) }) else null),
                            ) {
                                key(selected.id) { pageContent(selected.kind, selected.id) }
                            }
                        }
                        WorkspaceQuickSlideDeck(dock, tabs, previews, bottom)
                    }
                    if (bottom) toolbar()
                }
            }
            TabPage.Overview -> WorkspaceTabGrid(
                workspace, start.takeIf { it.startsWith("group:") }?.substringAfter(':')?.let { group ->
                    tabs.firstOrNull { it.groupId == group }?.group ?: group
                },
                onSelect = ::select,
                onClose = { close(listOf(it)) },
                onMove = { from, to -> renderUpdate(workspace.reorderTab(from, to)) },
                onMenu = ::menu, onNew = { navigate(TabPage.New) },
                onBack = ::leave,
                onCloseMany = ::close, previews = previews, toggleList = toggleList,
                renderPage = if (demo) pageContent else null,
            )
            TabPage.Group -> WorkspaceTabGroupPage(
                workspace, groupId, connected, tabWrite != null, ::leave, ::select, ::applyTabEdit, ::notifyTab,
            )
            TabPage.Panes -> WorkspacePanePage(
                workspace, ::select, { close(listOf(it)) }, ::menu,
                onNew = { navigate(TabPage.New) }, onBack = ::leave, content = pageContent,
                onChange = ::renderUpdate,
            )
            TabPage.New -> WorkspaceNewTab(workspace, ::leave) { kind, title, url, config ->
                val existing = tabs.find { it.kind == kind }
                if (!demo && existing != null && kind in listOf("screen-sharing", "terminal-chat", "simulator")) {
                    select(existing)
                } else {
                    val id = if (!demo && kind == "screen-sharing") "local-screen-" + workspace.id
                        else "new-" + UUID.randomUUID()
                    if (config != null) configure(id, config)
                    create(WsTab(id, title, kind, url = url, pane = selected?.pane, panePublicId = selected?.panePublicId))
                }
            }
        }
        SnackbarHost(snackbar, modifier = Modifier.align(Alignment.BottomCenter))
    }
    tabs.find { it.id == menuId }?.let { tab ->
        WorkspaceTabActions(workspace, tab, dismiss = { menuId = null },
            update = ::renderUpdate, close = ::close,
            pageActive = page == TabPage.Detail && selected?.id == tab.id,
            quickActions = actions[tab.id],
            destinations = workspace.moveDestinations(source.rows),
            move = { destination -> moveTab(tab, destination) },
            showHistory = { historyOpen = true },
            notify = ::notifyTab, connected = connected,
            showGroup = { groupId = it; navigate(TabPage.Group) }, mutate = ::mutate,
            showOverview = { navigate(TabPage.Overview) },
            newTab = { navigate(TabPage.New) },
        )
    }
    if (historyOpen) WorkspaceTabHistory(tabs, history, ::select) { historyOpen = false }
    val affected = tabs.filter { it.id in closing }
    if (affected.isNotEmpty()) {
        AlertDialog(
            onDismissRequest = { closing = emptySet() },
            title = { Text(if (affected.size == 1) "Close ${affected.first().title}?" else "Close ${affected.size} tabs?") },
            text = { Text("This can stop running programs and agent sessions in these tabs.") },
            confirmButton = {
                TextButton(onClick = {
                    val survivors = tabs.filterNot { it.id in closing }
                    val active = selected?.id?.let { landing(it, tabs, survivors) }
                    closing = emptySet()
                    renderUpdate(workspace.copy(tabs = survivors, active = active))
                }) { Text("Close", color = ink.error) }
            },
            dismissButton = { TextButton(onClick = { closing = emptySet() }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
        )
    }
}

@Composable
private fun EmptyWorkspaceTabs(name: String, back: () -> Unit, toggleList: WorkspaceListToggle?, add: () -> Unit) {
    Column(Modifier.fillMaxSize().padding(16.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Row(Modifier.align(Alignment.Start)) {
            TextButton(onClick = toggleList?.toggle ?: back) { Text(toggleList?.label ?: "Back") }
        }
        Spacer(Modifier.weight(1f))
        Text(name, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
        Text("No tabs open", modifier = Modifier.padding(vertical = 10.dp))
        Button(onClick = add) { Text("New tab") }
        Spacer(Modifier.weight(1f))
    }
}
