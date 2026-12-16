package dev.cmux.android

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Message
import androidx.compose.material.icons.filled.StopCircle
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch
import org.json.JSONObject

/** A model offered by Chief's Mac control report. */
internal data class ChiefInfoModel(
    val id: String,
    val name: String,
    val resolvesTo: String? = null,
)

/** A recent turn shown in Chief's information page. */
internal data class ChiefRecentTurn(
    val harness: String? = null,
    val model: String? = null,
    val status: String? = null,
    val milliseconds: Double? = null,
    val tools: Int? = null,
    val costUsd: Double? = null,
    val reply: String? = null,
)

/** The optional fields returned by `chief.engine.get`. Older Macs omit these. */
internal data class ChiefInfoOptions(
    val models: List<ChiefInfoModel> = emptyList(),
    val efforts: List<String> = emptyList(),
    val defaultModel: ChiefInfoModel? = null,
    val harnesses: List<String> = listOf("claude", "codex"),
    val currentHarness: String? = null,
    val currentModel: String? = null,
    val currentEffort: String? = null,
    val recent: List<ChiefRecentTurn> = emptyList(),
    val avatarSupported: Boolean = false,
    val engineEffort: String? = null,
) {
    companion object {
        fun read(report: JSONObject): ChiefInfoOptions {
            val engine = report.optJSONObject("engine")
            val choice = report.optJSONObject("choice")
            val offered = report.optJSONObject("offered")
            val models = offered?.optJSONArray("models").chiefObjects().mapNotNull { model ->
                val id = model.text("id") ?: return@mapNotNull null
                ChiefInfoModel(id, model.text("name") ?: id, model.text("resolves_to"))
            }
            // Match ChiefEngineReport.standingModelID: newer Macs resolve
            // the running default through one of three report formats.
            val explicitDefault = offered?.optJSONObject("default_model")
            val resolvedId = explicitDefault?.text("id")
                ?: models.firstOrNull { it.id == "default" }?.resolvesTo?.takeIf { it.isNotBlank() }
                ?: engine?.text("model")?.takeIf { engine.optBoolean("model_is_default") }
            val resolvedDefault = resolvedId?.takeUnless { it == "default" }?.let { id ->
                val name = explicitDefault?.text("name")?.takeIf { it.isNotBlank() }
                    ?: models.firstOrNull { it.id == id }?.name ?: id
                ChiefInfoModel(id, name)
            }
            val currentHarness = engine?.text("harness") ?: choice?.text("harness")
            val currentModel = choice?.text("model")?.takeUnless { it == "default" }
            val currentEffort = choice?.text("effort")
            // Keep a selected value even when an older/newer Mac no longer offers it.
            val completeModels = models.toMutableList()
            if (!currentModel.isNullOrBlank() && currentModel != "default" && completeModels.none { it.id == currentModel }) {
                completeModels += ChiefInfoModel(currentModel, currentModel)
            }
            val harnesses = buildList {
                add("claude")
                add("codex")
                currentHarness?.takeIf { it.isNotBlank() }?.let { if (it !in this) add(it) }
            }
            val recent = report.optJSONArray("recent").chiefObjects().map { turn ->
                ChiefRecentTurn(
                    harness = turn.text("harness"), model = turn.text("model"), status = turn.text("status"),
                    milliseconds = (turn.opt("ms") as? Number)?.toDouble(),
                    tools = (turn.opt("tools") as? Number)?.toInt(),
                    costUsd = (turn.opt("cost_usd") as? Number)?.toDouble(), reply = turn.text("reply"),
                )
            }
            val avatarSupported = report.has("avatar")
            return ChiefInfoOptions(completeModels, offered?.optJSONArray("efforts")?.let { array ->
                (0 until array.length()).mapNotNull { array.optString(it).takeIf(String::isNotBlank) }
            } ?: emptyList(), resolvedDefault, harnesses, currentHarness, currentModel, currentEffort, recent,
                avatarSupported, engine?.text("effort"))
        }
    }

    // A choice remains selectable after a Mac upgrade. An implicit value
    // selects a row only when this Mac actually offers it.
    fun modelSelection(): String = currentModel ?: defaultModel?.id?.takeIf { id ->
        models.any { it.id == id }
    } ?: "default"
    fun effortSelection(): String = currentEffort ?: engineEffort?.takeIf { it in efforts } ?: "default"
}

