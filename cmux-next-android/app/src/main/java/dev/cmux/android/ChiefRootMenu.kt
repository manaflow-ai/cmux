package dev.cmux.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** Only the root offers New Message, other Chiefs, conversations and Mac selection. */
@Composable
internal fun ChiefRootMenu(
    session: ChiefSession,
    conversations: Boolean,
    submenu: (Boolean) -> Unit,
    navigate: (String) -> Unit,
    dismiss: () -> Unit,
) {
    val directory = LocalChiefDirectory.current
    val rows = directory?.inbox?.rows.orEmpty()
    val entries = remember(rows, session.conversationId) { chiefMenuRows(rows, session.conversationId) }
    val conversationsLabel = stringResource(R.string.ios_chief_mobile_chief_tab_conversations)
    if (conversations) {
        DropdownMenuItem(
            text = { Text(conversationsLabel) },
            leadingIcon = { Icon(Icons.Default.ChevronLeft, null) },
            onClick = { submenu(false) },
        )
        HorizontalDivider()
        ChiefMenuEntries(entries.conversations, navigate)
        return
    }
    DropdownMenuItem(
        text = { Text("New Message") },
        leadingIcon = { Icon(Icons.Default.Edit, null) },
        onClick = { navigate("chief-compose") },
    )
    if (entries.others.isNotEmpty()) {
        ChiefMenuHeading(stringResource(R.string.ios_chief_mobile_chief_tab_otherchiefs))
        ChiefMenuEntries(entries.others, navigate)
    }
    if (entries.conversations.isNotEmpty()) {
        DropdownMenuItem(
            text = { Text(conversationsLabel) },
            leadingIcon = { Icon(Icons.Default.Forum, null) },
            trailingIcon = { Icon(Icons.Default.ChevronRight, null) },
            onClick = { submenu(true) },
        )
    }
    val workspaces = workspaceSource()
    val live = LocalLive.current
    if (workspaces.macs.size > 1) {
        ChiefMenuHeading(stringResource(R.string.ios_chief_mobile_chief_tab_chiefon))
        val current = if (session.demo) workspaces.preferredMac else session.macId
        workspaces.macs.forEach { mac ->
            DropdownMenuItem(
                text = {
                    Column {
                        Text(mac.name, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        if (!mac.online) Text(stringResource(R.string.ios_model_mobile_presence_offline),
                            fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                },
                leadingIcon = { Icon(Icons.Default.Computer, null) },
                trailingIcon = { if (mac.id == current) Icon(Icons.Default.Check, "Current Mac") },
                onClick = {
                    dismiss()
                    if (mac.id != current) {
                        if (session.demo) workspaces.preferredMac = mac.id else live.selectMac(mac.id)
                    }
                },
            )
        }
    }
    HorizontalDivider()
}

@Composable
internal fun ChiefMenuHeading(title: String) {
    Text(title, Modifier.padding(horizontal = 16.dp, vertical = 6.dp),
        color = MaterialTheme.colorScheme.onSurfaceVariant, fontWeight = FontWeight.SemiBold, fontSize = 12.sp)
}

@Composable
private fun ChiefMenuEntries(rows: List<HomeConversation>, navigate: (String) -> Unit) {
    if (rows.size <= 6) rows.forEach { ChiefMenuEntry(it, navigate) }
    else {
        // Bound both axes inside the menu's own scrolling column. A large Mac
        // directory should not compose thousands of hidden conversation items.
        LazyColumn(Modifier.size(width = 280.dp, height = 288.dp)) {
            items(rows, key = { it.id }) { ChiefMenuEntry(it, navigate) }
        }
    }
}

@Composable
private fun ChiefMenuEntry(row: HomeConversation, navigate: (String) -> Unit) {
    DropdownMenuItem(
        modifier = Modifier.testTag("chief.menu.row." + row.id),
        text = {
            Column(Modifier.widthIn(max = 212.dp)) {
                Text(row.title, maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (row.preview.isNotEmpty()) Text(row.preview, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 12.sp)
            }
        },
        leadingIcon = {
            if (row.unread && !row.chief) Icon(Icons.Default.Circle, "Unread", Modifier.size(12.dp))
            else Icon(Icons.Default.ChatBubbleOutline, null)
        },
        onClick = { navigate("conversation:" + row.id) },
    )
}
