package dev.cmux.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.background
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.toggleableState
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

internal class FeedMenuActions(private val scope: CoroutineScope, private val live: LiveSession) {
    private var reading: Job? = null
    private val failed = mutableStateMapOf<FeedMenuAction, FeedMenuRequest>()
    var busy by mutableStateOf(false)
        private set
    val failure: FeedMenuRequest? get() = if (busy) null else failed.values.firstOrNull()

    fun dismiss() { failure?.let { failed.remove(it.action) } }

    fun perform(request: FeedMenuRequest, feed: FeedModel, marks: FeedMarks) {
        if (busy) return
        val retry = failed.remove(request.action) != null
        val remote = request.macs.isNotEmpty()
        if (remote && request.team != live.teamId.value) return
        val snapshot = live.workspaces.value
        val read = request.action == FeedMenuAction.READ
        if (read) {
            marks.markAll(request.localReads(feed.posts, retry))
            // A new Mark All supersedes the previous read. Never block Clear or
            // keep the menu disabled while a linked Mac is reconnecting.
            reading?.cancel()
        }
        if (!remote) return
        if (!read) busy = true
        val job = scope.launch {
            try {
                val remaining = live.updateFeedNotifications(request, snapshot)
                if (live.teamId.value != request.team) return@launch
                if (remaining.isNotEmpty()) failed[request.action] = request.copy(macs = remaining)
                val current = feed.mac
                if (current != null && current in request.macs && current !in remaining &&
                    live.linkedForFeed(request.team, current)) {
                    // Refresh independently so a slow ledger cannot swallow Try Again.
                    scope.launch { if (feed.mac == current) feed.refresh() }
                }
            } finally {
                if (!read) busy = false
            }
        }
        if (read) reading = job
    }
}

internal data class FeedWorkspaceToggle(val id: String, val title: String)

internal fun feedWorkspaceToggles(rows: List<WsItem>, demo: Boolean): List<FeedWorkspaceToggle> {
    // Demo posts use their original title as the key. Renaming a workspace
    // must not change that key. The iOS fixture orders the Studio's rows by recency.
    val sample = if (demo) WorkspaceDemo.items.associateBy { it.macId to it.id } else emptyMap()
    val entries = if (demo && rows === WorkspaceDemo.items) rows.sortedWith(
        compareBy<WsItem> { it.offline }.thenByDescending { it.lastActivityAt }
    ) else rows
    return entries.filterNot { it.isHome }.map { row ->
        val id = sample[row.macId to row.id]?.name ?: "${row.macId}:${row.id}"
        FeedWorkspaceToggle(id, row.name)
    }.distinctBy { it.id }
}

