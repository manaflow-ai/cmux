package dev.cmux.android

import android.content.Intent
import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.awaitHorizontalTouchSlopOrCancellation
import androidx.compose.foundation.gestures.horizontalDrag
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Call
import androidx.compose.material.icons.filled.ChevronLeft
import androidx.compose.material.icons.filled.Message
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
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
internal fun ChiefInfoPage(
    session: ChiefSession, title: String, close: () -> Unit, open: (String) -> Unit,
    message: () -> Unit, mock: Boolean,
) {
    val enableDrawer = LocalDrawerEnabled.current
    val focus = LocalFocusManager.current
    DisposableEffect(enableDrawer) {
        focus.clearFocus()
        enableDrawer(false)
        onDispose { enableDrawer(true) }
    }
    BackHandler(onBack = close)
    val back by rememberUpdatedState(close)
    val dark = chiefDarkMode
    val top = if (dark) Color(0xff323243) else Color(0xffcaced8)
    val background = MaterialTheme.colorScheme.background
    Box(Modifier.fillMaxSize().testTag("chief.info.page").background(Brush.verticalGradient(
        0f to top, .42f to background,
    )).pointerInput(Unit) {
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false)
            if (down.position.x > 20.dp.toPx()) return@awaitEachGesture
            var distance = 0f
            val start = awaitHorizontalTouchSlopOrCancellation(down.id) { change, over ->
                if (over > 0f) {
                    distance = over
                    change.consume()
                }
            } ?: return@awaitEachGesture
            val finished = horizontalDrag(start.id) { change ->
                distance += change.position.x - change.previousPosition.x
                change.consume()
            }
            if (finished && distance >= 72.dp.toPx()) back()
        }
    }.statusBarsPadding()) {
        ChiefInfoContent(session, title, { close(); open(it) }, message, mock)
        IconButton(onClick = close, modifier = Modifier.padding(start = 16.dp).size(44.dp)
            .clip(CircleShape).background(chiefCapsule.copy(alpha = .78f)).testTag("chief.info.back")) {
            Icon(Icons.Default.ChevronLeft, "Back", Modifier.size(28.dp))
        }
    }
}

@Composable
private fun ChiefInfoCard(content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxWidth().padding(top = 20.dp).clip(RoundedCornerShape(26.dp))
        .background(if (chiefDarkMode) Color(0xff1c1c1e) else Color(0xfff2f2f7))
        .padding(horizontal = 20.dp), content = content)
}

