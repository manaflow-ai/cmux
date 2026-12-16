package dev.cmux.android

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.util.UUID

internal val LocalWorkspaceTabVisible = compositionLocalOf { true }
internal class WorkspaceQuickActions {
    private val byTab = mutableStateMapOf<String, List<Pair<String, () -> Unit>>>()
    operator fun get(id: String) = byTab[id].orEmpty()
    fun bind(id: String, actions: List<Pair<String, () -> Unit>>) { byTab[id] = actions }
    fun clear(id: String) { byTab.remove(id) }
}
internal val LocalWorkspaceQuickActions = staticCompositionLocalOf<WorkspaceQuickActions?> { null }

/** Expose this page's commands only while it is mounted. Capture fresh closures
 * without registering replacement actions on every frame of a live transcript. */
@Composable
internal fun WorkspacePageActions(vararg actions: Pair<String, () -> Unit>) =
    WorkspacePageActionList(actions.asList())

/** Dynamic pages can drop all actions while still mounted. Use a single list
 * parameter so Compose keeps the same slots when the number of actions changes. */
@Composable
internal fun WorkspacePageActionList(actions: List<Pair<String, () -> Unit>>) {
    val store = LocalWorkspaceQuickActions.current ?: return
    val id = LocalWorkspaceTab.current?.id ?: return
    val latest by rememberUpdatedState(actions)
    val titles = actions.map { it.first }.distinct()
    DisposableEffect(store, id, titles) {
        store.bind(id, titles.map { title ->
            val invoke: () -> Unit = { latest.firstOrNull { it.first == title }?.second?.invoke() }
            title to invoke
        })
        onDispose { store.clear(id) }
    }
}

internal fun WsItem.editTab(tab: WsTab): WsItem = copy(tabs = tabs.map { if (it.id == tab.id) tab else it })

internal fun WsItem.moveTabToGroup(tab: WsTab, name: String?): WsItem {
    val value = name?.trim()?.ifBlank { null }
    val target = value?.let { title ->
        tabs.firstOrNull { it.pane == tab.pane && it.group == title }
    }
    return editTab(tab.copy(group = value, groupId = target?.groupId, groupColor = target?.groupColor,
        groupIcon = target?.groupIcon))
}

internal fun WsItem.nameTabGroup(member: WsTab, name: String?): WsItem {
    val next = name?.trim()?.ifBlank { null }
    if (member.group == null) return this
    return copy(tabs = tabs.map {
        if (it.pane == member.pane && it.groupId == member.groupId && it.group == member.group) {
            if (next == null) it.copy(group = null, groupId = null, groupColor = null, groupIcon = null)
            else it.copy(group = next)
        } else it
    })
}

