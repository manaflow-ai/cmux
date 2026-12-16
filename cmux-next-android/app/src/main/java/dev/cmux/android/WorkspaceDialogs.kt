package dev.cmux.android

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import kotlinx.coroutines.CancellationException

@Composable
private fun WorkspaceOption(
    text: String,
    icon: ImageVector? = null,
    detail: String = "",
    more: Boolean = false,
    destructive: Boolean = false,
    enabled: Boolean = true,
    swatch: Long? = null,
    selected: Boolean = false,
    tag: String? = null,
    click: () -> Unit,
) {
    val palette = MaterialTheme.colorScheme
    val tint = when {
        !enabled -> palette.onSurfaceVariant.copy(alpha = .6f)
        destructive -> palette.error
        else -> palette.onSurface
    }
    Row(
        Modifier.fillMaxWidth().then(if (tag == null) Modifier else Modifier.testTag(tag))
            .clickable(enabled = enabled, role = Role.Button, onClick = click)
            .heightIn(min = 48.dp).padding(horizontal = 18.dp, vertical = 10.dp),
        horizontalArrangement = Arrangement.spacedBy(14.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (swatch != null) Box(Modifier.size(21.dp).clip(CircleShape).background(Color(swatch)))
        else if (icon != null) Icon(icon, null, Modifier.size(21.dp), tint = tint)
        Column(Modifier.weight(1f)) {
            Text(text, color = tint, style = MaterialTheme.typography.bodyLarge)
            if (detail.isNotBlank()) Text(detail, color = palette.onSurfaceVariant,
                style = MaterialTheme.typography.bodySmall, maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
        if (more || selected) Icon(if (more) Icons.Outlined.ChevronRight else Icons.Outlined.Check,
            if (selected) "Selected" else null, Modifier.size(18.dp), tint = palette.onSurfaceVariant)
    }
}

@Composable
private fun WorkspacePrompt(
    title: String,
    label: String,
    original: String,
    groups: List<String>?,
    cancel: () -> Unit,
    save: (String) -> Unit,
) {
    var text by rememberSaveable(original) { mutableStateOf(original) }
    val name = text.trim()
    val duplicate = groups.orEmpty().any { it != original && it.equals(name, true) }
    AlertDialog(
        onDismissRequest = cancel, title = { Text(title) },
        text = {
            OutlinedTextField(text, { text = it }, Modifier.fillMaxWidth(), singleLine = true,
                isError = duplicate, label = { Text(if (groups == null) "Workspace name" else "Group name") },
                supportingText = { if (duplicate) Text("A group with this name already exists.") })
        },
        confirmButton = {
            TextButton({ save(name) }, enabled = name.isNotBlank() && name != original && !duplicate) {
                Text(label)
            }
        },
        dismissButton = { TextButton(cancel) { Text("Cancel") } },
    )
}

// Match WorkspaceCreator.tapStart. Never pick the Mac's home directory
// implicitly. An explicit folder selection still follows the Mac's trust flow.
internal fun workspacePillFolder(rows: List<WsItem>): String? {
    if (rows.none { row -> row.tabs.any { it.kind == "agent" } }) return null
    return rows.asSequence().filterNot { it.offline || it.isHome }.map { it.folder.trim() }.firstOrNull { folder ->
        val parts = folder.split('/').filter { it.isNotEmpty() }
        when {
            parts.isEmpty() || parts == listOf("~") || ".." in parts -> false
            !folder.startsWith("/") -> folder.startsWith("~/")
            parts == listOf("var") || parts == listOf("var", "root") -> false
            parts.first() == "Users" && parts.size <= 2 -> parts.last() == "Shared"
            else -> true
        }
    }
}

private data class WorkspaceConfirmation(
    val title: String,
    val message: String,
    val label: String,
    val action: String,
    val value: String = "",
)

private fun closePrompt(mac: String, action: String, value: String, targets: List<WsItem>): WorkspaceConfirmation {
    val count = targets.size
    val title = if (count == 1) "Close 1 workspace?" else "Close $count workspaces?"
    val preview = targets.take(3).joinToString(", ") { it.name } + if (count > 3) " and ${count - 3} more" else ""
    return WorkspaceConfirmation(title, "This closes $preview on $mac, including all open tabs.",
        if (count == 1) "Close Workspace" else "Close Workspaces", action, value)
}

@Composable
private fun WorkspaceLaunchers(mac: WsMac, preferred: String?, act: (String, String) -> Unit) {
    val demo = LocalDemo.current
    val live = LocalLive.current
    var attempt by remember { mutableIntStateOf(0) }
    var available by remember(mac.id) { mutableStateOf<List<AgentMenuItem>?>(null) }
    var failed by remember(mac.id) { mutableStateOf(false) }
    LaunchedEffect(mac.id, attempt) {
        failed = false
        try {
            available = if (demo) listOf(AgentMenuItem("claude", "Claude Code"), AgentMenuItem("codex", "Codex"))
            else agentMenus(live.agentRequest("_acpmux/harnesses", macId = mac.id), null).map { it.choice }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            failed = true
        }
    }
    when {
        failed -> WorkspaceOption("Retry", Icons.Outlined.Refresh, "Couldn’t load agents on ${mac.name}") { attempt++ }
        available == null -> LinearProgressIndicator(Modifier.fillMaxWidth())
        available.isNullOrEmpty() -> Text("No agents on ${mac.name}", Modifier.padding(18.dp))
        else -> for (option in available.orEmpty().sortedByDescending { it.id == preferred }) {
            WorkspaceOption(option.title, Icons.Outlined.Terminal, if (option.unavailable) "Unavailable" else "In a terminal",
                selected = preferred == option.id, enabled = !option.unavailable) { act("agent-harness", option.id) }
        }
    }
}

@Composable
internal fun WorkspaceDialogs(
    page: String,
    row: WsItem?,
    mac: WsMac?,
    rows: List<WsItem>,
    groups: List<String>,
    dismiss: () -> Unit,
    act: (String, String) -> Unit,
    folders: suspend (String) -> List<String>,
    agent: String? = null,
    folded: Boolean = false,
    groupId: String? = null,
) {
    val prefs = LocalPrefs.current
    val availableMacs = workspaceSource().macs.filter { it.online }
    val group = page.removePrefix("group:").takeIf { page.startsWith("group:") }
    val initial = if (agent != null && page == "create") "agents" else page
    var trail by remember(page, row?.id, mac?.id) { mutableStateOf(listOf(initial)) }
    var confirmation by remember(page, row?.id, mac?.id) { mutableStateOf<WorkspaceConfirmation?>(null) }
    val step = trail.last()
    fun go(next: String) { trail = trail + next }
    fun back() { if (trail.size > 1) trail = trail.dropLast(1) else dismiss() }
    fun shown(key: String) = settingsMenuShown(prefs, "workspaceRow.$key")
    fun send(action: String, value: String = "") = act(action, value)

    if (mac == null || page == "unavailable" || page == "offline" || !mac.online || row?.offline == true) {
        val offline = mac != null && (!mac.online || row?.offline == true)
        AlertDialog(
            onDismissRequest = dismiss,
            title = if (offline) null else ({
                Text(if (mac == null) "Connect your Mac" else "Not connected to ${mac.name}. Reconnecting…")
            }),
            text = {
                when {
                    mac == null -> Text("Pair a Mac to open a workspace.")
                    offline -> WorkspaceMacStartNotice(mac, compact = true)
                    else -> Text("Open cmux on ${mac.name}, then try again.")
                }
            },
            confirmButton = {
                if (mac == null) TextButton({ send("pair") }) { Text("Pair a Mac") }
                else if (!offline) TextButton({ send("retry") }) { Text("Retry") }
            },
            dismissButton = {
                Row {
                    if (row != null) TextButton({ send("mac", row.macId) }) { Text("Show ${row.mac}") }
                    TextButton(dismiss) { Text("Cancel") }
                }
            },
        )
        return
    }
    val members = rows.filterNot { it.isHome }
    val groupRows = members.filter { it.group == group && (groupId == null || it.groupId == groupId) }
    val otherGroups = members.filter { it.group != null && it.group != group }
    val recents = members.map { it.folder }.filter { it.isNotBlank() }.distinct()
    val index = members.indexOfFirst { it.id == row?.id }
    val mode = settingsFolderMode(mac.id, prefs.getString("folderAccess.${mac.id}", null),
        prefs.getBoolean("folderAllowAll", false))
    val bulk = linkedMapOf(
        "others" to "Close Other Workspaces",
        "othersInGroup" to "Close Other Workspaces in Group",
        "below" to "Close Workspaces Below",
        "above" to "Close Workspaces Above",
        "all" to "Close All Workspaces",
    )
    val ask = confirmation ?: if (step == "close" && row != null) {
        WorkspaceConfirmation("Close “${row.name}”?", "Its tabs close on ${mac.name}.", "Close Workspace", "close")
    } else null
    if (ask != null) {
        val cancel = { if (confirmation == null) back() else confirmation = null }
        AlertDialog(
            onDismissRequest = cancel, title = { Text(ask.title) }, text = { Text(ask.message) },
            confirmButton = {
                TextButton({ send(ask.action, ask.value) }) { Text(ask.label, color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = { TextButton(cancel) { Text("Cancel") } },
        )
        return
    }
    when (step) {
        "rename" -> return WorkspacePrompt("Rename Workspace", "Rename", row?.name.orEmpty(), null, ::back) {
            send("rename", it)
        }
        "group-rename" -> return WorkspacePrompt("Rename Group", "Rename", group.orEmpty(), groups, ::back) {
            send("group-rename", it)
        }
        "group-create" -> return WorkspacePrompt("New Workspace Group", "Create", "", groups, ::back) {
            send("group-create", it)
        }
        "browse", "path" -> return WorkspaceFolderDialog(mac, step == "browse", ::back, { send("directory", it) }, folders)
    }
    val title = when (step) {
        "create" -> "New Workspace"
        "agents" -> "New Agent Workspace"
        "agent-folders" -> "New Agent Chat"
        "recent" -> "Open Recent"
        "macs" -> "Mac"
        "placement" -> "New"
        "copy" -> "Copy"
        "group" -> "Move Workspace to Group"
        "group-color" -> "Set Workspace Group Color"
        "group-options", "options" -> "Options"
        "appearance" -> "Appearance"
        "color" -> "Set Workspace Color"
        "icon" -> "Set Icon"
        "move" -> "Move"
        "sort" -> "Sort Workspaces"
        "above" -> "Move Workspace Above"
        "below" -> "Move Workspace Below"
        "merge" -> "Merge Workspace Into"
        "bulk" -> "Close"
        else -> group ?: row?.name ?: "Workspace"
    }
    Dialog(onDismissRequest = ::back) {
        Surface(shape = RoundedCornerShape(24.dp), color = MaterialTheme.colorScheme.surface) {
            Column(Modifier.fillMaxWidth().padding(vertical = 8.dp)) {
                Row(Modifier.padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                    IconButton(onClick = ::back) {
                        if (trail.size > 1) Icon(Icons.Outlined.ChevronLeft, "Back")
                        else Icon(Icons.Outlined.Close, "Cancel")
                    }
                    Column(Modifier.weight(1f)) {
                        Text(title, Modifier.semantics { heading() }, fontWeight = FontWeight.SemiBold,
                            maxLines = 1, overflow = TextOverflow.Ellipsis)
                        val subtitle = if (step == "menu" && !row?.branch.isNullOrBlank()) "${mac.name} · ${row?.branch}"
                            else mac.name
                        Text(subtitle, style = MaterialTheme.typography.bodySmall, maxLines = 1,
                            overflow = TextOverflow.Ellipsis, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
                HorizontalDivider()
                if (step == "icon") {
                    Column(Modifier.weight(1f, fill = false).padding(14.dp)) {
                        WorkspaceIconChoices(row?.icon.orEmpty()) { send("icon", it) }
                    }
                } else key(step) {
                    Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState())) {
                        when (step) {
                            "create" -> {
                                if (recents.isNotEmpty()) WorkspaceOption("New Agent Chat", Icons.Outlined.ChatBubbleOutline,
                                    "In a folder on ${mac.name}", more = true) { go("agent-folders") }
                                WorkspaceOption("New Terminal Workspace", Icons.Outlined.Terminal,
                                    "A shell on ${mac.name}") { send("create", "terminal") }
                                WorkspaceOption("New Agent Workspace", Icons.Outlined.Code,
                                    "In a terminal", more = true) { go("agents") }
                                WorkspaceOption("New Browser Workspace", Icons.Outlined.Language,
                                    "A web page on ${mac.name}") { send("create", "browser") }
                                HorizontalDivider()
                                if (recents.isNotEmpty()) WorkspaceOption("Open Recent", Icons.Outlined.History,
                                    more = true) { go("recent") }
                                if (mode == "deny") {
                                    WorkspaceOption("Open Folder…", Icons.Outlined.CreateNewFolder, "Type a path", tag = "workspaces.openFolder") { go("path") }
                                } else {
                                    WorkspaceOption("Browse Folders…", Icons.Outlined.Folder,
                                        "Any folder on ${mac.name}", tag = "workspaces.browseFolders") { go("browse") }
                                }
                                WorkspaceOption("New Workspace Group…", Icons.Outlined.CreateNewFolder,
                                    "Keep workspaces together") { go("group-create") }
                                if (availableMacs.size > 1) WorkspaceOption("Mac", Icons.Outlined.Computer,
                                    mac.name, more = true) { go("macs") }
                            }
                            "agents" -> WorkspaceLaunchers(mac, agent, act)
                            "agent-folders", "recent" -> for (path in recents) {
                                WorkspaceOption(path.substringAfterLast('/').ifBlank { path }, Icons.Outlined.Folder, path) {
                                    send(if (step == "agent-folders") "agent-directory" else "directory", path)
                                }
                            }
                            "macs" -> for (candidate in availableMacs) {
                                WorkspaceOption(candidate.name, Icons.Outlined.Computer, selected = candidate.id == mac.id) {
                                    send("create-mac", candidate.id)
                                }
                            }
                            "group-color", "color" -> for ((name, hex) in wsSwatches) {
                                val swatch = hex.drop(1).toLong(16) or 0xff000000L
                                WorkspaceOption(name.replaceFirstChar { it.uppercaseChar() }, swatch = swatch,
                                    selected = row?.color == swatch) { send(step, hex) }
                            }
                            "group-options" -> {
                                if (groups.size > 1) WorkspaceOption("Collapse Others") { send("group-collapse-others") }
                                WorkspaceOption("Collapse All Groups") { send("group-collapse-all") }
                                WorkspaceOption("Expand All Groups") { send("group-expand-all") }
                                if (members.any { it.color != null }) WorkspaceOption("Remove All Workspace Colors") {
                                    send("clear-colors")
                                }
                            }
                            page -> if (group != null) {
                                WorkspaceOption("New Workspace in Group", Icons.Outlined.Add) { send("group-new") }
                                if (groupRows.isNotEmpty() || groupId != null || LocalDemo.current) {
                                    WorkspaceOption("Rename Group…", Icons.Outlined.Edit) { go("group-rename") }
                                    WorkspaceOption("Set Workspace Group Color…", Icons.Outlined.Palette) { go("group-color") }
                                    WorkspaceOption(if (folded) "Expand Workspace Group" else "Collapse Workspace Group") {
                                        send("group-toggle", group)
                                    }
                                    WorkspaceOption("Options", Icons.Outlined.MoreHoriz, more = true) { go("group-options") }
                                    WorkspaceOption("Duplicate Workspace Group", Icons.Outlined.ContentCopy) { send("group-duplicate") }
                                    HorizontalDivider()
                                    WorkspaceOption("Ungroup Workspaces", destructive = true) { send("group-ungroup") }
                                    if (groupRows.isNotEmpty()) WorkspaceOption("Close All in Group", destructive = true) {
                                        confirmation = closePrompt(mac.name, "group-close", group, groupRows)
                                    }
                                    if (otherGroups.isNotEmpty()) WorkspaceOption("Close Other Groups", destructive = true) {
                                        confirmation = closePrompt(mac.name, "group-close-others", group, otherGroups)
                                    }
                                }
                                WorkspaceOption("Delete Group", Icons.Outlined.Delete, destructive = true) {
                                    confirmation = WorkspaceConfirmation("Delete “$group”?", "Its workspaces stay open.",
                                        "Delete Group", "group-delete")
                                }
                            } else if (row != null) {
                                WorkspaceRowMenu(row, members, ::shown, ::go, act)
                            }
                            "bulk" -> for ((kind, label) in bulk) {
                                val targets = workspaceBulkTargets(members, index, kind)
                                if (targets.isNotEmpty()) WorkspaceOption(label, destructive = true) {
                                    confirmation = closePrompt(mac.name, "bulk", kind, targets)
                                }
                            }
                            "appearance" -> if (row != null) {
                                WorkspaceOption("Set Workspace Color…", Icons.Outlined.Palette) { go("color") }
                                if (row.color != null) WorkspaceOption("Reset Workspace Color") { send("color") }
                                WorkspaceOption("Set Icon…", Icons.Outlined.GridView) { go("icon") }
                                if (row.icon.isNotEmpty()) WorkspaceOption("Remove Icon") { send("icon") }
                                if (members.any { it.color != null }) WorkspaceOption("Remove All Workspace Colors") {
                                    send("clear-colors")
                                }
                            }
                            "copy" -> row?.publicId?.let { id ->
                                WorkspaceOption("Copy Workspace Link") { send("copy", "cmux://workspace/$id") }
                                WorkspaceOption("Copy Workspace ID") { send("copy", "workspace_id=$id") }
                                WorkspaceOption("Copy Workspace ID and Ref") {
                                    send("copy", "workspace_ref=workspace:$id\nworkspace_id=$id")
                                }
                            }
                            "options" -> if (row != null) {
                                WorkspaceOption(if (row.unread) "Mark Workspace as Read" else "Mark Workspace as Unread") {
                                    send("unread")
                                }
                                WorkspaceOption("Clear Workspace Name") { send("clear-name") }
                            }
                            "group" -> if (row != null) {
                                for (name in groups) {
                                    WorkspaceOption(name, Icons.Outlined.Folder, selected = row.group == name) {
                                        send("group-move", name)
                                    }
                                }
                                WorkspaceOption("Move Workspace to New Group", Icons.Outlined.CreateNewFolder) {
                                    go("group-create")
                                }
                                if (row.group != null) WorkspaceOption("Remove Workspace from Group") { send("group-move") }
                            }
                            "placement" -> for (place in listOf("above", "below", "top", "bottom")) {
                                val edge = place.replaceFirstChar { it.uppercaseChar() }
                                val label = if (place in listOf("above", "below")) edge else "at $edge"
                                WorkspaceOption("New Workspace $label") { send("placement", place) }
                            }
                            "sort" -> {
                                WorkspaceOption("By Name", Icons.Outlined.SortByAlpha) { send("sort", "name") }
                                WorkspaceOption("By Last Used", Icons.Outlined.History) { send("sort", "lastUsed") }
                                WorkspaceOption("By Directory", Icons.Outlined.Folder) { send("sort", "directory") }
                            }
                            "move" -> {
                                WorkspaceOption("Move Workspace Up", enabled = index > 0) { send("move", "up") }
                                WorkspaceOption("Move Workspace Down", enabled = index < members.lastIndex) { send("move", "down") }
                                WorkspaceOption("Move Workspace Above…", more = true) { go("above") }
                                WorkspaceOption("Move Workspace Below…", more = true) { go("below") }
                                WorkspaceOption("Move Workspace to Top", enabled = index > 0) { send("move", "top") }
                                WorkspaceOption("Move Workspace to Bottom", enabled = index < members.lastIndex) { send("move", "bottom") }
                                WorkspaceOption("Sort Workspaces", more = true) { go("sort") }
                                WorkspaceOption("Merge Workspace Into…", more = true) { go("merge") }
                            }
                            "above", "below", "merge" -> for (target in members) {
                                if (target.id == row?.id || target.offline) continue
                                WorkspaceOption(target.name, wsIcon(target.icon), target.branch) {
                                    if (step == "merge") send("merge", target.id) else send("move", "$step:${target.id}")
                                }
                            }
                        }
                    }
                }
                // Keep the activation target on the pill alone. The options above
                // scroll independently and never inherit this click action.
                if (step == "create") {
                    Button(
                        onClick = {
                            val directory = workspacePillFolder(members)
                            if (directory != null) send("agent-directory", directory)
                            else send("create", "terminal")
                        },
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp).fillMaxWidth()
                            .heightIn(min = 48.dp).testTag("workspaces.new.primary"),
                    ) {
                        Icon(Icons.Outlined.Add, null)
                        Text("New Workspace", Modifier.padding(start = 8.dp))
                    }
                }
            }
        }
    }
}

@Composable
private fun WorkspaceRowMenu(
    row: WsItem,
    members: List<WsItem>,
    shown: (String) -> Boolean,
    go: (String) -> Unit,
    act: (String, String) -> Unit,
) {
    if (shown("tabs")) {
        for (tab in row.tabs) {
            val icon = when (tab.kind) {
                "browser", "stream-browser" -> Icons.Outlined.Language
                "screen-sharing" -> Icons.Outlined.DesktopWindows
                "agent" -> Icons.Outlined.ChatBubbleOutline
                "simulator" -> Icons.Outlined.PhoneIphone
                else -> Icons.Outlined.Terminal
            }
            WorkspaceOption(tab.title, icon) { act("open", tab.id) }
        }
        HorizontalDivider()
    }
    if (row.publicId?.matches(Regex("ws_[A-Za-z0-9_-]+")) == true || LocalDemo.current) {
        if (shown("sendMessage")) WorkspaceOption("Mention in Chief…", Icons.Outlined.Send) { act("chief", row.id) }
        if (row.publicId != null) WorkspaceOption("Copy", Icons.Outlined.ContentCopy, more = true) { go("copy") }
    }
    if (row.isHome) return
    if (shown("arrange")) {
        WorkspaceOption(if (row.pinned) "Unpin Workspace" else "Pin Workspace", Icons.Outlined.PushPin) { act("pin", "") }
        WorkspaceOption("Appearance", Icons.Outlined.Palette, more = true) { go("appearance") }
        WorkspaceOption("Options", Icons.Outlined.MoreHoriz, more = true) { go("options") }
        WorkspaceOption("Group", Icons.Outlined.Folder, more = true) { go("group") }
        if (members.size > 1) WorkspaceOption("Move", Icons.Outlined.SwapVert, more = true) { go("move") }
        HorizontalDivider()
    }
    WorkspaceOption("New", Icons.Outlined.Add, more = true) { go("placement") }
    if (shown("rename")) WorkspaceOption("Rename", Icons.Outlined.Edit) { go("rename") }
    if (shown("duplicate")) {
        WorkspaceOption("Duplicate Workspace", Icons.Outlined.ContentCopy) { act("duplicate", "") }
        if (row.tabs.any { it.kind == "browser" || it.kind == "stream-browser" }) {
            WorkspaceOption("Duplicate Workspace Without Browser Tabs", Icons.Outlined.Terminal) {
                act("duplicate-terminals", "")
            }
        }
    }
    WorkspaceOption("Close Workspace", Icons.Outlined.Close, destructive = true) { go("close") }
    if (shown("bulkClose")) WorkspaceOption("Close", Icons.Outlined.Delete, more = true) { go("bulk") }
}