@Composable
private fun ChiefInfoContent(
    session: ChiefSession, title: String, open: (String) -> Unit, message: () -> Unit, mock: Boolean,
) {
    val prefs = LocalPrefs.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var muted by remember(session.muteKey) { mutableStateOf(prefs.getBoolean(session.muteKey, false)) }
    var receipts by remember(session.readKey) { mutableStateOf(prefs.getBoolean(session.readKey, true)) }
    var agreed by remember(session.engine) { mutableStateOf(session.agreed) }
    var reportError by remember { mutableStateOf<String?>(null) }
    var saving by remember { mutableStateOf(false) }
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

    val dark = chiefDarkMode
    val colors = MaterialTheme.colorScheme
    val secondary = colors.onSurfaceVariant
    val review = session.demo && !mock
    val offline = mock || session.macId == null || session.state == ChiefState.OFFLINE
    val working = session.typing || session.stream.isNotBlank()
    val action = colors.onBackground.copy(alpha = .07f)
    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 16.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Box(Modifier.size(80.dp).clip(CircleShape).background(Brush.verticalGradient(
            if (dark) listOf(Color(0xff56566b), Color(0xff303043))
            else listOf(Color(0xffa7adc1), Color(0xff888fa5)))).testTag("chief.settings.avatarImage"),
            contentAlignment = Alignment.Center) {
            Text(chiefAvatar(engine.avatar), color = Color.White, fontSize = 36.sp, fontWeight = FontWeight.Medium)
        }
        Text(title, fontSize = 28.sp, lineHeight = 34.sp, fontWeight = FontWeight.Bold,
            textAlign = TextAlign.Center, modifier = Modifier.padding(top = 4.dp).testTag("chief.settings.title"))
        Text(when {
            review -> "Runs in the review demo"
            offline -> "Not connected to your Mac"
            working -> "Working on your Mac"
            else -> "Runs on your Mac"
        }, color = secondary, fontSize = 15.sp, lineHeight = 20.sp, textAlign = TextAlign.Center,
            modifier = Modifier.padding(top = 2.dp).testTag("chief.settings.status"))
        if (options.avatarSupported && !session.demo) {
            TextButton(onClick = { avatarDraft = engine.avatar.takeUnless { it == "C" }.orEmpty(); avatarEditor = true }) {
                Text("Edit Avatar")
            }
        }
        Row(Modifier.padding(top = 16.dp), horizontalArrangement = Arrangement.spacedBy(20.dp)) {
            val round = Modifier.size(48.dp).clip(CircleShape).background(action)
            IconButton(onClick = message, modifier = round.testTag("chief.info.message")) {
                Icon(Icons.Default.Message, "Message", Modifier.size(20.dp))
            }
            if (BuildConfig.DEBUG && !mock && (session.demo || prefs.getBoolean("calls", false) || prefs.getBoolean("voice", false))) {
                IconButton(onClick = { open("chief-call") }, modifier = round) {
                    Icon(Icons.Default.Call, "Call", Modifier.size(20.dp))
                }
            }
            IconButton(onClick = session::stop, enabled = working && (!offline || review),
                modifier = round.testTag("chief.settings.stop")) {
                Icon(Icons.Default.Stop, "Stop")
            }
        }
        ChiefInfoCard {
            if (review || mock || session.macId == null) {
                Text(if (review) "The review demo answers on this phone." else "Connect to your Mac to choose Chief’s model.",
                    color = secondary, fontSize = 17.sp, lineHeight = 21.sp,
                    modifier = Modifier.fillMaxWidth().padding(vertical = 14.dp))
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
        }
        if (saving) CmuxSpinner(Modifier.size(18.dp).padding(top = 8.dp), role = "button")
        reportError?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.fillMaxWidth().padding(top = 6.dp)) }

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
        ChiefInfoCard {
            ChiefInfoToggle("Hide Alerts", muted, "chief.settings.hideAlerts", session.demo || session.conversationId != null) {
                muted = it
                prefs.edit().putBoolean(session.muteKey, it).apply()
            }
            HorizontalDivider()
            ChiefInfoToggle("Send Read Receipts", receipts, "chief.settings.readReceipts", session.demo || session.conversationId != null) {
                receipts = it
                prefs.edit().putBoolean(session.readKey, it).apply()
            }
        }
        val footer = Modifier.fillMaxWidth().padding(start = 20.dp, end = 20.dp, top = 8.dp)
        Text("These settings apply to this phone.", color = secondary, fontSize = 13.sp, lineHeight = 16.sp, modifier = footer)
        ChiefInfoCard {
            ChiefInfoToggle(stringResource(R.string.ios_chief_mobile_chief_aiconsent_toggle), agreed, "chief.settings.aiConsent") {
                agreed = it
                if (it) session.grantConsent() else session.withdrawConsent()
            }
            HorizontalDivider()
            Row(Modifier.fillMaxWidth().heightIn(min = 52.dp).testTag("chief.settings.report").clickable {
                val intent = Intent(Intent.ACTION_SENDTO, Uri.parse("mailto:founders@cmux.com?subject=Report%20a%20Chief%20response"))
                runCatching { context.startActivity(intent) }.onFailure { session.notice = "Contact support at cmux.com/support." }
            }, verticalAlignment = Alignment.CenterVertically) {
                Text(stringResource(R.string.ios_chief_mobile_chief_report_title), fontSize = 17.sp)
            }
        }
        Text("Chief sends what you write, attach or say to ${engine.providerLabel}. With sharing off, Chief asks before your next message. Report a reply that’s offensive, harmful or wrong.",
            color = secondary, fontSize = 13.sp, lineHeight = 16.sp, modifier = footer)
        TextButton(onClick = {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse("https://cmux.com/privacy-policy"))
            runCatching { context.startActivity(intent) }.onFailure { session.notice = "Privacy Policy is at cmux.com/privacy-policy." }
        }, modifier = Modifier.align(Alignment.Start)) { Text("Privacy Policy") }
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
private fun ChiefInfoToggle(label: String, checked: Boolean, tag: String, enabled: Boolean = true, onChange: (Boolean) -> Unit) {
    Row(Modifier.fillMaxWidth().heightIn(min = 52.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f), fontSize = 17.sp)
        Switch(checked, onCheckedChange = onChange, enabled = enabled, modifier = Modifier.testTag(tag),
            colors = SwitchDefaults.colors(checkedTrackColor = Color(0xff34c759), checkedThumbColor = Color.White))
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