@Composable
internal fun TabOption(
    title: String, icon: ImageVector, danger: Boolean = false, enabled: Boolean = true, action: () -> Unit,
) {
    val ink = MaterialTheme.colorScheme
    val color = when {
        !enabled -> ink.onSurfaceVariant.copy(alpha = .6f)
        danger -> ink.error
        else -> ink.onSurface
    }
    Row(
        Modifier.fillMaxWidth().clickable(enabled = enabled, onClick = action)
            .heightIn(min = 50.dp).padding(horizontal = 20.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        Icon(icon, null, Modifier.size(20.dp), tint = color)
        Text(title, fontSize = 16.sp, color = color, modifier = Modifier.weight(1f),
            maxLines = 2, overflow = TextOverflow.Ellipsis)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun WorkspaceTabHistory(tabs: List<WsTab>, history: List<String>, select: (WsTab) -> Unit, dismiss: () -> Unit) {
    val byId = tabs.associateBy { it.id }
    val visits = history.mapNotNull(byId::get)
    ModalBottomSheet(onDismissRequest = dismiss) {
        Text("Tab History", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold,
            modifier = Modifier.padding(horizontal = 20.dp, vertical = 10.dp))
        LazyColumn(Modifier.fillMaxWidth().navigationBarsPadding()) {
            items(visits, key = { it.id }) { tab ->
                TabOption(tab.title, workspaceTabIcon(tab.kind)) { select(tab) }
            }
        }
    }
}

/** The drawer and palette share the same ordered commands. A command that
 * needs a public identifier is absent on Macs that don't supply that field. */
internal enum class TabCommand(val group: Int, val drawer: Boolean = false) {
    Page(0, true), New(1), Overview(1), History(1), Panes(1),
    Copy(2), Rename(3, true), Pin(3, true), Duplicate(3, true),
    Left(4), Right(4), Move(4, true), Promote(4), NewGroup(4, true), AddGroup(4, true), RemoveGroup(4, true),
    RenameGroup(4), Ungroup(4), CloseOthers(5), CloseLeft(5), CloseRight(5), Close(6, true),
}

internal data class TabCommandRow(val command: TabCommand, val title: String, val text: String? = null)

internal fun WsItem.tabCommands(
    tab: WsTab,
    demo: Boolean,
    available: List<String>,
    canRename: Boolean = true,
    canMove: Boolean = true,
    canClose: Boolean = true,
    hasDestinations: Boolean = false,
): List<TabCommandRow> = buildList {
    val at = tabs.indexOfFirst { it.id == tab.id }
    if (at < 0) return@buildList
    fun row(action: TabCommand, title: String, text: String? = null) {
        add(TabCommandRow(action, title, text))
    }
    for (action in available.distinct()) row(TabCommand.Page, action)
    row(TabCommand.New, "New Tab")
    row(TabCommand.Overview, "Tab Overview")
    row(TabCommand.History, "Tab History")
    row(TabCommand.Panes, "Panes")
    val resource = tab.publicId?.takeIf { it.matches(Regex("tab_[a-zA-Z0-9_]+")) }
    val pane = tab.panePublicId?.takeIf { it.matches(Regex("pane_[a-zA-Z0-9_]+")) }
    val workspace = publicId?.takeIf { it.matches(Regex("ws_[a-zA-Z0-9_]+")) }
    if (tab.kind == "agent") {
        tab.agentSession?.takeIf { it.matches(Regex("[a-zA-Z0-9_-]+")) }?.let {
            row(TabCommand.Copy, "Copy Tab Link", "cmux://session/$it")
        }
    } else if (resource != null) row(TabCommand.Copy, "Copy Tab Link", "cmux://tab/$resource")
    if (resource != null) row(TabCommand.Copy, "Copy Tab ID", "surface_id=$resource")
    if (pane != null) {
        row(TabCommand.Copy, "Copy Pane Link", "cmux://pane/$pane")
        row(TabCommand.Copy, "Copy Pane ID", "pane_id=$pane")
    }
    if (resource != null) {
        row(TabCommand.Copy, "Copy IDs", listOfNotNull(
            workspace?.let { "workspace_id=$it" }, pane?.let { "pane_id=$it" }, "surface_id=$resource",
        ).joinToString("\n"))
    }
    if (tab.kind == "terminal" && folder.isNotBlank()) row(TabCommand.Copy, "Copy Directory", folder)
    if (canRename) row(TabCommand.Rename, "Rename Tab…")
    row(TabCommand.Pin, if (tab.pinned) "Unpin Tab" else "Pin Tab")
    if ((tab.kind in listOf("terminal", "browser", "stream-browser") && (demo || tab.surface != null)) ||
        (!demo && tab.kind == "agent" && tab.surface != null && tab.agentSession != null)) {
        row(TabCommand.Duplicate, "Duplicate Tab")
    }
    if (canMove) {
        if (demo || tab.surface != null) {
            if (hasDestinations) row(TabCommand.Move, "Move Tab to Workspace…")
            if (!isHome) row(TabCommand.Promote, "Move Tab to New Workspace")
        }
        if (at > 0) row(TabCommand.Left, "Move Left")
        if (at < tabs.lastIndex) row(TabCommand.Right, "Move Right")
        if (tab.group != null) {
            row(TabCommand.RemoveGroup, "Remove Tab from Group")
            if (demo || tab.groupId != null) {
                row(TabCommand.RenameGroup, "Rename Group…")
                row(TabCommand.Ungroup, "Ungroup")
            }
        } else if (!tab.pinned) {
            row(TabCommand.NewGroup, "New Tab Group…")
            if (tabs.any { it.group != null && it.pane == tab.pane }) row(TabCommand.AddGroup, "Add Tab to Group…")
        }
    }
    if (canClose) {
        val others = tabs.filter { !it.pinned && it.id != tab.id && it.pane == tab.pane }
        if (others.isNotEmpty()) row(TabCommand.CloseOthers, "Close Other Tabs")
        if (tabs.take(at).any { it in others }) row(TabCommand.CloseLeft, "Close Tabs to the Left")
        if (tabs.drop(at + 1).any { it in others }) row(TabCommand.CloseRight, "Close Tabs to the Right")
        row(TabCommand.Close, "Close Tab")
    }
}

internal fun List<TabCommandRow>.drawerRows(kind: String): List<TabCommandRow> =
    filter { it.command.drawer && it.title != "Jump to Top" && !(kind == "agent" && it.command == TabCommand.Duplicate) }

private fun TabCommandRow.icon() = when (command) {
    TabCommand.Page -> when (title) {
        "Paste" -> Icons.Default.ContentPaste
        "Find…", "Find in Chat…" -> Icons.Default.Search
        "Clear" -> Icons.Default.Clear
        "Reload" -> Icons.Default.Refresh
        "Open in Browser" -> Icons.Default.OpenInNew
        "Session Info" -> Icons.Default.Info
        "Agent Edits" -> Icons.Default.Edit
        else -> Icons.Default.ContentCopy
    }
    TabCommand.New -> Icons.Default.Add
    TabCommand.Overview -> Icons.Default.FilterNone
    TabCommand.History -> Icons.Default.History
    TabCommand.Panes -> Icons.Default.Splitscreen
    TabCommand.Copy -> Icons.Default.ContentCopy
    TabCommand.Rename, TabCommand.RenameGroup -> Icons.Default.Edit
    TabCommand.Pin -> Icons.Default.PushPin
    TabCommand.Duplicate -> Icons.Default.ContentCopy
    TabCommand.Move -> Icons.Default.OpenInNew
    TabCommand.Promote -> Icons.Default.Add
    TabCommand.Left -> Icons.Default.ArrowBack
    TabCommand.Right -> Icons.Default.ArrowForward
    TabCommand.NewGroup -> Icons.Default.CreateNewFolder
    TabCommand.AddGroup -> Icons.Default.Folder
    TabCommand.RemoveGroup -> Icons.Default.FolderOpen
    TabCommand.Ungroup -> Icons.Default.FolderOff
    TabCommand.CloseOthers, TabCommand.CloseLeft, TabCommand.CloseRight -> Icons.Default.DeleteOutline
    TabCommand.Close -> Icons.Default.Close
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun WorkspaceTabActions(
    workspace: WsItem,
    tab: WsTab,
    dismiss: () -> Unit,
    update: (WsItem) -> Unit,
    close: (List<WsTab>) -> Unit,
    showHistory: () -> Unit,
    showPanes: () -> Unit,
    showOverview: () -> Unit,
    newTab: () -> Unit,
    pageActive: Boolean,
    quickActions: List<Pair<String, () -> Unit>>,
    destinations: List<WsItem>,
    move: (WsItem?) -> Unit,
) {
    val prefs = LocalPrefs.current
    val clipboard = LocalClipboardManager.current
    val demo = LocalDemo.current
    val tabs = workspace.tabs
    val changeable = !workspace.offline || (!demo && tab.surface == null)
    val position = tabs.indexOf(tab)
    var edit by rememberSaveable(tab.id) { mutableStateOf<TabCommand?>(null) }
    var text by rememberSaveable(tab.id) { mutableStateOf("") }
    var query by rememberSaveable(tab.id) { mutableStateOf("") }
    val mode = prefs.getString("devswitch.tabs.pageMenu", "full")
    var palette by rememberSaveable(tab.id) { mutableStateOf(!prefs.getBoolean("horizontalTabs", true)) }
    val actions = if (pageActive) quickActions.toMap() else emptyMap()
    val all = workspace.tabCommands(tab, demo, actions.keys.toList(),
        settingsMenuShown(prefs, "tab.Rename"), settingsMenuShown(prefs, "tab.Move"), settingsMenuShown(prefs, "tab.Close"),
        hasDestinations = destinations.isNotEmpty())
    val quick = all.filter { it.command == TabCommand.Page }.take(3)
    val visible = when {
        palette -> all.filter { it.title.contains(query.trim(), ignoreCase = true) }
        mode == "page" || mode == "submenu" -> all.filter { it.command == TabCommand.Page }
        mode == "palette" -> all.drawerRows(tab.kind).take(4)
        else -> all.drawerRows(tab.kind)
    }
    val rows = if (palette) visible else visible - quick.toSet()
    fun dispatch(item: TabCommandRow) {
        when (val command = item.command) {
            TabCommand.Page -> { dismiss(); actions[item.title]?.invoke() }
            TabCommand.New -> { dismiss(); newTab() }
            TabCommand.Overview -> { dismiss(); showOverview() }
            TabCommand.History -> { dismiss(); showHistory() }
            TabCommand.Panes -> { dismiss(); showPanes() }
            TabCommand.Copy -> { clipboard.setText(AnnotatedString(requireNotNull(item.text))); dismiss() }
            TabCommand.Rename, TabCommand.NewGroup, TabCommand.AddGroup, TabCommand.RenameGroup -> {
                text = when (command) {
                    TabCommand.Rename -> tab.title
                    TabCommand.RenameGroup -> tab.group.orEmpty()
                    else -> ""
                }
                edit = command
            }
            TabCommand.Pin -> update(workspace.editTab(tab.copy(pinned = !tab.pinned)))
            TabCommand.Duplicate -> {
                val copy = tab.copy(id = "duplicate-" + UUID.randomUUID(), publicId = null,
                    surface = if (demo) null else tab.surface, unread = false)
                update(workspace.insertingTab(copy, tab.id))
            }
            TabCommand.Move -> edit = TabCommand.Move
            TabCommand.Promote -> { dismiss(); move(null) }
            TabCommand.Left -> update(workspace.reorderTab(tab.id, tabs[position - 1].id))
            TabCommand.Right -> update(workspace.reorderTab(tab.id, tabs[position + 1].id))
            TabCommand.RemoveGroup -> update(workspace.moveTabToGroup(tab, null))
            TabCommand.Ungroup -> update(workspace.nameTabGroup(tab, null))
            TabCommand.CloseOthers, TabCommand.CloseLeft, TabCommand.CloseRight, TabCommand.Close -> {
                val affected = when (command) {
                    TabCommand.CloseLeft -> tabs.take(position)
                    TabCommand.CloseRight -> tabs.drop(position + 1)
                    else -> tabs
                }
                dismiss()
                close(if (command == TabCommand.Close) listOf(tab) else
                    affected.filter { it.pane == tab.pane && it.id != tab.id && !it.pinned })
            }
        }
    }
    if (edit != null && edit != TabCommand.AddGroup && edit != TabCommand.Move) {
        AlertDialog(
            onDismissRequest = { edit = null },
            title = { Text(all.find { it.command == edit }?.title?.removeSuffix("…").orEmpty()) },
            text = { OutlinedTextField(text, { text = it }, label = { Text("Name") }, singleLine = true) },
            confirmButton = {
                TextButton(enabled = text.isNotBlank() && changeable, onClick = {
                    update(when (edit) {
                        TabCommand.Rename -> workspace.editTab(tab.copy(title = text.trim()))
                        TabCommand.RenameGroup -> workspace.nameTabGroup(tab, text)
                        else -> workspace.moveTabToGroup(tab, text)
                    })
                }) { Text("Save") }
            },
            dismissButton = { TextButton(onClick = { edit = null }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
        )
        return
    }
    ModalBottomSheet(onDismissRequest = dismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Text(when (edit) {
            TabCommand.Move -> "Move Tab to Workspace"
            TabCommand.AddGroup -> "Add Tab to Group"
            else -> if (palette) "Command Palette" else tab.title
        },
            style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold, maxLines = 2,
            overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(horizontal = 20.dp, vertical = 10.dp))
        LazyColumn(Modifier.fillMaxWidth().navigationBarsPadding().imePadding()) {
            if (edit == TabCommand.Move) {
                if (destinations.isEmpty()) item { Text("No other workspaces on this Mac.", Modifier.padding(20.dp)) }
                items(destinations, key = { it.id }) { destination ->
                    TabOption(destination.name, Icons.Default.Folder, enabled = changeable) {
                        dismiss()
                        move(destination)
                    }
                }
                return@LazyColumn
            }
            if (edit == TabCommand.AddGroup) {
                items(tabs.filter { it.pane == tab.pane }.mapNotNull { it.group }.distinct()) { group ->
                    TabOption(group, Icons.Default.Folder, enabled = changeable) {
                        update(workspace.moveTabToGroup(tab, group))
                    }
                }
                return@LazyColumn
            }
            if (palette) {
                item {
                    OutlinedTextField(query, { query = it }, placeholder = { Text("Search actions") },
                        singleLine = true, modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp))
                    if (rows.isEmpty()) Text("No matching actions", Modifier.padding(20.dp))
                }
            } else {
                item {
                    if (tab.kind == "terminal" && pageActive) TerminalChatMenu(tab.surface ?: tab.id) { dismiss() }
                    if (quick.isNotEmpty()) {
                        Row(Modifier.fillMaxWidth().padding(horizontal = 14.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            quick.forEach { action ->
                                FilledTonalButton(onClick = { dispatch(action) }, modifier = Modifier.weight(1f),
                                    contentPadding = PaddingValues(horizontal = 4.dp, vertical = 8.dp)) {
                                    Text(action.title, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                }
                            }
                        }
                    }
                    val label = when (mode) {
                        "palette" -> "All Actions…"
                        "submenu" -> "More…"
                        else -> "Command Palette…"
                    }
                    TabOption(label, Icons.Default.MoreHoriz) { palette = true }
                }
            }
            items(rows.size) { index ->
                val row = rows[index]
                if (index > 0 && rows[index - 1].command.group != row.command.group) HorizontalDivider()
                TabOption(row.title, row.icon(), danger = row.command.group >= 5,
                    enabled = row.command.group <= 2 || changeable) { dispatch(row) }
            }
        }
    }
}
