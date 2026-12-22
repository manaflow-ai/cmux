package dev.cmux.android

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.stringResource

internal val LocalWorkspaceAction = compositionLocalOf<((String, WsItem) -> Unit)?> { null }

internal data class WorkspaceRowAction(
    val command: String, val title: String, val icon: ImageVector,
    val spoken: String = title, val submenu: Boolean = false,
)

/** Keep the list's long press, its swipe and the grid's More button on the
 * same read state, including an open on this phone that the Mac hasn't seen. */
@Composable
internal fun workspaceReadAction(unread: Boolean) = if (unread) {
    WorkspaceRowAction("read", stringResource(R.string.ios_workspaces_mobile_workspacegridmenu_markread),
        Icons.Outlined.Drafts, stringResource(R.string.ios_workspaces_mobile_workspacegridmenu_markread_spoken))
} else {
    WorkspaceRowAction("unread", stringResource(R.string.ios_workspaces_mobile_workspacegridmenu_markunread),
        Icons.Outlined.MarkEmailUnread, stringResource(R.string.ios_workspaces_mobile_workspacegridmenu_markunread_spoken))
}

@Composable
internal fun workspaceRowActions(row: WsItem, grid: Boolean): List<WorkspaceRowAction> {
    val source = workspaceSource()
    val canGroup = row.publicId != null || source.demo
    val canArchive = source.demo || LocalLive.current.sidebar.collectAsState().value[row.macId] != null && row.publicId != null
    val unread = source.reads.showsUnread(row)
    val pin = stringResource(if (row.pinnedAnywhere) R.string.ios_workspaces_mobile_workspacegridmenu_unpin
        else R.string.ios_workspaces_mobile_workspacegridmenu_pin)
    val pinSpoken = stringResource(if (row.pinnedAnywhere) R.string.ios_workspaces_mobile_workspacegridmenu_unpin_spoken
        else R.string.ios_workspaces_mobile_workspacegridmenu_pin_spoken)
    val actions = mutableListOf(WorkspaceRowAction(if (row.pinnedAnywhere) "unpin" else "pin",
        if (grid) pin else pinSpoken, Icons.Outlined.PushPin, pinSpoken), workspaceReadAction(unread))
    if (canArchive) {
        val title = stringResource(if (row.archived) R.string.ios_workspaces_mobile_workspacegridmenu_unarchive
            else R.string.ios_workspaces_mobile_workspacegridmenu_archive)
        val spoken = stringResource(if (row.archived) R.string.ios_workspaces_mobile_workspacegridmenu_unarchive_spoken
            else R.string.ios_workspaces_mobile_workspacegridmenu_archive_spoken)
        actions += WorkspaceRowAction("archive", if (grid) title else spoken,
            if (row.archived) Icons.Outlined.Unarchive else Icons.Outlined.Archive, spoken)
    }
    if (canGroup) {
        actions += WorkspaceRowAction("group", stringResource(R.string.ios_workspaces_mobile_workspacegridmenu_movetogroup),
            Icons.Outlined.Folder, stringResource(R.string.ios_workspaces_mobile_workspacegridmenu_movetogroup_spoken),
            submenu = true)
        if (row.group != null) actions += WorkspaceRowAction("group-move",
            stringResource(R.string.ios_workspaces_mobile_workspacegridmenu_removefromgroup), Icons.Outlined.FolderOff,
            stringResource(R.string.ios_workspaces_mobile_workspacegridmenu_removefromgroup_spoken))
    }
    return actions
}

internal data class WorkspaceGroupChoice(val id: String?, val name: String)

/** Preserve the Mac's group identity when two folders have the same name.
 * Empty groups are present in the frame even when no row names them. */
internal fun workspaceGroupChoices(
    rows: List<WsItem>, sections: List<WsSection>, demoNames: List<String>?,
): List<WorkspaceGroupChoice> = buildList {
    for (section in sections) section.group?.let {
        add(WorkspaceGroupChoice(if (demoNames == null) section.groupId else null, it))
    }
    for (row in rows) row.group?.let { add(WorkspaceGroupChoice(row.groupId, it)) }
    for (name in demoNames.orEmpty()) add(WorkspaceGroupChoice(null, name))
}.distinctBy { (id, name) -> id to name.takeIf { id == null } }
