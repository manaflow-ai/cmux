package dev.cmux.android

import android.content.Intent
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.DeleteOutline
import androidx.compose.material.icons.filled.IosShare
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Reply
import androidx.compose.material.icons.filled.Workspaces
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.unit.dp

/** Actions shown after a long press on a Chief message. */
@OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
@Composable
internal fun ChiefActions(
    session: ChiefSession,
    row: ChiefBubble,
    reply: () -> Unit,
    dismiss: () -> Unit,
    open: (String) -> Unit,
    quote: (String) -> Unit = {},
) {
    val context = LocalContext.current
    val clipboard = LocalClipboardManager.current
    var selection by remember(row.id) { mutableStateOf<TextFieldValue?>(null) }
    var confirmRetract by remember(row.id) { mutableStateOf(false) }
    val workspace = remember(row.body) { chiefWorkspaceTarget(row.body) }

    ModalBottomSheet(onDismissRequest = dismiss) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp, vertical = 8.dp)) {
            Text(if (row.mine) "Your message" else "Chief’s message", Modifier.padding(bottom = 8.dp))
            if (!row.retracted && (row.seq != null || session.demo)) {
                TextButton(
                    onClick = { dismiss(); reply() },
                    modifier = Modifier.fillMaxWidth().semantics { contentDescription = "Reply to message" },
                ) {
                    Icon(Icons.Default.Reply, null)
                    Text("Reply", Modifier.padding(start = 12.dp))
                }
            }
            if (!row.retracted && row.body.isNotEmpty()) {
                if (session.demo || row.seq != null) TextButton(
                    onClick = { selection = TextFieldValue(row.body) }, modifier = Modifier.fillMaxWidth()
                ) { Text("Reply with Selection") }
                TextButton(
                    onClick = { clipboard.setText(AnnotatedString(row.body)); dismiss() },
                    modifier = Modifier.fillMaxWidth().semantics { contentDescription = "Copy message" },
                ) {
                    Icon(Icons.Default.ContentCopy, null)
                    Text("Copy", Modifier.padding(start = 12.dp))
                }
                TextButton(
                    onClick = {
                        val intent = Intent(Intent.ACTION_SEND).setType("text/plain")
                            .putExtra(Intent.EXTRA_TEXT, row.body)
                        runCatching { context.startActivity(Intent.createChooser(intent, null)) }
                            .onFailure { session.notice = "No sharing app is available." }
                        dismiss()
                    },
                    modifier = Modifier.fillMaxWidth().semantics { contentDescription = "Share message" },
                ) {
                    Icon(Icons.Default.IosShare, null)
                    Text("Share", Modifier.padding(start = 12.dp))
                }
            }

            // The six built-in tapbacks use the same names as ChiefWire.swift.
            if (!row.retracted && (row.seq != null || session.demo)) {
                HorizontalDivider(Modifier.padding(vertical = 8.dp))
                Text("Tapback", Modifier.padding(bottom = 4.dp))
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceEvenly) {
                    chiefTapbacks.forEach { (name, glyph) ->
                        IconButton(
                            onClick = { session.react(row, name); dismiss() },
                            modifier = Modifier.semantics { contentDescription = "Tapback " + glyph },
                        ) { Text(glyph) }
                    }
                }
            }
            if (workspace != null) {
                TextButton(
                    onClick = { dismiss(); open(workspace) },
                    modifier = Modifier.fillMaxWidth().semantics {
                        contentDescription = "Open workspace " + workspace
                    },
                ) {
                    Icon(Icons.Default.Workspaces, null)
                    Text("Open Workspace", Modifier.padding(start = 12.dp))
                }
            }
            if (row.retry) {
                TextButton(
                    onClick = { session.retry(row); dismiss() },
                    modifier = Modifier.fillMaxWidth().semantics { contentDescription = "Try sending again" },
                ) {
                    Icon(Icons.Default.Refresh, null)
                    Text("Try Again", Modifier.padding(start = 12.dp))
                }
            }
            if (row.mine && !row.retracted) {
                TextButton(
                    onClick = { confirmRetract = true },
                    modifier = Modifier.fillMaxWidth().semantics { contentDescription = "Undo send" },
                ) {
                    Icon(Icons.Default.DeleteOutline, null)
                    Text("Undo Send", Modifier.padding(start = 12.dp))
                }
            }
            TextButton(onClick = dismiss, modifier = Modifier.fillMaxWidth()) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) }
        }
    }

    selection?.let { value ->
        AlertDialog(
            onDismissRequest = { selection = null },
            title = { Text("Select text to quote") },
            text = {
                BasicTextField(value, { selection = it }, readOnly = true,
                    modifier = Modifier.fillMaxWidth().heightIn(max = 240.dp),
                    textStyle = MaterialTheme.typography.bodyLarge.copy(color = MaterialTheme.colorScheme.onSurface))
            },
            confirmButton = {
                TextButton(enabled = !value.selection.collapsed, onClick = {
                    val chosen = value.text.substring(value.selection.min, value.selection.max)
                    selection = null
                    dismiss()
                    quote(chosen)
                }) { Text("Reply") }
            },
            dismissButton = { TextButton(onClick = { selection = null }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
        )
    }

    if (confirmRetract) {
        AlertDialog(
            onDismissRequest = { confirmRetract = false },
            title = { Text("Undo Send?") },
            text = { Text("This message will be removed from the conversation.") },
            confirmButton = {
                Button(onClick = { confirmRetract = false; session.retract(row); dismiss() }) {
                    Text("Undo Send")
                }
            },
            dismissButton = { TextButton(onClick = { confirmRetract = false }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
        )
    }
}

/** A workspace target encoded in a Chief demo message or link preview. */
internal fun chiefWorkspaceTarget(body: String): String? {
    // A partial match before a slash, query or fragment would open another
    // workspace than the link describes. Only accept the complete safe id.
    val target = Regex("""(?:^|[\s(])(?:cmux://workspace/|workspace:)([A-Za-z0-9_~-][A-Za-z0-9._~-]{0,255})(?=\s|[),]|$)""")
        .find(body)?.groupValues?.get(1)
    if (target != null) return "workspace:$target"
    if ("cmux-next-ios" in body && "workspace:" !in body && "cmux://" !in body) return "workspace:cmux-next-ios"
    return null
}
