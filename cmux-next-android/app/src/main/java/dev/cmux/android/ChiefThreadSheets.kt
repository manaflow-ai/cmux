package dev.cmux.android

import android.content.Intent
import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.*
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.*
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.*

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ChiefThreadSheets(
    ui: ChiefThreadState, title: String, open: (String) -> Unit, submit: () -> Unit,
) {
    val session = ui.session
    val prefs = LocalPrefs.current
    if (ui.palette) ChiefColorSheet(ui.paint, change = {
        ui.paint = it
        prefs.edit().putString(ui.paintKey, it.takeIf { value -> value != ChiefColors() }?.encode()).apply()
    }, close = { ui.palette = false })
    if (ui.macPicker) ChiefMacSheet(ui)
    val retryConfirm = ui.retryFor != null && ui.retryFor == session.rows.lastOrNull()?.id
    if (ui.consent || retryConfirm) ChiefConsentDialog(ui, retryConfirm, submit)
    if (ui.settings) ModalBottomSheet(onDismissRequest = { ui.settings = false }) {
        ChiefInfo(session, title, open = { ui.settings = false; open(it) })
    }
    ui.actions?.let { row ->
        ChiefActions(session, row, reply = { ui.answer(row) }, dismiss = { ui.actions = null }, open = open,
            quote = { selection ->
                val value = chiefQuote(selection, ui.draft.text)
                ui.draft = TextFieldValue(value, TextRange(value.length))
                ui.answer(row)
            })
    }
    BackHandler(ui.reply != null && ui.actions == null && !ui.settings) { ui.reply = null }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ChiefMacSheet(ui: ChiefThreadState) {
    val session = ui.session
    val demo = session.demo
    val workspaces = workspaceSource()
    val live = LocalLive.current
    val colors = MaterialTheme.colorScheme
    ModalBottomSheet(onDismissRequest = { ui.macPicker = false }) {
        Column(Modifier.verticalScroll(rememberScrollState()).padding(20.dp)) {
            Text("Chief on Another Mac", style = MaterialTheme.typography.titleLarge)
            workspaces.macs.forEach { device ->
                val selected = device.id == if (demo) workspaces.preferredMac else session.macId
                Row(Modifier.fillMaxWidth().clickable {
                    if (demo) workspaces.preferredMac = device.id else live.selectMac(device.id)
                    ui.macPicker = false
                }.padding(vertical = 14.dp), verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Default.Computer, null)
                    Column(Modifier.weight(1f).padding(horizontal = 12.dp)) {
                        Text(device.name)
                        if (!device.online) Text(stringResource(R.string.ios_model_mobile_presence_offline), color = colors.onSurfaceVariant)
                    }
                    if (selected) Icon(Icons.Default.Check, "Current Mac")
                }
            }
        }
    }
}

@Composable
private fun ChiefConsentDialog(ui: ChiefThreadState, retryConfirm: Boolean, submit: () -> Unit) {
    val session = ui.session
    val context = LocalContext.current
    val retryTurn = ui.retryTurn
    AlertDialog(
        onDismissRequest = { ui.consent = false; ui.retryFor = null }, title = { Text(stringResource(R.string.ios_chief_mobile_chief_aiconsent_title)) },
        text = {
            Column {
                Text("To answer, Chief sends what you write, attach or say to ${session.engine.providerLabel}. " +
                    "These services process it to write replies. You can turn sharing off in Chief’s info.")
                TextButton(onClick = {
                    val policy = Uri.parse("https://cmux.com/privacy-policy")
                    runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, policy)) }
                        .onFailure { session.notice = "Privacy Policy is at cmux.com/privacy-policy." }
                }) { Text("Privacy Policy") }
            }
        },
        confirmButton = {
            TextButton(onClick = {
                session.grantConsent()
                if (retryConfirm && retryTurn != null) session.send(retryTurn) else submit()
                ui.retryFor = null
                ui.consent = false
            }, enabled = if (retryConfirm) session.canSend && retryTurn != null else ui.ready) { Text(stringResource(R.string.ios_chief_mobile_chief_aiconsent_agree)) }
        },
        dismissButton = { TextButton(onClick = { ui.consent = false; ui.retryFor = null }) { Text("Not Now") } },
    )
}