private fun chiefHarnessName(id: String): String = when (id) {
    "claude" -> "Claude Code"
    "codex" -> "Codex"
    "gemini" -> "Gemini"
    else -> id
}

private fun chiefModelName(model: ChiefInfoModel): String = model.name.ifBlank { model.id }

/** Chief's Messages-style contact details and Mac engine controls. */
@Composable
internal fun ChiefInfo(session: ChiefSession, title: String, open: (String) -> Unit) {
    val prefs = LocalPrefs.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var muted by remember(session.muteKey) { mutableStateOf(prefs.getBoolean(session.muteKey, false)) }
    var receipts by remember(session.readKey) { mutableStateOf(prefs.getBoolean(session.readKey, true)) }
    var agreed by remember(session.engine) { mutableStateOf(session.agreed) }
    var reportError by remember { mutableStateOf<String?>(null) }
    var saving by remember { mutableStateOf(false) }
    var stopNote by remember { mutableStateOf<String?>(null) }
    var harnessMenu by remember { mutableStateOf(false) }
    var modelMenu by remember { mutableStateOf(false) }
    var effortMenu by remember { mutableStateOf(false) }
    var avatarEditor by remember { mutableStateOf(false) }
    var avatarDraft by remember(session.engine.avatar) { mutableStateOf(session.engine.avatar.takeUnless { it == "C" }.orEmpty()) }
    val engine = session.engine
    val options = engine.options
    val modelSelection = options.modelSelection()
    val effortSelection = options.effortSelection()

    fun setEngine(field: String, value: String) {
        if (session.demo || saving) return
        if (field == "model" && value == modelSelection || field == "effort" && value == effortSelection) return
        saving = true
        scope.launch {
            try {
                val params = JSONObject().put(field, value)
                val answer = session.client.control("chief.engine.set", params, changes = true)
                session.engine = ChiefEngine.read(answer)
                reportError = null
            } catch (_: Exception) {
                reportError = "Couldn’t change Chief’s settings. Try again."
            } finally { saving = false }
        }
    }

    Column(
        Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp, vertical = 12.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Box(Modifier.size(78.dp).clip(CircleShape).background(Brush.verticalGradient(
            listOf(Color(0xff9aabd3), Color(0xff5f6c9f)))), contentAlignment = Alignment.Center) {
            Text(chiefAvatar(engine.avatar), color = Color.White, fontSize = 32.sp)
        }
        Text(title, style = MaterialTheme.typography.headlineSmall, modifier = Modifier.padding(top = 8.dp))
        if (options.avatarSupported && !session.demo) {
            TextButton(onClick = { avatarDraft = engine.avatar.takeUnless { it == "C" }.orEmpty(); avatarEditor = true }) {
                Text("Edit Avatar")
            }
        }
        Text(
            when {
                session.demo -> "Runs in the review demo"
                session.state == ChiefState.OFFLINE -> "Not connected to your Mac"
                session.typing || session.stream.isNotBlank() -> "Working on your Mac"
                else -> "Runs on your Mac"
            }, color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Row(Modifier.padding(vertical = 12.dp), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            TextButton(onClick = { open("chief") }) { Icon(Icons.Default.Message, null); Spacer(Modifier.width(5.dp)); Text("Message") }
            if (BuildConfig.DEBUG && (session.demo || prefs.getBoolean("calls", false) || prefs.getBoolean("voice", false))) {
                TextButton(onClick = { open("chief-call") }) { Text("Call") }
            }
            IconButton(onClick = {
                if (session.demo) { session.stop(); stopNote = "Chief has already finished." }
                else session.stop()
            }, enabled = session.demo || session.typing || session.stream.isNotBlank()) { Icon(Icons.Default.StopCircle, "Stop") }
        }
        HorizontalDivider()
        Text("Chief", style = MaterialTheme.typography.titleMedium, modifier = Modifier.fillMaxWidth().padding(top = 16.dp, bottom = 6.dp))
        if (session.demo) {
            Text("The review demo answers on this phone.", color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.fillMaxWidth())
        } else if (session.macId == null) {
            Text("Connect to your Mac to choose Chief’s model.", color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.fillMaxWidth())
        } else {
            ChiefSettingMenu("Harness", chiefHarnessName(options.currentHarness ?: engine.harness.ifBlank { "claude" }), harnessMenu, { harnessMenu = it }) {
                options.harnesses.forEach { value ->
                    DropdownMenuItem(text = { Text(chiefHarnessName(value)) }, onClick = { harnessMenu = false; setEngine("harness", value) })
                }
            }
            val defaultLabel = options.defaultModel?.let { "Default (" + chiefModelName(it) + ")" } ?: "Default"
            val modelLabel = if (modelSelection == "default") defaultLabel else
                options.models.firstOrNull { it.id == modelSelection }?.let(::chiefModelName) ?: modelSelection
            ChiefSettingMenu("Model", modelLabel, modelMenu, { modelMenu = it }) {
                if (modelSelection == "default") {
                    DropdownMenuItem(text = { Text(defaultLabel) }, onClick = { modelMenu = false })
                }
                options.models.filter { it.id != "default" }.forEach { model ->
                    DropdownMenuItem(text = { Text(chiefModelName(model)) }, onClick = { modelMenu = false; setEngine("model", model.id) })
                }
            }
            if (options.efforts.isNotEmpty() || options.currentEffort != null) {
                val effortLabel = if (effortSelection == "default") {
                    options.engineEffort?.let { "Default (" + it.replaceFirstChar(Char::uppercase) + ")" } ?: "Default"
                } else effortSelection.replaceFirstChar(Char::uppercase)
                ChiefSettingMenu("Effort", effortLabel, effortMenu, { effortMenu = it }) {
                    if (effortSelection == "default") {
                        DropdownMenuItem(text = { Text(effortLabel) }, onClick = { effortMenu = false })
                    }
                    options.currentEffort?.takeIf { it != "default" && it !in options.efforts }?.let { effort ->
                        DropdownMenuItem(text = { Text(effort.replaceFirstChar(Char::uppercase)) }, onClick = { effortMenu = false; setEngine("effort", effort) })
                    }
                    options.efforts.forEach { effort ->
                        DropdownMenuItem(text = { Text(effort.replaceFirstChar(Char::uppercase)) }, onClick = { effortMenu = false; setEngine("effort", effort) })
                    }
                }
            }
        }
        if (saving) CmuxSpinner(Modifier.size(18.dp).padding(top = 8.dp), role = "button")
        reportError?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.fillMaxWidth().padding(top = 6.dp)) }
        stopNote?.let { Text(it, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.fillMaxWidth()) }

        if (options.recent.isNotEmpty()) {
            Text("Recent Turns", style = MaterialTheme.typography.titleMedium, modifier = Modifier.fillMaxWidth().padding(top = 20.dp, bottom = 6.dp))
            options.recent.take(5).forEach { turn ->
                Column(Modifier.fillMaxWidth().padding(vertical = 5.dp)) {
                    Text(turn.reply?.takeIf { it.isNotBlank() }?.let(::safeChiefBody) ?: turn.status ?: turn.harness ?: "Turn")
                    val detail = listOfNotNull(turn.model, turn.status, turn.tools?.let { "$it tools" }, turn.milliseconds?.let { "${it.toLong()} ms" }).joinToString(" · ")
                    if (detail.isNotBlank()) Text(detail, color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 13.sp)
                }
            }
        }
        HorizontalDivider(Modifier.padding(top = 12.dp))
        Text("Notifications", style = MaterialTheme.typography.titleMedium, modifier = Modifier.fillMaxWidth().padding(top = 16.dp, bottom = 4.dp))
        ChiefInfoToggle("Hide Alerts", muted, { muted = it; prefs.edit().putBoolean(session.muteKey, it).apply() })
        ChiefInfoToggle("Send Read Receipts", receipts, { receipts = it; prefs.edit().putBoolean(session.readKey, it).apply() })
        Text("These settings apply to this phone.", color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 13.sp, modifier = Modifier.fillMaxWidth().padding(top = 4.dp))

        HorizontalDivider(Modifier.padding(top = 14.dp))
        Text("Privacy", style = MaterialTheme.typography.titleMedium, modifier = Modifier.fillMaxWidth().padding(top = 16.dp, bottom = 4.dp))
        ChiefInfoToggle(stringResource(R.string.ios_chief_mobile_chief_aiconsent_toggle), agreed, {
            agreed = it
            if (it) session.grantConsent() else session.withdrawConsent()
        })
        Text("Chief sends what you write, attach or say to ${engine.providerLabel}. These services process it to write replies.", color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 13.sp, modifier = Modifier.fillMaxWidth().padding(top = 4.dp))
        TextButton(onClick = {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse("https://cmux.com/privacy-policy"))
            runCatching { context.startActivity(intent) }.onFailure { session.notice = "Privacy Policy is at cmux.com/privacy-policy." }
        }, modifier = Modifier.align(Alignment.Start)) { Text("Privacy Policy") }
        TextButton(onClick = {
            val intent = Intent(Intent.ACTION_SENDTO, Uri.parse("mailto:founders@cmux.com?subject=Report%20a%20Chief%20response"))
            runCatching { context.startActivity(intent) }.onFailure { session.notice = "Contact support at cmux.com/support." }
        }, modifier = Modifier.align(Alignment.Start)) { Text(stringResource(R.string.ios_chief_mobile_chief_report_title)) }
        Spacer(Modifier.height(24.dp))
    }
    if (avatarEditor) AlertDialog(
        onDismissRequest = { if (!saving) avatarEditor = false },
        title = { Text("Avatar") },
        text = {
            Column {
                TextField(value = avatarDraft, onValueChange = { avatarDraft = it }, singleLine = true,
                    label = { Text("Emoji or one or two letters") })
                Text("Leave it empty for C.", color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 13.sp,
                    modifier = Modifier.padding(top = 8.dp))
            }
        },
        confirmButton = {
            TextButton(enabled = !saving && chiefAvatar(avatarDraft).isNotBlank(), onClick = {
                avatarEditor = false
                setEngine("avatar", avatarDraft.trim())
            }) { Text("Save") }
        },
        dismissButton = { TextButton(enabled = !saving, onClick = { avatarEditor = false }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
    )
}

@Composable
private fun ChiefInfoToggle(label: String, checked: Boolean, onChange: (Boolean) -> Unit) {
    Row(Modifier.fillMaxWidth().padding(vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f))
        Switch(checked, onCheckedChange = onChange)
    }
}

@Composable
private fun ChiefSettingMenu(label: String, value: String, expanded: Boolean, setExpanded: (Boolean) -> Unit, content: @Composable () -> Unit) {
    Row(Modifier.fillMaxWidth().padding(vertical = 2.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f))
        Box {
            TextButton(onClick = { setExpanded(true) }, enabled = true) { Text(value) }
            DropdownMenu(expanded = expanded, onDismissRequest = { setExpanded(false) }) { content() }
        }
    }
}
