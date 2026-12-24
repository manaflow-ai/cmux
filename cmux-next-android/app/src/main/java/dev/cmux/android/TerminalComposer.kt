package dev.cmux.android

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.border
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
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

internal fun terminalDraft(value: String, paths: List<String>): String {
    val clean = value.filter { it == '\t' || it == '\n' || !it.isISOControl() }
    val files = paths.asSequence().filter { it.startsWith("/") && it.none(Char::isISOControl) }
        .joinToString(" ") { path ->
            if (path.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it in "/._-+,:@%" }) path
            else "'" + path.replace("'", "'\\''") + "'"
        }
    return if (files.isEmpty()) clean else "$files $clean"
}

internal fun terminalComposerInput(draft: String, paths: List<String>, alternate: Boolean): TerminalSend? {
    val body = terminalDraft(draft, paths)
    if (body.isEmpty()) {
        return if (alternate && draft.isEmpty() && paths.isEmpty()) TerminalSend(byteArrayOf(13), false) else null
    }
    val submit = terminalDraft(draft, emptyList()).isNotEmpty()
    return TerminalSend(body.toByteArray(), submit, typeWithReturn = submit && alternate && paths.isEmpty() && '\n' !in body)
}

internal data class TerminalSendLook(
    val label: String,
    val enabled: Boolean,
    val waitDescription: String?,
    val sendFailed: Boolean,
)

/** Upload progress belongs to the chips. A failed transfer leaves the arrow plain.
 * Only a failed send with attachments gets the separate error glyph. */
internal fun terminalSendLook(
    bareReturn: Boolean, ready: Boolean, phases: List<FeedArtifactPhase>, sendFailed: Boolean,
): TerminalSendLook {
    val waiting = phases.any { it != FeedArtifactPhase.READY }
    val active = phases.any { it == FeedArtifactPhase.WAITING || it == FeedArtifactPhase.PREPARING || it == FeedArtifactPhase.UPLOADING }
    return TerminalSendLook(
        label = if (sendFailed) "Send failed" else if (bareReturn) "Return" else "Send",
        enabled = ready && !waiting,
        waitDescription = when {
            !waiting -> null
            active -> "Waiting for attachments to upload"
            else -> "An attachment didn't upload"
        },
        sendFailed = sendFailed,
    )
}

@Composable
internal fun TerminalComposer(
    enabled: Boolean,
    filesAllowed: Boolean,
    files: () -> Unit,
    notice: (String) -> Unit,
    send: (TerminalSend) -> Unit,
    focusRequest: Int = 0,
    onFocus: (Boolean) -> Unit = {},
    onTyping: () -> Unit = {},
    fieldModifier: Modifier = Modifier,
    visible: Boolean = true,
    alternate: Boolean = false,
    initialDraft: String = "",
) {
    val palette = LocalTerminalPalette.current
    val demo = LocalDemo.current
    val density = LocalDensity.current
    val keyboardVisible = WindowInsets.ime.getBottom(density) > WindowInsets.navigationBars.getBottom(density)
    var menu by remember { mutableStateOf(false) }
    var dictating by remember { mutableStateOf(false) }
    var draft by remember { mutableStateOf(if (demo) initialDraft else "") }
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
    val pending = remember(draft, paths, alternate) { terminalComposerInput(draft, paths, alternate) }
    val bareReturn = pending != null && draft.isEmpty() && attachments.isEmpty()
    var sendFailed by remember(draft, attachments) { mutableStateOf(false) }
    val look = terminalSendLook(
        bareReturn,
        ready = enabled && !sending && pending != null &&
            (attachments.isEmpty() || filesAllowed && paths.size == attachments.size),
        phases = uploads.entries.map { it.phase },
        sendFailed = sendFailed,
    )
    val canSend = look.enabled

    fun submit() {
        if (!canSend || pending == null) return
        sending = true
        sendFailed = false
        send(pending.copy(acknowledge = { ack ->
            sending = false
            if (ack) {
                attachments = emptyList()
                draft = ""
            } else {
                sendFailed = attachments.isNotEmpty()
                notice("No confirmation from the Mac. Check the terminal before sending again.")
            }
        }))
    }

    LaunchedEffect(focusRequest) {
        if (focusRequest > 0 && visible) {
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
        rememberComposerPullModifier(keyboardVisible) { keyboard?.hide() }
            .fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp).testTag("terminal-composer"),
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
            Modifier.weight(1f).heightIn(min = 40.dp).testTag("terminal-field").clip(RoundedCornerShape(20.dp))
                .background(palette.surface)
                .border(1.dp, palette.foreground.copy(alpha = .13f), RoundedCornerShape(20.dp))
                .padding(start = 14.dp, end = 5.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            BasicTextField(
                value = draft,
                onValueChange = {
                    if (it != draft) onTyping()
                    draft = it
                },
                modifier = fieldModifier.weight(1f).heightIn(max = LocalConfiguration.current.screenHeightDp.dp * .36f)
                    .testTag("terminal-message")
                    .focusRequester(focus)
                    .onFocusChanged { onFocus(it.isFocused) }
                    .padding(vertical = 8.dp),
                enabled = !sending, maxLines = 16,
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
                    .semantics { look.waitDescription?.let { stateDescription = it } }
                    .background(when {
                        look.sendFailed -> MaterialTheme.colorScheme.error
                        canSend -> MaterialTheme.colorScheme.primary
                        else -> palette.muted.copy(alpha = .17f)
                    }),
            ) {
                if (sending) CmuxSpinner(Modifier.size(15.dp))
                else Icon(
                    when {
                        look.sendFailed -> Icons.Default.PriorityHigh
                        bareReturn -> Icons.Default.KeyboardReturn
                        else -> Icons.Default.ArrowUpward
                    },
                    look.label, Modifier.size(21.dp),
                    tint = if (look.sendFailed || canSend) Color.White else palette.muted,
                )
            }
        }
    }
}
