package dev.cmux.android

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.supervisorScope
import kotlinx.coroutines.withTimeoutOrNull

private data class GroupChoice(
    val target: WorkspaceTabTarget,
    val action: WorkspaceTabOp,
    val destinations: List<WsItem>,
)

private val splitOptions = listOf(
    "right" to "To the Right", "left" to "To the Left", "top" to "Above", "bottom" to "Below",
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun WorkspaceTabGroupPage(
    workspace: WsItem,
    groupId: String,
    connected: Boolean,
    busy: Boolean,
    onBack: () -> Unit,
    onSelect: (WsTab) -> Unit,
    apply: (WorkspaceTabTarget, WorkspaceTabEdit) -> Unit,
    notify: (String) -> Unit,
) {
    val source = workspaceSource()
    val live = LocalLive.current
    val demo = source.demo
    val prefs = LocalPrefs.current
    val colors = MaterialTheme.colorScheme
    val members = workspace.tabs.filter { it.groupId == groupId }
    val member = members.firstOrNull()
    val group = member?.groupState
    val destinations = workspace.moveDestinations(source.rows)
    val editable = connected && !workspace.offline
    val canMove = settingsMenuShown(prefs, "tab.Move")
    var choice by remember(groupId) { mutableStateOf<GroupChoice?>(null) }
    var prompt by remember(groupId) { mutableStateOf<String?>(null) }
    var name by remember(groupId) { mutableStateOf("") }
    val cancel = stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)
    // Partial reconnects can temporarily omit a group. Only pop after a
    // connected list has stayed empty for the same grace period as on iOS.
    LaunchedEffect(groupId, member == null, connected) {
        if (member == null && connected) {
            delay(10_000)
            onBack()
        }
    }
    fun submit(action: WorkspaceTabOp) {
        if (busy || !editable || member == null || choice != null) return
        val target = WorkspaceTabTarget(source.team, workspace, member)
        when (action) {
            WorkspaceTabOp.Close, WorkspaceTabOp.Icon, WorkspaceTabOp.Color, WorkspaceTabOp.Split,
            WorkspaceTabOp.Workspace, WorkspaceTabOp.Rename -> {
                name = group?.name ?: member.group.takeIf { group == null }.orEmpty()
                prompt = null
                choice = GroupChoice(target, action, destinations)
            }
            else -> apply(target, WorkspaceTabEdit(action))
        }
    }
    @Composable fun option(action: WorkspaceTabOp, icon: ImageVector, tag: String = action.name) {
        TabOption(action.title, icon, danger = action == WorkspaceTabOp.Close, enabled = !busy,
            modifier = Modifier.testTag("tabGroup.$tag")) { submit(action) }
    }
    @Composable fun section(label: String) {
        Text(label, Modifier.padding(start = 20.dp, top = 16.dp, bottom = 4.dp),
            style = MaterialTheme.typography.labelLarge, color = colors.onSurfaceVariant)
    }
    Column(Modifier.fillMaxSize().testTag("tabGroup.page")) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            IconButton(onClick = onBack) { Icon(Icons.Default.ChevronLeft, "Back") }
            Text(member?.group ?: "Tab Group", Modifier.weight(1f),
                fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (busy) CircularProgressIndicator(Modifier.padding(12.dp).size(20.dp), strokeWidth = 2.dp)
        }
        LazyColumn(Modifier.fillMaxWidth().weight(1f).navigationBarsPadding().testTag("tabGroup.list"),
            contentPadding = PaddingValues(bottom = 20.dp)) {
            if (member == null) {
                item {
                    section("No Tab Group")
                    Text("This group is no longer in the workspace on ${workspace.mac}.", Modifier.padding(20.dp))
                }
                return@LazyColumn
            }
            item {
                Row(Modifier.padding(horizontal = 20.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Box(Modifier.size(10.dp).background(Color(tabGroupColor(member.groupColor.orEmpty())), CircleShape))
                    member.groupIcon?.let { token ->
                        val symbol = wsIcon(token)
                        when {
                            symbol != null -> Icon(symbol, null, Modifier.size(18.dp))
                            token.startsWith("svg:") || token.startsWith("image:") -> Icon(Icons.Default.Photo, null)
                            else -> Text(token, maxLines = 1)
                        }
                    }
                    val count = if (members.size == 1) "1 tab" else "${members.size} tabs"
                    Text(if (group?.collapsed == true) "$count · Collapsed on ${workspace.mac}" else count,
                        style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                }
            }
            items(members, key = { it.id }) { tab ->
                TabOption(tab.title, workspaceTabIcon(tab.kind), enabled = !busy,
                    modifier = Modifier.testTag("tabGroup.tab.${tab.id}")) { onSelect(tab) }
            }
            if (!editable) return@LazyColumn
            item {
                section("Appearance")
                if (settingsMenuShown(prefs, "tab.Rename")) option(WorkspaceTabOp.Rename, Icons.Default.Edit)
                option(WorkspaceTabOp.Color, Icons.Default.Palette, "color")
                option(WorkspaceTabOp.Icon, Icons.Default.SentimentSatisfied, "icon")
                if (member.groupIcon != null) option(WorkspaceTabOp.RemoveIcon, Icons.Default.Cancel)
                if (group?.collapsed == true) option(WorkspaceTabOp.Expand, Icons.Default.ExpandMore)
                else option(WorkspaceTabOp.Collapse, Icons.Default.ChevronRight)
                HorizontalDivider()
                option(WorkspaceTabOp.NewTab, Icons.Default.Add)
            }
            if (canMove) item {
                section("Move")
                if (demo || group?.moves?.left != null) option(WorkspaceTabOp.Left, Icons.Default.ArrowBack)
                if (demo || group?.moves?.right != null) option(WorkspaceTabOp.Right, Icons.Default.ArrowForward)
                option(WorkspaceTabOp.Split, Icons.Default.Splitscreen, "moveToSplit")
                option(WorkspaceTabOp.Column, Icons.Default.ViewColumn)
                if (destinations.isNotEmpty()) option(WorkspaceTabOp.Workspace, Icons.Default.OpenInNew)
                if (!workspace.isHome) option(WorkspaceTabOp.Promote, Icons.Default.AddBox)
            }
            item {
                HorizontalDivider()
                if (group?.savedId != null) option(WorkspaceTabOp.Unsave, Icons.Default.BookmarkRemove)
                else option(WorkspaceTabOp.Save, Icons.Default.BookmarkBorder)
                option(WorkspaceTabOp.Ungroup, Icons.Default.FolderOff)
                if (settingsMenuShown(prefs, "tab.Close")) option(WorkspaceTabOp.Close, Icons.Default.Close)
            }
        }
    }
    val held = choice ?: return
    fun commit(value: String = "", destination: WsItem? = null) {
        if (choice !== held || busy) return
        choice = null
        apply(held.target, WorkspaceTabEdit(held.action, value, destination))
    }
    when (held.action) {
        WorkspaceTabOp.Rename -> AlertDialog(
            onDismissRequest = { choice = null },
            title = { Text("Rename Tab Group") },
            text = { OutlinedTextField(name, { name = it }, Modifier.testTag("tabGroup.rename.field"),
                placeholder = { Text("Name") }, singleLine = true) },
            confirmButton = { TextButton(onClick = { commit(name.trim()) }, enabled = name.isNotBlank()) { Text("Rename") } },
            dismissButton = { TextButton(onClick = { choice = null }) { Text(cancel) } },
        )
        WorkspaceTabOp.Close -> {
            val closing = held.target.members
            LaunchedEffect(held) {
                val agent = closing.firstNotNullOfOrNull { it.runningAgent }
                if (agent != null) {
                    prompt = "$agent is still working."
                    return@LaunchedEffect
                }
                val programs = try {
                    supervisorScope {
                        val read = async { if (demo) emptyList() else live.tabGroupPrograms(held.target) }
                        val early = withTimeoutOrNull(250) { read.await() }
                        if (early == null) prompt = "Checking what’s running on the Mac…"
                        early ?: read.await()
                    }
                } catch (error: Exception) {
                    choice = null
                    notify(held.action.failure(error))
                    return@LaunchedEffect
                }
                if (programs.isEmpty()) commit() else prompt = "Still running: ${programs.joinToString(", ")}."
            }
            prompt?.let { message ->
                AlertDialog(
                    onDismissRequest = { choice = null },
                    title = { Text(if (closing.size == 1) "Close “${closing.first().title}”?" else "Close ${closing.size} tabs?") },
                    text = { Text(message) },
                    confirmButton = { TextButton(onClick = { commit() }) { Text("Close", color = colors.error) } },
                    dismissButton = { TextButton(onClick = { choice = null }) { Text(cancel) } },
                )
            }
        }
        else -> ModalBottomSheet(onDismissRequest = { choice = null },
            sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(held.action.title.removeSuffix("…"), Modifier.weight(1f), fontWeight = FontWeight.Bold)
                TextButton(onClick = { choice = null }) { Text(cancel) }
            }
            if (held.action == WorkspaceTabOp.Icon) {
                Box(Modifier.padding(horizontal = 16.dp).navigationBarsPadding().imePadding()) {
                    WorkspaceIconChoices(held.target.tab.groupIcon.orEmpty()) { commit(it) }
                }
            } else LazyColumn(Modifier.navigationBarsPadding()) {
                when (held.action) {
                    WorkspaceTabOp.Color -> items(wsSwatches.keys.toList()) { color ->
                        TabOption(color.replaceFirstChar { it.uppercase() },
                            if (color == held.target.tab.groupColor) Icons.Default.Check else Icons.Default.Circle) { commit(color) }
                    }
                    WorkspaceTabOp.Split -> items(splitOptions) { (wire, label) ->
                        TabOption(label, Icons.Default.Splitscreen) { commit(wire) }
                    }
                    WorkspaceTabOp.Workspace -> items(held.destinations, key = { it.id }) { target ->
                        TabOption(target.name, Icons.Default.Folder) { commit(destination = target) }
                    }
                    else -> Unit
                }
            }
        }
    }
}
