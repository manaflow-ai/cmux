package dev.cmux.android

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.withStyle
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

internal const val defaultSettingsKeys = "joystick,select,control,option,command,shift,paste,tab,esc,enter," +
    "ctrl-c,ctrl-d,launcher-claude,launcher-codex,launcher-ollama,up,down,left,right,ctrl-l," +
    "symbol-126,symbol-36,symbol-47,symbol-64,symbol-124,ctrl-z,home,end,pageup,pagedown,zoom-out,zoom-in,hide-toolbar"

private val keyNames = mapOf(
    "joystick" to "Joystick", "select" to "Select", "control" to "Control", "option" to "Option",
    "command" to "Command", "shift" to "Shift", "paste" to "Paste", "tab" to "Tab",
    "esc" to "Esc", "up" to "Up", "down" to "Down", "left" to "Left", "right" to "Right",
) + terminalExtraKeyNames

internal fun settingsKeys(saved: String?): List<String> =
    saved.orEmpty().split(',').filter { it in keyNames }.distinct().ifEmpty { defaultSettingsKeys.split(',') }

internal fun <T> moveSettingsKey(items: List<T>, from: Int, to: Int): List<T> {
    if (from !in items.indices || to !in items.indices) return items
    return items.toMutableList().apply { add(to, removeAt(from)) }
}

@Composable
internal fun SettingsTerminal(page: String, go: (String) -> Unit) {
    val prefs = settingsPrefs()
    val colors = MaterialTheme.colorScheme
    val size = prefs.getInt("terminalFontSize", 12).coerceIn(9, 24)
    when (page) {
        "key-bar" -> SettingsKeyBar()
        "sizing" -> SettingsSizing()
        else -> {
            SettingsGroup(stringResource(R.string.ios_chief_mobile_chief_colors_text)) {
                Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text("Font size", Modifier.weight(1f), fontSize = 17.sp, color = colors.onSurface)
                    Text("$size pt", color = colors.onSurfaceVariant)
                    IconButton(onClick = { prefs.edit().putInt("terminalFontSize", size - 1).apply() }, enabled = size > 9) {
                        Icon(Icons.Default.Remove, "Decrease font size")
                    }
                    IconButton(onClick = { prefs.edit().putInt("terminalFontSize", size + 1).apply() }, enabled = size < 24) {
                        Icon(Icons.Default.Add, "Increase font size")
                    }
                }
                TerminalFontSample(size)
                SettingsChoice("Font", "terminalFont", mapOf("monospace" to "Monospace",
                    "sans-serif-monospace" to "Sans mono", "serif-monospace" to "Serif mono"), "monospace")
                SettingsChoice("Theme", "terminalTheme", mapOf("system" to "System", "dark" to "Dark", "light" to "Light", "mac" to "Match Mac"), "system")
            }
            SettingsGroup("Session") {
                SettingsItem("Terminal Size When Shared", detail = "Which device controls a shared terminal’s size.") { go("sizing") }
                SettingsToggle("Fit to Phone", "fitToPhone", default = true)
                SettingsToggle("Predictive echo", "predictiveEcho",
                    detail = "Show typing immediately and underline it until your Mac confirms it.")
                SettingsToggle("Jump to Bottom Button", "terminalJumpToBottom", true,
                    "Show above the composer when you scroll up.")
            }
            SettingsGroup(stringResource(R.string.ios_design_codeboxes_label)) {
                SettingsToggle("Wrap code and diff lines", "wrapCode")
                SettingsToggle("Key clicks", "keyClicks", true)
                SettingsItem("Key bar") { go("key-bar") }
            }
        }
    }
}

@Composable
private fun TerminalFontSample(size: Int) {
    val shape = RoundedCornerShape(12.dp)
    val dim = Color(0xff8e8e93)
    val animated by animateFloatAsState(size.toFloat(), label = "Terminal preview size")
    BoxWithConstraints(
        Modifier.fillMaxWidth().padding(16.dp, 8.dp)
            .background(Color(0xff0b0b0d), shape).border(.5.dp, Color.White.copy(alpha = .08f), shape)
            .padding(14.dp, 12.dp).clearAndSetSemantics { contentDescription = "Preview at $size points" },
    ) {
        val limit = maxWidth.value / (26 * .61f * LocalDensity.current.fontScale)
        val points = animated.coerceAtMost(limit).coerceAtLeast(animated / 2)
        Column(verticalArrangement = Arrangement.spacedBy((points * .35f).dp)) {
            @Composable
            fun line(vararg runs: Pair<String, Color>) {
                Text(
                    buildAnnotatedString {
                        runs.forEach { (text, color) -> withStyle(SpanStyle(color = color)) { append(text) } }
                    },
                    fontFamily = FontFamily.Monospace, fontSize = points.sp, lineHeight = (points * 1.18f).sp,
                    maxLines = 1, softWrap = false,
                )
            }
            line("~/cmux" to Color(0xff64d2ff), " $ " to dim, "swift build" to Color(0xffe6e6e6))
            line("Building for debugging..." to dim)
            line("Build complete! " to Color(0xff30d158), "(2.41s)" to dim)
        }
    }
}

@Composable
private fun SettingsKeyBar() {
    val prefs = settingsPrefs()
    val keys = settingsKeys(prefs.getString("keyBar", null))
    fun save(next: List<String>) {
        if (next.isNotEmpty()) prefs.edit().putString("keyBar", next.joinToString(",")).apply()
    }
    SettingsGroup("Keys", "Keep at least one key on the bar.") {
        keys.forEachIndexed { index, id ->
            val name = keyNames.getValue(id)
            ReorderSettingsItem(name, index, keys.size, { save(moveSettingsKey(keys, index, it)) }) {
                IconButton(onClick = { save(keys - id) }, enabled = keys.size > 1) {
                    Icon(Icons.Default.RemoveCircleOutline, "Remove $name")
                }
            }
        }
    }
    val hidden = keyNames.keys - keys.toSet()
    if (hidden.isNotEmpty()) SettingsGroup("Add keys") {
        hidden.forEach { id -> SettingsItem(keyNames.getValue(id), "+") { save(keys + id) } }
    }
    SettingsGroup {
        SettingsItem("Reset to defaults") { prefs.edit().remove("keyBar").apply() }
    }
}

