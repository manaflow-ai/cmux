package dev.cmux.android

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/** Only show messages written for the phone. A daemon error can include private arguments. */
internal fun SavedGroupAction.failure(error: Exception, loading: Boolean): String {
    if (error is CancellationException) throw error
    return when ((error as? LiveError)?.code) {
        "already_open" -> "The saved group is already open."
        "missing_group", "saved_tab_group_gone" -> "That saved tab group no longer exists."
        "stale_workspace", "missing_pane", "stale_pane", "stale_tab" ->
            "This tab changed on the Mac. Open the tab and try again."
        "closed", "reply_timeout" -> if (loading) MAC_RETRY_NOTICE else
            "The Mac didn’t confirm the change. Check Saved Tab Groups before trying again."
        else -> when {
            loading -> "Couldn't load saved tab groups. Check the connection to your Mac."
            this == SavedGroupAction.Delete -> "Couldn't delete the saved tab group."
            else -> "Couldn't reopen the saved tab group."
        }
    }
}

/** A saved group is reopened beside a particular tab. Deleting the saved record
 * leaves an open group and its tabs on the Mac. Neither action edits local tabs. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun WorkspaceSavedGroupPicker(
    action: SavedGroupAction,
    mac: String,
    load: suspend () -> List<AndroidSavedTabGroup>,
    pick: suspend (AndroidSavedTabGroup) -> Unit,
    dismiss: () -> Unit,
    notify: (String) -> Unit,
) {
    val scope = rememberCoroutineScope()
    var groups by remember(action, mac) { mutableStateOf<List<AndroidSavedTabGroup>?>(null) }
    var pending by remember(action, mac) { mutableStateOf<String?>(null) }
    fun finish(message: String) {
        dismiss()
        notify(message)
    }
    LaunchedEffect(action, mac) {
        val listed = try {
            load()
        } catch (error: Exception) {
            finish(action.failure(error, loading = true))
            return@LaunchedEffect
        }
        if (listed.isEmpty()) finish("No saved tab groups on $mac. Pin Group saves one.")
        else groups = listed
    }
    fun select(group: AndroidSavedTabGroup) {
        if (pending != null || !action.enabled(group)) return
        pending = group.id
        scope.launch {
            val message = try {
                pick(group)
                if (action == SavedGroupAction.Delete) "Deleted ${group.displayName}." else "Reopened ${group.displayName}."
            } catch (error: Exception) {
                action.failure(error, loading = false)
            }
            finish(message)
        }
    }
    val sheet = rememberModalBottomSheetState(skipPartiallyExpanded = true, confirmValueChange = { pending == null })
    ModalBottomSheet(onDismissRequest = { if (pending == null) dismiss() }, sheetState = sheet) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(action.title, Modifier.weight(1f), style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
            TextButton(enabled = pending == null, onClick = dismiss) {
                Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel))
            }
        }
        if (groups == null) {
            Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) {
                CircularProgressIndicator(Modifier.size(24.dp))
            }
        }
        LazyColumn(Modifier.fillMaxWidth().navigationBarsPadding()) {
            items(groups.orEmpty(), key = { it.id }) { group ->
                val enabled = pending == null && action.enabled(group)
                val colors = MaterialTheme.colorScheme
                val ink = when {
                    !enabled -> colors.onSurface.copy(alpha = .38f)
                    action == SavedGroupAction.Delete -> colors.error
                    else -> colors.onSurface
                }
                Row(
                    Modifier.fillMaxWidth().testTag("saved-group.${action.tag}.${group.id}")
                        .clickable(enabled = enabled, role = Role.Button) { select(group) }
                        .heightIn(min = 56.dp).padding(horizontal = 20.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Box(Modifier.size(10.dp).background(Color(tabGroupColor(group.color)), CircleShape))
                    Column(Modifier.weight(1f)) {
                        Text(group.displayName, color = ink)
                        Text(if (group.isOpen) "Open · ${group.summary}" else group.summary,
                            color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
                    }
                    if (pending == group.id) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                }
            }
        }
    }
}