@Composable
internal fun FeedFilterMenu(
    initiallyOpen: Boolean, filter: FeedFilter, model: FeedModel, marks: FeedMarks,
    choose: (FeedFilter) -> Unit,
) {
    val menu = checkNotNull(LocalFeed.current).menu
    var expanded by rememberSaveable { mutableStateOf(initiallyOpen) }
    val palette = MaterialTheme.colorScheme
    IconButton(onClick = { expanded = true },
        modifier = Modifier.testTag("feed.filter").size(44.dp).background(palette.surface, CircleShape)) {
        Icon(Icons.Outlined.FilterList, stringResource(R.string.ios_workspaces_mobile_workspaces_filter), Modifier.size(22.dp))
    }
    DropdownMenu(expanded, { expanded = false }, modifier = Modifier.width(252.dp).heightIn(max = 548.dp),
        shape = RoundedCornerShape(24.dp), containerColor = palette.surface) {
        FeedFilter.entries.forEach { kind ->
            val picked = kind == filter
            DropdownMenuItem(text = { Text(kind.title, fontSize = 16.sp) },
                leadingIcon = { MenuCheck(picked) },
                modifier = Modifier.testTag("feed.filter.${kind.name}").semantics { selected = picked },
                onClick = { expanded = false; choose(kind) })
        }
        HorizontalDivider()
        FeedNotificationRows(model, marks, menu) { expanded = false }
        // Subscribe to the workspace list only while the popup is showing.
        val source = workspaceSource()
        val rows = source.rows
        val toggles = remember(rows, source.demo) { feedWorkspaceToggles(rows, source.demo) }
        if (toggles.isNotEmpty()) {
            HorizontalDivider()
            Text("Workspaces", Modifier.padding(start = 48.dp, top = 10.dp, bottom = 4.dp),
                color = palette.onSurfaceVariant, fontSize = 13.sp)
            for (workspace in toggles) {
                val on = workspace.id !in marks.muted
                DropdownMenuItem(
                    text = { Text(workspace.title, maxLines = 1, overflow = TextOverflow.Ellipsis, fontSize = 16.sp) },
                    leadingIcon = { MenuCheck(on) },
                    modifier = Modifier.testTag("feed.workspace.${workspace.id}").semantics {
                        role = Role.Checkbox
                        toggleableState = ToggleableState(on)
                    },
                    onClick = { expanded = false; marks.toggleMute(workspace.id) },
                )
            }
        }
    }
    menu.failure?.let { request ->
        val clear = request.action == FeedMenuAction.CLEAR
        AlertDialog(
            onDismissRequest = menu::dismiss,
            title = { Text(if (clear) "Couldn't clear notifications" else "Couldn't mark notifications as read") },
            text = {
                Text(if (clear) "Check the connection to your Mac. Trying again also removes notifications received since."
                    else "Check the connection to your Mac. Trying again also marks newer notifications as read.")
            },
            confirmButton = {
                TextButton(onClick = { menu.perform(request, model, marks) },
                    modifier = Modifier.testTag("${request.action.tag}.tryAgain")) { Text("Try Again") }
            },
            dismissButton = { TextButton(onClick = menu::dismiss) { Text(stringResource(android.R.string.cancel)) } },
        )
    }
}

@Composable
private fun MenuCheck(checked: Boolean) {
    if (checked) Icon(Icons.Outlined.Check, null, Modifier.size(18.dp), tint = MaterialTheme.colorScheme.onSurface)
    else Spacer(Modifier.size(18.dp))
}

@Composable
private fun FeedNotificationRows(
    model: FeedModel, marks: FeedMarks, menu: FeedMenuActions, dismiss: () -> Unit,
) {
    val demo = LocalDemo.current
    val live = LocalLive.current
    val team by live.teamId.collectAsState()
    val status by live.status.collectAsState()
    val roster by live.macs.collectAsState()
    val scope = team.orEmpty()
    val linked = if (demo) emptySet() else roster.mapNotNullTo(linkedSetOf()) { mac ->
        mac.id.takeIf { live.linkedForFeed(scope, it) }
    }
    val connected = linked.filterTo(linkedSetOf()) { status[it] == LiveStatus.CONNECTED }
    val hasUnread by remember(model, marks) { derivedStateOf { model.posts.any { it.id !in marks.read } } }
    fun perform(action: FeedMenuAction, macs: Set<String>) {
        dismiss()
        menu.perform(FeedMenuRequest(action, scope, macs), model, marks)
    }
    DropdownMenuItem(
        text = { Text("Mark All Notifications as Read", fontSize = 16.sp) },
        modifier = Modifier.testTag(FeedMenuAction.READ.tag),
        leadingIcon = { Icon(Icons.Outlined.CheckCircle, null, Modifier.size(20.dp)) },
        enabled = !menu.busy && (hasUnread || linked.isNotEmpty()),
        onClick = { perform(FeedMenuAction.READ, linked) },
    )
    if (connected.isNotEmpty()) {
        HorizontalDivider()
        val destructive = MaterialTheme.colorScheme.error
        DropdownMenuItem(
            text = { Text("Clear All Notifications", fontSize = 16.sp, color = destructive) },
            modifier = Modifier.testTag(FeedMenuAction.CLEAR.tag),
            leadingIcon = { Icon(Icons.Outlined.Clear, null, Modifier.size(20.dp), tint = destructive) },
            enabled = !menu.busy,
            onClick = { perform(FeedMenuAction.CLEAR, connected) },
        )
    }
}