@Composable
private fun ReorderSettingsItem(
    label: String,
    index: Int,
    count: Int,
    move: (Int) -> Unit,
    trailing: @Composable () -> Unit = {},
) {
    Row(Modifier.fillMaxWidth().padding(start = 20.dp, end = 10.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f), fontSize = 17.sp, color = MaterialTheme.colorScheme.onSurface)
        IconButton(onClick = { move(index - 1) }, enabled = index > 0) { Icon(Icons.Default.KeyboardArrowUp, "Move $label up") }
        IconButton(onClick = { move(index + 1) }, enabled = index < count - 1) { Icon(Icons.Default.KeyboardArrowDown, "Move $label down") }
        trailing()
    }
}

@Composable
private fun SettingsSizing() {
    val prefs = settingsPrefs()
    if (!LocalDemo.current) {
        LiveSettingsSizing()
        return
    }
    val mode = prefs.getString("demoSizing", "smallest")
    val modes = mapOf("smallest" to "Fit the Smallest Viewer", "mac" to "Prefer This Mac",
        "latest" to "Prefer the Active Device", "priority" to "Priority Order")
    val footer = when (mode) {
        "mac" -> "The Mac keeps its size. Scroll horizontally to see the entire terminal."
        "latest" -> "The last device you used sets the size."
        "priority" -> "The first device showing this terminal sets the size."
        else -> "The terminal fits on every device showing it."
    }
    SettingsGroup("Terminal Size When Shared", footer) {
        SettingsChoice("Size", "demoSizing", modes, "smallest")
    }
    if (mode == "priority") {
        val order = prefs.getString("demoSizingOrder", "Mac,This phone,Other devices").orEmpty().split(',')
        SettingsGroup("Priority Order") {
            order.forEachIndexed { index, label ->
                ReorderSettingsItem(label, index, order.size, { next ->
                    prefs.edit().putString("demoSizingOrder", moveSettingsKey(order, index, next).joinToString(",")).apply()
                })
            }
        }
    }
}

@Composable
private fun LiveSettingsSizing() {
    val live = LocalLive.current
    val identity = LocalIdentity.current
    val macId by live.macId.collectAsState()
    val macs by live.macs.collectAsState()
    val statuses by live.status.collectAsState()
    val owner = macId
    if (owner == null || statuses[owner] != LiveStatus.CONNECTED || !identity.isPaired(owner)) {
        SettingsGroup("Terminal Size When Shared") {
            SettingsItem("Connect to a Mac to change its sizing policy.")
        }
        return
    }
    key(owner) {
        var busy by remember { mutableStateOf(false) }
        var selection by remember { mutableStateOf<String?>(null) }
        var order by remember { mutableStateOf(emptyList<String>()) }
        var thisDevice by remember { mutableStateOf<String?>(null) }
        var message by remember { mutableStateOf<String?>(null) }
        val scope = rememberCoroutineScope()
        val choices = mapOf(
            "smallest" to "Fit the Smallest Viewer", "mac" to "Prefer This Mac",
            "latest" to "Prefer the Active Device", "priority" to "Priority Order",
        )
        suspend fun request(choice: String? = null, newOrder: List<String> = order) {
            if (busy || owner != live.macId.value || live.status.value[owner] != LiveStatus.CONNECTED || !identity.isPaired(owner)) return
            busy = true
            message = null
            try {
                val data = if (choice == null) {
                    thisDevice = "device:" + identity.deviceId()
                    live.request("get-host-size-policy", macId = owner)
                } else {
                    val payload = JSONObject().put("mode", choice).put("order", JSONArray(newOrder))
                    live.request("set-host-size-policy", JSONObject().put("policy", payload), macId = owner)
                }
                val policy = data.getJSONObject("policy")
                val stored = policy.optJSONArray("order") ?: JSONArray()
                order = List(stored.length()) { stored.getString(it) }
                selection = policy.optString("mode").takeIf { it in choices } ?: "smallest"
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                message = if (choice == null) "Couldn’t load the sizing policy." else "The Mac didn’t confirm the change."
            } finally {
                busy = false
            }
        }
        LaunchedEffect(owner) { request() }
        val visible = (order + listOfNotNull("mac", thisDevice)).distinct().take(32)
        SettingsGroup(macs.firstOrNull { it.id == owner }?.name ?: "This Mac") {
            if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
            message?.let { SettingsItem(it, "Retry") { scope.launch { request() } } }
            if (selection != null) {
                choices.forEach { (mode, title) ->
                    SettingsItem(title, if (selection == mode) "✓" else null) {
                        if (mode != selection) scope.launch {
                            request(mode, if (mode == "priority" && order.isEmpty()) visible else order)
                        }
                    }
                }
            }
        }
        if (selection == "priority") SettingsGroup("Priority Order") {
            visible.forEachIndexed { index, token ->
                val title = when (token) {
                    "mac" -> "This Mac"
                    thisDevice -> "This phone"
                    else -> "Another device"
                }
                ReorderSettingsItem("${index + 1}. $title", index, visible.size, { to ->
                    scope.launch { request("priority", moveSettingsKey(visible, index, to)) }
                })
            }
        }
    }
}
