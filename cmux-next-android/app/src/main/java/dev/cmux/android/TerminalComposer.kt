package dev.cmux.android

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

internal fun terminalDraft(value: String, paths: List<String>): String {
    val clean = value.filter { it == '\t' || it == '\n' || !it.isISOControl() }
    val files = paths.asSequence().filter { it.startsWith("/") && it.none(Char::isISOControl) }
        .joinToString(" ") { "'" + it.replace("'", "'\\''") + "'" }
    return listOf(clean, files).filter { it.isNotEmpty() }.joinToString(" ")
}

@Composable
internal fun TerminalComposer(
    enabled: Boolean,
    filesAllowed: Boolean,
    files: () -> Unit,
    notice: (String) -> Unit,
    send: (ByteArray, (Boolean) -> Unit) -> Unit,
    focusRequest: Int = 0,
    onFocus: (Boolean) -> Unit = {},
    visible: Boolean = true,
    alternate: Boolean = false,
) {
    val palette = LocalTerminalPalette.current
    val demo = LocalDemo.current
    var menu by remember { mutableStateOf(false) }
    var dictating by remember { mutableStateOf(false) }
    var draft by remember { mutableStateOf("") }
    var sending by remember { mutableStateOf(false) }
    var attachments by remember { mutableStateOf(emptyList<Uri>()) }
    val focus = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { selected ->
        attachments = (attachments + selected).distinct().take(12)
    }
    val pickPhotos = rememberFeedMediaPicker(limit = 12, failure = { notice("Unable to open Photos.") }) { selected ->
        attachments = (attachments + selected).distinct().take(12)
    }
    val uploads = rememberFeedArtifactUploads(attachments)
    val paths = if (demo) uploads.entries.map { "/demo/" + it.name } else uploads.paths
    val body = terminalDraft(draft, paths)
    val canSend = enabled && !sending && !uploads.blocksSend && (body.isNotBlank() || alternate) &&
        (attachments.isEmpty() || filesAllowed && paths.size == attachments.size)

    fun submit() {
        if (!canSend) return
        sending = true
        send(body.toByteArray()) { ack ->
            sending = false
            if (ack) {
                attachments = emptyList()
                draft = ""
            } else {
                notice("No confirmation from the Mac. Check the terminal before sending again.")
            }
        }
    }

    LaunchedEffect(focusRequest) {
        if (focusRequest > 0) {
            focus.requestFocus()
            keyboard?.show()
        }
    }
    if (!visible) return

    FeedArtifactStrip(uploads, remove = { if (!sending) attachments = attachments - it })
    if (dictating) {
        Surface(color = palette.surface, contentColor = palette.foreground) {
            AgentVoiceInput(
                append = { draft = appendDictation(draft, it); dictating = false },
                end = { dictating = false },
                error = notice,
            )
        }
    }
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp).testTag("terminal-composer"),
        verticalAlignment = Alignment.Bottom,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Box {
            IconButton(
                onClick = { menu = true }, enabled = !sending,
                modifier = Modifier.size(40.dp).clip(CircleShape).background(palette.surface).testTag("terminal-attach"),
            ) {
                Icon(Icons.Default.AttachFile, "Attach", tint = palette.foreground)
            }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                DropdownMenuItem(
                    text = { Text("Choose files") }, enabled = filesAllowed,
                    onClick = { menu = false; pick.launch(arrayOf("*/*")) },
                )
                DropdownMenuItem(
                    text = { Text("Photos and videos") }, enabled = filesAllowed,
                    onClick = { menu = false; pickPhotos() },
                )
                DropdownMenuItem(text = { Text("Files and Links") }, onClick = { menu = false; files() })
                DropdownMenuItem(text = { Text("Dictate") }, onClick = { menu = false; dictating = true })
            }
        }
        Row(
            Modifier.weight(1f).heightIn(min = 40.dp).clip(RoundedCornerShape(20.dp))
                .background(palette.surface).padding(start = 14.dp, end = 5.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            BasicTextField(
                value = draft,
                onValueChange = { draft = it },
                modifier = Modifier.weight(1f).testTag("terminal-message")
                    .focusRequester(focus)
                    .onFocusChanged { onFocus(it.isFocused) }
                    .padding(vertical = 8.dp),
                enabled = !sending, maxLines = 6,
                textStyle = TextStyle(color = palette.foreground, fontSize = 17.sp, lineHeight = 22.sp),
                cursorBrush = SolidColor(palette.foreground),
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                keyboardActions = KeyboardActions(onSend = { submit() }),
                decorationBox = { content ->
                    if (draft.isEmpty()) Text("Message", fontSize = 17.sp, color = palette.muted.copy(alpha = .65f))
                    content()
                },
            )
            IconButton(
                onClick = ::submit, enabled = canSend,
                modifier = Modifier.size(29.dp).clip(CircleShape).testTag("terminal-send")
                    .background(if (canSend) MaterialTheme.colorScheme.primary else palette.muted.copy(alpha = .17f)),
            ) {
                if (sending) CmuxSpinner(Modifier.size(15.dp))
                else Icon(Icons.Default.ArrowUpward, "Send", Modifier.size(21.dp), tint = if (canSend) Color.White else palette.muted)
            }
        }
    }
}
