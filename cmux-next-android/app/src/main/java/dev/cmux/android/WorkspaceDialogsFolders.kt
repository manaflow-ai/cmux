package dev.cmux.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException

@Composable
internal fun WorkspaceFolderDialog(
    mac: WsMac,
    browse: Boolean,
    back: () -> Unit,
    open: (String) -> Unit,
    folders: suspend (String) -> List<String>,
) {
    val prefs = LocalPrefs.current
    val key = "folderAccess.${mac.id}"
    var mode by remember(key) { mutableStateOf(settingsFolderMode(mac.id, prefs.getString(key, null),
        prefs.getBoolean("folderAllowAll", false))) }
    var path by remember(mac.id) { mutableStateOf(if (browse) "~" else "") }
    val directory = path.trim()
    val valid = (directory == "~" || directory.startsWith("~/") || directory.startsWith("/")) &&
        directory.none { it == '!' || it == '\\' || it.isISOControl() || it.category in
            setOf(CharCategory.FORMAT, CharCategory.LINE_SEPARATOR, CharCategory.PARAGRAPH_SEPARATOR) }
    var choices by remember { mutableStateOf(emptyList<String>()) }
    var error by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(path, mode) {
        choices = emptyList()
        error = null
        if (browse && mode == "allow" && valid) {
            try { choices = folders(directory) }
            catch (e: CancellationException) { throw e }
            catch (e: WorkspaceFolderError) { error = e.message }
            catch (_: Exception) { error = "Couldn’t read this folder." }
        }
    }
    AlertDialog(
        onDismissRequest = back, title = { Text("Open Folder on ${mac.name}") },
        text = {
            Column {
                OutlinedTextField(path, { path = it }, singleLine = true, label = { Text("Folder path") })
                if (browse && mode == "ask") {
                    TextButton({ prefs.edit().putString(key, "allow").apply(); mode = "allow" }) {
                        Text("Allow browsing folders on ${mac.name}")
                    }
                }
                error?.let { Text(it) }
                LazyColumn(Modifier.heightIn(max = 280.dp)) {
                    items(choices) { folder -> TextButton({ path = folder }) { Text(folder.substringAfterLast('/')) } }
                }
            }
        },
        confirmButton = { TextButton({ open(directory) }, enabled = valid) { Text("Open") } },
        dismissButton = { TextButton(back) { Text("Cancel") } },
    )
}
