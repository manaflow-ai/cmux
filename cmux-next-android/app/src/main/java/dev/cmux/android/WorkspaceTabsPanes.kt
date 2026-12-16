package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import java.net.URI
import java.util.UUID

@Composable
internal fun WorkspacePanePage(
    workspace: WsItem,
    onSelect: (WsTab) -> Unit,
    onClose: (WsTab) -> Unit,
    onMenu: (WsTab) -> Unit,
    onNew: () -> Unit,
    onBack: () -> Unit,
    content: @Composable (kind: String, tabId: String) -> Unit,
    onChange: (WsItem) -> Unit,
) {
    // A restored workspace can reuse pane numbers. A pending question, action or
    // tab selection must stay with the daemon generation that supplied it.
    key(workspace.macId, workspace.id, workspace.session, workspace.generation, workspace.publicId) {
        PaneContents(workspace, onSelect, onClose, onMenu, onNew, onBack, content, onChange)
    }
}

private sealed interface PaneQuestion {
    data class Close(val pane: String, val title: String, val seen: WsItem) : PaneQuestion
    data class Undo(val pending: PendingLayoutUndo? = null) : PaneQuestion
}

@Composable
private fun PaneContents(
    workspace: WsItem,
    onSelect: (WsTab) -> Unit,
    onClose: (WsTab) -> Unit,
    onMenu: (WsTab) -> Unit,
    onNew: () -> Unit,
    onBack: () -> Unit,
    content: @Composable (kind: String, tabId: String) -> Unit,
    onChange: (WsItem) -> Unit,
) {
    val source = workspaceSource()
    val demo = LocalDemo.current
    val live = LocalLive.current
    val scope = rememberCoroutineScope()
    val service = remember(live) { WorkspacePaneDaemon(live) }
    var busy by remember { mutableStateOf(false) }
    var notice by remember { mutableStateOf<String?>(null) }
    val statuses by live.status.collectAsState()
    val connected = demo || statuses[workspace.macId] == LiveStatus.CONNECTED
    val editable = connected && !workspace.offline && !workspace.isHome && !busy
    val prefs = LocalPrefs.current
    val memory = source.localTabs.getValue(workspace.macId to workspace.id).panes
    val view = if (demo) memory.project(workspace) else {
        val rows by LocalLive.current.workspaces.collectAsState()
        remember(workspace, rows) { livePaneView(workspace, rows) }
    }
    val ink = MaterialTheme.colorScheme
    var editing by remember { mutableStateOf<String?>(null) }
    var name by remember { mutableStateOf("") }
    var question by remember { mutableStateOf<PaneQuestion?>(null) }
    var opened by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(opened, workspace.tabs) {
        val id = opened ?: return@LaunchedEffect
        val listed = workspace.tabs.firstOrNull { it.id == id && it.surface != null } ?: return@LaunchedEffect
        opened = null
        val next = workspace.copy(active = listed.id)
        source.rememberTab(next)
        onChange(next)
    }
    val groups = workspace.tabs.groupBy { if (demo) it.demoPane() else it.pane }
    val root = view.root
    val focused = view.focus ?: view.screens.entries.firstOrNull { it.value == view.screen }?.key
    val ids = view.names.keys.toList()
    val canClose = settingsMenuShown(prefs, "tab.Close")
    val canMove = settingsMenuShown(prefs, "tab.Move")
    val depthLimit = demo && ids.size >= 32
    val zoom = if (demo) view.zoomed.singleOrNull() else null
    val preview = zoom?.let { groups[it]?.find { tab -> tab.id in view.shown } }

    fun issue(send: suspend () -> Unit) {
        if (!editable || demo || busy) return
        busy = true
        notice = null
        scope.launch {
            try {
                send()
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: LiveError) {
                notice = when (error.code) {
                    "layout-undo-unavailable" -> "There’s no layout change to undo."
                    "only_tab" -> "This is the pane’s only tab. Split the pane instead."
                    "only_pane" -> "This is the only pane left."
                    "stale_pane", "stale_layout", "stale_workspace", "stale_tab", "stale_split",
                    "layout-undo-stale" -> "The layout changed on the Mac. Check the panes and try again."
                    else -> error.message
                }
            } catch (_: Exception) {
                notice = "Check the connection to your Mac and try again."
            } finally {
                busy = false
                live.relistWorkspaces(workspace.macId)
            }
        }
    }
    fun remote(
        action: String, pane: String, value: String = "", tab: WsTab? = null,
        confirming: PendingLayoutUndo? = null, seen: WsItem = workspace,
    ) {
        issue {
            val result = service.perform(seen, action, pane, value, tab, confirming)
            result.pending?.let { question = PaneQuestion.Undo(it) }
            opened = result.opened
            if (action == "move-pane-to-workspace") notice = "Moved ${view.title(pane)} to a new workspace."
        }
    }
    fun commit(next: PaneView, changed: WsItem = workspace) {
        if (!demo || !editable) return
        memory.edit(workspace, next, changed)
        if (workspace != changed) onChange(changed)
    }
    fun focus(id: String) {
        val shown = groups[id]?.firstOrNull { it.id in view.shown } ?: return
        if (demo && editable && workspace.active != shown.id) onChange(workspace.copy(active = shown.id))
    }
    fun split(id: String, side: String, moved: WsTab? = null) {
        if (!demo) {
            remote(if (moved == null) "split" else "move-split", id, side.lowercase(), moved)
            return
        }
        if (root == null || depthLimit) return
        val newId = generateSequence(1) { it + 1 }.first { it.toString() !in ids }.toString()
        val newPane = PaneNode.Leaf(newId)
        val next = root.replacing { node ->
            if (node !is PaneNode.Leaf || node.id != id) null else {
                val before = side == "Left" || side == "Up"
                PaneNode.Split(side == "Up" || side == "Down",
                    if (before) newPane else node, if (before) node else newPane)
            }
        }
        val tab = moved?.copy(pane = newId)
            ?: WsTab("new-" + UUID.randomUUID(), "zsh", "terminal", pane = newId)
        val updated = if (moved != null) workspace.editTab(tab).copy(active = tab.id)
            else workspace.insertingTab(tab, groups[id]?.lastOrNull()?.id)
        commit(view.copy(root = next, zoomed = emptySet()), updated)
    }
    fun swap(id: String, other: String) {
        if (!demo) return remote("swap", id, other)
        val next = root?.replacing { node ->
            when (node) {
                PaneNode.Leaf(id) -> PaneNode.Leaf(other)
                PaneNode.Leaf(other) -> PaneNode.Leaf(id)
                else -> null
            }
        }
        commit(view.copy(root = next))
    }
    fun changeZoom(id: String) {
        if (!demo) return remote("zoom", id)
        val next = if (zoom == id) emptySet() else setOf(id)
        val active = groups[id]?.firstOrNull { it.id in view.shown }?.id
        commit(view.copy(zoomed = next), workspace.copy(active = active ?: workspace.active))
    }
    if (preview != null && editable) {
        BackHandler { changeZoom(zoom) }
        Column(Modifier.fillMaxSize()) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = { changeZoom(zoom) }) { Icon(Icons.Default.ZoomInMap, "Unzoom Pane") }
                Text(view.title(zoom), Modifier.weight(1f), fontWeight = FontWeight.SemiBold)
                TextButton(onClick = { onSelect(preview) }) { Text("Open Tab") }
            }
            Box(Modifier.fillMaxSize()) { content(preview.kind, preview.id) }
        }
        return
    }
    val directions = listOf("Right", "Down", "Left", "Up")
    Column(Modifier.fillMaxSize().testTag("panes.screen")) {
        Row(Modifier.fillMaxWidth().padding(8.dp), verticalAlignment = Alignment.CenterVertically) {
            IconButton(onClick = onBack) { Icon(Icons.Default.ChevronLeft, "Back") }
            Text("Panes", Modifier.weight(1f), color = ink.onBackground,
                style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
            if (editable) {
                PaneMenu("Layout", "panes.layout") { done ->
                    DropdownMenuItem({ Text("Undo Layout Change") },
                        enabled = if (demo) memory.canUndo(workspace) else focused != null,
                        onClick = {
                            done()
                            if (demo) question = PaneQuestion.Undo()
                            else if (focused != null) remote("undo", focused)
                        })
                    if (view.dividers.isNotEmpty()) {
                        DropdownMenuItem({ Text("Equalize Splits") }, onClick = {
                            done()
                            if (demo) commit(view.copy(root = root?.equalized()))
                            else issue {
                                if (!live.resizePanes(workspace, view)) notice = "The splits are already equal."
                            }
                        })
                    }
                }
                PaneMenu("Add Pane", "panes.add", Icons.Default.Add) { done ->
                    if (focused != null && !depthLimit) {
                        for (side in directions) {
                            DropdownMenuItem({ Text("Split $side") }, onClick = { done(); split(focused, side) })
                        }
                        view.autoSplit?.let { (target, direction) ->
                            DropdownMenuItem({ Text("New Pane") }, onClick = {
                                done()
                                split(target, direction.replaceFirstChar { it.uppercase() })
                            })
                        }
                        DropdownMenuItem({ Text("New Column") }, onClick = {
                            done()
                            if (demo) split(focused, "Right") else remote("new-column", focused)
                        })
                    }
                    DropdownMenuItem({ Text("New Tab") }, onClick = { done(); onNew() })
                }
            }
        }
        if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
        notice?.let { message ->
            Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(message, Modifier.weight(1f), color = ink.onSurfaceVariant)
                IconButton(onClick = { notice = null }) { Icon(Icons.Default.Close, "Dismiss") }
            }
        }
        if (ids.isEmpty()) {
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                Column(horizontalAlignment = Alignment.CenterHorizontally, modifier = Modifier.padding(24.dp)) {
                    if (!demo && (source.loading || statuses[workspace.macId] == LiveStatus.CONNECTING)) {
                        CircularProgressIndicator(Modifier.testTag("panes.loading"))
                        Text("Loading panes from ${workspace.mac}…", Modifier.padding(top = 12.dp))
                    } else {
                        Icon(Icons.Default.Splitscreen, null, Modifier.size(42.dp), tint = ink.onSurfaceVariant)
                        Text("No Panes Yet", Modifier.padding(vertical = 10.dp), fontWeight = FontWeight.Bold)
                        Text("${workspace.mac} hasn’t listed this workspace’s panes.", color = ink.onSurfaceVariant)
                    }
                }
            }
            return@Column
        }
        LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(horizontal = 16.dp, vertical = 10.dp)) {
            if (root is PaneNode.Split) {
                item {
                    Surface(Modifier.fillMaxWidth().height(174.dp), shape = RoundedCornerShape(16.dp), color = ink.surface) {
                        PaneDiagram(root, view, Modifier.testTag("panes.diagram").padding(12.dp).fillMaxSize(),
                            if (demo) ::focus else null)
                    }
                }
            }
            if (view.dividers.isNotEmpty() && connected && !workspace.offline) {
                item { Text("Resize Pane", Modifier.padding(top = 20.dp, bottom = 8.dp), color = ink.onSurfaceVariant) }
                items(view.dividers) { divider ->
                    PaneResize(divider, view, editable) { steps ->
                        if (demo) commit(view.copy(root = root?.replacing {
                            if (it === divider) divider.stepped(steps) else null
                        })) else issue { live.resizePanes(workspace, view, divider, steps) }
                    }
                }
                item { Text("Each step moves the divider by 5%.", Modifier.padding(top = 6.dp),
                    fontSize = 12.sp, color = ink.onSurfaceVariant) }
            }
            items(ids, key = { it }) { id ->
                val tabs = groups[id].orEmpty()
                val title = view.heading(id)
                val neighbours = ids.filter { it != id && (demo || view.screens[it] == view.screens[id]) }
                Row(Modifier.heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(title, Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis,
                        color = ink.onSurfaceVariant)
                    if (id in view.zoomed) PaneBadge("Zoomed")
                    if (id == view.focus) PaneBadge("Focused")
                    if (editable) {
                        PaneMenu("$title Actions", "panes.menu.$id") { done ->
                            if (!depthLimit) for (side in directions) {
                                DropdownMenuItem({ Text("Split $side") }, onClick = { done(); split(id, side) })
                            }
                            if (demo && id != focused) DropdownMenuItem({ Text("Focus Pane") },
                                onClick = { done(); focus(id) })
                            if (neighbours.isNotEmpty()) {
                                DropdownMenuItem({ Text(if (id in view.zoomed) "Unzoom Pane" else "Zoom Pane") },
                                    onClick = { done(); changeZoom(id) })
                                if (demo) for (other in neighbours) {
                                    DropdownMenuItem({ Text("Swap with ${view.title(other)}") },
                                        onClick = { done(); swap(id, other) })
                                } else for (direction in view.swapsFor(id)) {
                                    DropdownMenuItem({ Text("Swap Pane ${direction.replaceFirstChar { it.uppercase() }}") },
                                        onClick = { done(); swap(id, direction) })
                                }
                            }
                            DropdownMenuItem({ Text("Rename Pane…") },
                                onClick = { done(); name = view.customNames[id].orEmpty(); editing = id })
                            if (!demo && canMove && ids.size > 1 && tabs.any { it.surface != null }) {
                                DropdownMenuItem({ Text("Move Pane to New Workspace") },
                                    onClick = { done(); remote("move-pane-to-workspace", id) })
                            }
                            if (neighbours.isNotEmpty() && canClose) DropdownMenuItem({ Text("Close Pane", color = ink.error) },
                                onClick = { done(); question = PaneQuestion.Close(id, title, workspace) })
                        }
                    }
                }
                Surface(Modifier.fillMaxWidth(), shape = RoundedCornerShape(16.dp), color = ink.surface) {
                    Column {
                        if (tabs.isEmpty()) Text("No tabs this phone shows", Modifier.padding(16.dp),
                            color = ink.onSurfaceVariant)
                        for (tab in tabs) key(tab.id) {
                            PaneTabRow(tab, tab.id in view.shown, onSelect, onMenu, editable) { sub, push, done ->
                                val movable = canMove && (demo || tab.surface != null)
                                when (sub) {
                                    "split" -> for (side in directions) DropdownMenuItem({ Text("Split $side") },
                                        onClick = { done(); split(id, side, tab) })
                                    "dock" -> for (side in listOf("Left", "Right", "Top", "Bottom")) {
                                        DropdownMenuItem({ Text(side) },
                                            onClick = { done(); remote("move-dock", id, side.lowercase(), tab) })
                                    }
                                    "move" -> for (other in neighbours) {
                                        DropdownMenuItem({ Text(view.title(other)) }, onClick = {
                                            done()
                                            if (demo) commit(view, workspace.editTab(tab.copy(pane = other)))
                                            else remote("move", other, tab = tab)
                                        })
                                    }
                                    "fork" -> for ((destination, label) in forkChoices) {
                                        DropdownMenuItem({ Text(label) }, onClick = {
                                            done()
                                            issue {
                                                opened = live.forkToPane(workspace, tab, destination)
                                                if (destination == "workspace") notice = "Forked the conversation to a new workspace."
                                            }
                                        })
                                    }
                                    else -> {
                                        if (movable && (view.tabCounts[id] ?: tabs.size) > 1 && !depthLimit) {
                                            DropdownMenuItem({ Text("Move Tab to New Split") }, onClick = { push("split") })
                                        }
                                        if (movable && !demo) {
                                            DropdownMenuItem({ Text("Move Tab to New Column") },
                                                onClick = { done(); remote("move-column", id, tab = tab) })
                                            DropdownMenuItem({ Text("Move Tab to New Dock Column") }, onClick = { push("dock") })
                                        }
                                        if (movable && neighbours.isNotEmpty()) {
                                            DropdownMenuItem({ Text("Move Tab to Pane") }, onClick = { push("move") })
                                        }
                                        if (!demo && tab.kind == "agent" && tab.agentSession != null && tab.surface != null) {
                                            DropdownMenuItem({ Text("Fork Conversation") }, onClick = { push("fork") })
                                        }
                                        if (canClose) DropdownMenuItem({ Text("Close Tab", color = ink.error) },
                                            onClick = { done(); onClose(tab) })
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    editing?.let { id ->
        AlertDialog(onDismissRequest = { editing = null }, title = { Text("Rename Pane") }, text = {
            Column {
                Text("Leave the name empty to clear it.")
                OutlinedTextField(name, { name = it }, singleLine = true,
                    modifier = Modifier.testTag("panes.rename.field"),
                    keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
            }
        }, confirmButton = {
            TextButton(onClick = {
                if (demo) commit(view.copy(names = view.names + (id to name.trim())))
                else if (name.trim() != view.customNames[id]) remote("rename", id, name.trim())
                editing = null
            }) { Text("Rename") }
        }, dismissButton = { TextButton(onClick = { editing = null }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } })
    }
    question?.let { request ->
        PaneConfirmation(request, editable, dismiss = { question = null }) {
            question = null
            when (request) {
                is PaneQuestion.Undo -> {
                    val pending = request.pending
                    if (pending != null) remote("undo", pending.pane, confirming = pending)
                    else if (demo) memory.undo(workspace)?.let(onChange)
                }
                is PaneQuestion.Close -> {
                    if (demo) {
                        val survivors = workspace.tabs.filterNot { it.demoPane() == request.pane }
                        val active = survivors.find { it.id == workspace.active } ?: survivors.firstOrNull()
                        val kept = root?.keep((ids - request.pane).toSet())
                        commit(view.copy(root = kept), workspace.copy(active = active?.id, tabs = survivors))
                    } else remote("close", request.pane, seen = request.seen)
                }
            }
        }
    }
}

@Composable
private fun PaneConfirmation(
    request: PaneQuestion,
    enabled: Boolean,
    dismiss: () -> Unit,
    confirm: () -> Unit,
) {
    val title = when (request) {
        is PaneQuestion.Undo -> "Undo Layout Change?"
        is PaneQuestion.Close -> "Close ${request.title}?"
    }
    val detail = when (request) {
        is PaneQuestion.Undo -> when (val count = request.pending?.closing) {
            null -> "This restores the previous layout and its tabs."
            1 -> "This closes 1 pane on the Mac."
            else -> "This closes $count panes on the Mac."
        }
        is PaneQuestion.Close -> "This closes every tab in this pane, including running programs and agent sessions."
    }
    AlertDialog(
        onDismissRequest = dismiss,
        title = { Text(title) },
        text = { Text(detail) },
        confirmButton = {
            TextButton(enabled = enabled, onClick = confirm) {
                Text(if (request is PaneQuestion.Undo) "Undo" else "Close", color = MaterialTheme.colorScheme.error)
            }
        },
        dismissButton = { TextButton(onClick = dismiss) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
    )
}

private val forkChoices = listOf(
    "right" to "To the Right", "left" to "To the Left", "up" to "Above", "down" to "Below",
    "column" to "In a New Column", "tab" to "In a New Tab", "workspace" to "In a New Workspace",
)

@Composable
private fun PaneMenu(
    title: String,
    tag: String,
    icon: ImageVector = Icons.Default.MoreHoriz,
    actions: @Composable (() -> Unit) -> Unit,
) {
    var open by remember { mutableStateOf(false) }
    Box {
        IconButton(onClick = { open = true }, modifier = Modifier.testTag(tag)) { Icon(icon, title) }
        DropdownMenu(open, onDismissRequest = { open = false }) { actions { open = false } }
    }
}

@Composable
private fun PaneBadge(title: String) {
    val ink = MaterialTheme.colorScheme
    Text(title, Modifier.background(ink.onBackground.copy(alpha = .08f), RoundedCornerShape(10.dp))
        .padding(horizontal = 6.dp, vertical = 2.dp), fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
}

@Composable
private fun PaneResize(split: PaneNode.Split, layout: PaneView, enabled: Boolean, change: (Int) -> Unit) {
    fun side(node: PaneNode): String {
        val ids = node.ids()
        return if (ids.size <= 2) ids.joinToString(", ", transform = layout::title)
        else "${layout.title(ids.first())} and ${ids.size - 1} more"
    }
    val title = side(split.first) + (if (split.vertical) " / " else " | ") + side(split.second)
    val label = if (split.vertical) "Top side" else "Left side"
    Surface(Modifier.fillMaxWidth().padding(vertical = 2.dp)
        .testTag("panes.resize.${split.split ?: split.ids().joinToString("-")}"), shape = RoundedCornerShape(12.dp)) {
        Row(Modifier.padding(start = 14.dp, end = 6.dp, top = 6.dp, bottom = 6.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f).semantics { stateDescription = "${split.percent} percent" }) {
                Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text("$label ${split.percent}%", color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 13.sp)
            }
            IconButton(enabled = enabled && split.canStep(-1), onClick = { change(-1) }) {
                Icon(Icons.Default.Remove, "Decrease $label by 5%")
            }
            IconButton(enabled = enabled && split.canStep(1), onClick = { change(1) }) {
                Icon(Icons.Default.Add, "Increase $label by 5%")
            }
        }
    }
}

@Composable
private fun PaneDiagram(node: PaneNode, layout: PaneView, modifier: Modifier, focus: ((String) -> Unit)?) {
    val ink = MaterialTheme.colorScheme.onBackground
    when (node) {
        is PaneNode.Leaf -> {
            val focused = layout.focus == node.id
            val shape = RoundedCornerShape(6.dp)
            Box(modifier.clip(shape).background(ink.copy(alpha = if (focused) .16f else .07f))
                .border(if (focused) 2.dp else 1.dp, ink.copy(alpha = if (focused) .70f else .15f), shape)
                .then(if (focus != null) Modifier.clickable(role = Role.Button) { focus(node.id) } else Modifier),
                contentAlignment = Alignment.Center) {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(layout.title(node.id), Modifier.padding(4.dp), fontSize = 13.sp,
                        maxLines = 1, overflow = TextOverflow.Ellipsis, color = ink)
                    if (node.id in layout.zoomed) Icon(Icons.Default.ZoomOutMap, "Zoomed", Modifier.size(14.dp))
                }
            }
        }
        is PaneNode.Split -> {
            val share = node.percent.coerceIn(5, 95) / 100f
            if (node.vertical) Column(modifier, verticalArrangement = Arrangement.spacedBy(4.dp)) {
                PaneDiagram(node.first, layout, Modifier.weight(share).fillMaxWidth(), focus)
                PaneDiagram(node.second, layout, Modifier.weight(1f - share).fillMaxWidth(), focus)
            } else Row(modifier, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                PaneDiagram(node.first, layout, Modifier.weight(share).fillMaxHeight(), focus)
                PaneDiagram(node.second, layout, Modifier.weight(1f - share).fillMaxHeight(), focus)
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun PaneTabRow(
    tab: WsTab,
    shown: Boolean,
    open: (WsTab) -> Unit,
    menu: (WsTab) -> Unit,
    editable: Boolean,
    actions: @Composable (String?, (String) -> Unit, () -> Unit) -> Unit,
) {
    val ink = MaterialTheme.colorScheme
    var expanded by remember { mutableStateOf(false) }
    var sub by remember { mutableStateOf<String?>(null) }
    fun done() {
        expanded = false
        sub = null
    }
    Box {
        Row(Modifier.fillMaxWidth().testTag("panes.tab.${tab.id}")
            .combinedClickable(onClick = { open(tab) }, role = Role.Button,
                onLongClick = { expanded = true }, onLongClickLabel = "Tab actions")
            .heightIn(min = 52.dp).padding(start = 16.dp, end = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(workspaceTabIcon(tab.kind), null, Modifier.size(21.dp), tint = ink.onSurfaceVariant)
            Column(Modifier.weight(1f)) {
                Text(tab.title, maxLines = 1, overflow = TextOverflow.Ellipsis)
                tab.url?.let { runCatching { URI(it).host }.getOrNull() }?.let { host ->
                    Text(host, color = ink.onSurfaceVariant, fontSize = 12.sp, maxLines = 1,
                        overflow = TextOverflow.Ellipsis)
                }
            }
            if (shown) Text("Shown", fontSize = 12.sp, color = ink.onSurfaceVariant)
            IconButton(onClick = { expanded = true }) { Icon(Icons.Default.MoreHoriz, "Actions for ${tab.title}") }
        }
        DropdownMenu(expanded, onDismissRequest = ::done) {
            if (sub == null || !editable) {
                DropdownMenuItem({ Text("Open Tab") }, onClick = { done(); open(tab) })
            } else {
                DropdownMenuItem(
                    text = { Text("Back") },
                    leadingIcon = { Icon(Icons.Default.ChevronLeft, null) },
                    onClick = { sub = null },
                )
            }
            if (editable) {
                actions(sub, { sub = it }, ::done)
                if (sub == null) DropdownMenuItem({ Text("More Actions…") }, onClick = { done(); menu(tab) })
            }
        }
    }
}
