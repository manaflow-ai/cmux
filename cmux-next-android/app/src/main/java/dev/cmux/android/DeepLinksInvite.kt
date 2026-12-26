package dev.cmux.android

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.PersistableBundle
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy

@Composable
internal fun MachineInviteDialog(uri: Uri, dismiss: () -> Unit) {
    val invite = remember(uri) { IdentityInvite.from(uri.toString()) }
    if (invite == null) {
        LaunchedEffect(uri) { dismiss() }
        return
    }
    MachineInviteDialog(invite, dismiss)
}

/** An invite is for another machine. Only an explicit copy or share releases its code. */
@Composable
internal fun MachineInviteDialog(invite: IdentityInvite, dismiss: () -> Unit) {
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    var copied by remember(invite) { mutableStateOf<String?>(null) }
    val copy: (String, String) -> Unit = copy@{ title, text ->
        val clipboard = context.getSystemService(ClipboardManager::class.java) ?: return@copy
        val clip = ClipData.newPlainText("cmux", text)
        // The key is ClipDescription.EXTRA_IS_SENSITIVE on API 33+, also honored by older IMEs.
        clip.description.extras = PersistableBundle().apply { putBoolean("android.content.extra.IS_SENSITIVE", true) }
        clipboard.setPrimaryClip(clip)
        haptics.performHapticFeedback(HapticFeedbackType.LongPress)
        copied = title
    }
    Dialog(
        onDismissRequest = dismiss,
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn, usePlatformDefaultWidth = false),
    ) {
        Surface(Modifier.padding(14.dp).widthIn(max = 520.dp), shape = RoundedCornerShape(24.dp)) {
            Column(
                Modifier.padding(16.dp).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("Pair Another Machine", Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                    IconButton(onClick = { shareCommand(context, invite.line) }) {
                        Icon(Icons.Default.Share, contentDescription = "Share command")
                    }
                    TextButton(onClick = dismiss) { Text("Done") }
                }
                InviteCard(invite.display, "Copy Code", copied, copy, code = true)
                InviteCard(invite.line, "Copy Command", copied, copy, heading = "On the new machine, run")
                InviteCard(
                    "curl -fsSL https://cmux.com/tui/install-static.sh | sh && ~/.cmux/bin/" + invite.line,
                    "Copy Install Command", copied, copy, heading = "No cmux on it yet",
                )
                Text(
                    "Then confirm the new machine on your Mac when its four words match.",
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
    }
}

@Composable
private fun InviteCard(
    value: String,
    title: String,
    copied: String?,
    copy: (String, String) -> Unit,
    heading: String? = null,
    code: Boolean = false,
) {
    heading?.let { Text(it, style = MaterialTheme.typography.labelLarge) }
    Surface(shape = RoundedCornerShape(16.dp), color = MaterialTheme.colorScheme.surfaceVariant) {
        Column(Modifier.fillMaxWidth().padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(
                value, Modifier.fillMaxWidth(), fontFamily = FontFamily.Monospace,
                style = if (code) MaterialTheme.typography.headlineSmall else MaterialTheme.typography.bodyMedium,
                textAlign = if (code) TextAlign.Center else TextAlign.Start,
            )
            if (code) {
                Text(
                    "Your Mac made this code for a new machine. It works once, for 10 minutes.",
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    style = MaterialTheme.typography.bodySmall,
                    textAlign = TextAlign.Center,
                )
            }
            HorizontalDivider()
            TextButton(onClick = { copy(title, value) }) {
                val done = title == copied
                Icon(if (done) Icons.Default.Check else Icons.Default.ContentCopy, contentDescription = null)
                Spacer(Modifier.width(8.dp))
                Text(if (done) "Copied" else title)
            }
        }
    }
}

private fun shareCommand(context: Context, command: String) {
    val send = Intent(Intent.ACTION_SEND).apply {
        type = "text/plain"
        putExtra(Intent.EXTRA_TEXT, command)
    }
    context.startActivity(Intent.createChooser(send, "Share command"))
}
