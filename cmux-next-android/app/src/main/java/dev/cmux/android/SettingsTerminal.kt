package dev.cmux.android

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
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
import androidx.compose.runtime.saveable.rememberSaveable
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
internal fun SettingsTerminal(page: String, go: (String) -> Unit, sizingMacID: String? = null) {
    val prefs = settingsPrefs()
    val colors = MaterialTheme.colorScheme
    val size = prefs.getInt("terminalFontSize", 12).coerceIn(9, 24)
    when (page) {
        "key-bar" -> SettingsKeyBar()
        "sizing" -> if (sizingMacID == null) SettingsSizing(go) else SizingMacDetail(sizingMacID, go)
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
                SettingsToggle("Fit to Phone", "fitToPhone")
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


/** Pure roster states used by the terminal sizing Mac chooser. */
internal enum class SizingRosterState { LOADING, EMPTY, READY }

internal fun sizingRosterState(loading: Boolean, macs: List<IdentityMac>): SizingRosterState = when {
    loading && macs.isEmpty() -> SizingRosterState.LOADING
    macs.isEmpty() -> SizingRosterState.EMPTY
    else -> SizingRosterState.READY
}

internal fun sizingSelectedMac(selected: String?, macs: List<IdentityMac>): String? =
    selected?.takeIf { id -> macs.any { it.id == id } } ?: macs.firstOrNull()?.id

/** Keep duplicate Mac names readable without putting wire IDs in the request. */
internal fun sizingMacLabels(macs: List<IdentityMac>): Map<String, String> =
    deviceLabels(macs.map(IdentityMac::asSettingsDevice))


private val hostSizeModes = linkedMapOf(
    "smallest" to "Fit the Smallest Viewer",
    "mac" to "Prefer This Mac",
    "latest" to "Prefer the Active Device",
    "priority" to "Priority Order",
)

internal fun validHostSizeToken(token: String): Boolean = HostSizingPolicy.isValidToken(token)

internal fun hostSizeDeviceToken(id: String): String = HostSizingPolicy.deviceToken(id)

/** Same ordering contract as TerminalSizingPresentation.orderRows on iOS. */
internal fun normalizedHostSizeOrder(
    stored: List<String>, thisDeviceId: String?, visibleTokens: List<String> = emptyList(),
): List<String> = normalizeHostSizingOrder(stored, thisDeviceId, visibleTokens)

internal fun hostSizeMode(value: String?): String = HostSizingMode.fromWire(value).wire

internal fun hostSizePolicy(data: JSONObject): Pair<String, List<String>> {
    val info = HostSizingPolicyInfo.fromJson(data) ?: throw IllegalArgumentException("invalid host size policy")
    return info.policy.mode.wire to info.policy.order
}

/** Participant IDs are retained for the Connected Devices sheet when the live stream is wired. */
internal fun hostSizeMacParticipants(data: JSONObject): Set<String> =
    HostSizingPolicyInfo.fromJson(data)?.macParticipants.orEmpty()

private fun hostSizeError(error: Throwable, loading: Boolean): String {
    val forbidden = (error as? LiveError)?.code == "forbidden"
    return if (!loading && forbidden) {
        "This Mac's cmux doesn't take sizing changes yet. Update cmux on the Mac."
    } else if (loading) {
        "Couldn’t load the sizing policy."
    } else {
        "The Mac didn’t confirm the change."
    }
}

@Composable
private fun SettingsSizing(go: (String) -> Unit) {
    val prefs = settingsPrefs()
    val demo = LocalDemo.current
    if (demo) {
        val roster = demoSettingsMacs(prefs)
        DemoSizingMacChooser(roster, prefs, go)
    } else {
        LiveSizingMacChooser(go)
    }
}

@Composable
private fun DemoSizingMacChooser(roster: List<IdentityMac>, prefs: android.content.SharedPreferences, go: (String) -> Unit) {
    val labels = sizingMacLabels(roster)
    val state = sizingRosterState(loading = false, roster)
    SizingMacChooserSection(roster, labels, null, state) { go("sizing-mac:$it") }
}

@Composable
private fun LiveSizingMacChooser(go: (String) -> Unit) {
    val live = LocalLive.current
    val identity = LocalIdentity.current
    val loading by live.loading.collectAsState()
    val liveRoster by live.macs.collectAsState()
    var accountRoster by remember { mutableStateOf<List<IdentityMac>?>(null) }
    LaunchedEffect(identity, liveRoster) {
        try {
            accountRoster = identity.macs()
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            accountRoster = liveRoster
        }
    }
    val roster = accountRoster ?: liveRoster
    val labels = sizingMacLabels(roster)
    val state = sizingRosterState(loading || accountRoster == null, roster)
    SizingMacChooserSection(roster, labels, null, state) { go("sizing-mac:$it") }
}

@Composable
private fun SizingMacDetail(macID: String, go: (String) -> Unit) {
    val prefs = settingsPrefs()
    val demo = LocalDemo.current
    val identity = LocalIdentity.current
    if (demo) {
        val mac = demoSettingsMacs(prefs).firstOrNull { it.id == macID }
        if (mac == null) {
            SettingsGroup("Terminal Size When Shared") { SettingsItem("No Macs.") }
        } else {
            DemoSizingPolicyEditor(mac.id, sizingMacLabels(listOf(mac))[mac.id] ?: mac.name, prefs)
        }
        return
    }
    val live = LocalLive.current
    val statuses by live.status.collectAsState()
    var mac by remember(macID) { mutableStateOf<IdentityMac?>(null) }
    var loading by remember(macID) { mutableStateOf(true) }
    LaunchedEffect(identity, macID) {
        loading = true
        try {
            mac = identity.macs().firstOrNull { it.id == macID }
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            mac = null
        } finally {
            loading = false
        }
    }
    if (loading) {
        SettingsGroup("Terminal Size When Shared") { SettingsItem("Loading Macs…") }
        return
    }
    val selected = mac
    if (selected == null) {
        SettingsGroup("Terminal Size When Shared") { SettingsItem("This Mac is no longer in your account.") }
        return
    }
    val labels = sizingMacLabels(listOf(selected))
    val connected = statuses[macID] == LiveStatus.CONNECTED && identity.isPaired(macID)
    LiveSizingPolicyEditor(
        macID = macID,
        title = labels[macID] ?: selected.name,
        connected = connected,
        connectionHint = when {
            !identity.isPaired(macID) -> "Pair this Mac before changing its sizing policy."
            !selected.online -> "This Mac is offline. Connect it to change its sizing policy."
            else -> "Connect to this Mac to change its sizing policy."
        },
    )
}

@Composable
private fun SizingMacChooserSection(
    roster: List<IdentityMac>, labels: Map<String, String>, selected: String?, state: SizingRosterState,
    onSelect: (String) -> Unit,
) {
    SettingsGroup(
        title = "Terminal Size When Shared",
        footer = "How a terminal is sized when this device and other devices show it at once. Each Mac keeps its own setting.",
    ) {
        when (state) {
            SizingRosterState.LOADING -> {
                Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                    Text("Loading Macs…", Modifier.padding(start = 12.dp), color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            SizingRosterState.EMPTY -> SettingsItem("No Macs.", detail = "Sign in and pair a Mac to change its sizing policy.")
            SizingRosterState.READY -> roster.forEach { mac ->
                val detail = when {
                    !mac.online -> mac.offlineReason?.replace('_', ' ') ?: "Offline"
                    else -> "Online"
                }
                SettingsItem(
                    title = labels[mac.id] ?: mac.name,
                    value = if (selected == mac.id) "✓" else null,
                    detail = detail,
                ) { onSelect(mac.id) }
            }
        }
    }
}

@Composable
private fun DemoSizingPolicyEditor(macID: String, title: String, prefs: android.content.SharedPreferences) {
    val modeKey = "demoSizing.$macID"
    val orderKey = "demoSizingOrder.$macID"
    var mode by remember(macID) { mutableStateOf(hostSizeMode(prefs.getString(modeKey, "smallest"))) }
    var order by remember(macID) {
        mutableStateOf(prefs.getString(orderKey, "mac,device:android,device:other").orEmpty().split(',').filter { it.isNotBlank() })
    }
    SettingsGroup(title = title, footer = hostSizeExplanation(mode)) {
        hostSizeModes.forEach { (value, label) ->
            SettingsItem(label, if (mode == value) "✓" else null) {
                mode = value
                if (value == "priority" && order.isEmpty()) order = normalizedHostSizeOrder(emptyList(), "android")
                prefs.edit().putString(modeKey, mode).putString(orderKey, order.joinToString(",")).apply()
            }
        }
    }
    if (mode == "priority") SettingsGroup("Priority Order") {
        order.forEachIndexed { index, token ->
            ReorderSettingsItem(hostSizeOrderLabel(token), index, order.size, { destination ->
                order = moveSettingsKey(order, index, destination)
                prefs.edit().putString(orderKey, order.joinToString(",")).apply()
            })
        }
    }
}

private fun hostSizeExplanation(mode: String): String = HostSizingMode.fromWire(mode).explanation

private fun hostSizeOrderLabel(token: String, thisDeviceID: String? = "android"): String = when (token) {
    "mac" -> "This Mac"
    thisDeviceID?.let(::hostSizeDeviceToken) -> "This phone"
    else -> "Another device"
}

@Composable
private fun LiveSizingPolicyEditor(macID: String, title: String, connected: Boolean, connectionHint: String) {
    val live = LocalLive.current
    val identity = LocalIdentity.current
    var loading by remember(macID) { mutableStateOf(false) }
    var saving by remember(macID) { mutableStateOf(false) }
    var mode by remember(macID) { mutableStateOf<String?>(null) }
    var order by remember(macID) { mutableStateOf(emptyList<String>()) }
    var confirmed by remember(macID) { mutableStateOf<Pair<String, List<String>>?>(null) }
    var queued by remember(macID) { mutableStateOf<Pair<String, List<String>>?>(null) }
    var saveError by remember(macID) { mutableStateOf<String?>(null) }
    var loadError by remember(macID) { mutableStateOf<String?>(null) }
    var saveEpoch by remember(macID) { mutableStateOf(0L) }
    val scope = rememberCoroutineScope()
    var thisDeviceID by remember(macID) { mutableStateOf<String?>(null) }

    LaunchedEffect(identity, macID) {
        try {
            thisDeviceID = identity.deviceId()
        } catch (error: CancellationException) {
            throw error
        } catch (_: Exception) {
            thisDeviceID = null
        }
    }

    suspend fun reload() {
        if (!connected) {
            if (mode == null) loadError = connectionHint
            return
        }
        if (mode == null) loading = true
        val epoch = saveEpoch
        try {
            val data = live.request("get-host-size-policy", macId = macID)
            val fresh = hostSizePolicy(data)
            if (epoch != saveEpoch || saving || queued != null) {
                if (mode == null) {
                    mode = fresh.first
                    order = fresh.second
                    confirmed = fresh
                }
            } else {
                mode = fresh.first
                order = fresh.second
                confirmed = fresh
                loadError = null
            }
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            if (mode == null) loadError = hostSizeError(error, loading = true)
        } finally {
            loading = false
        }
    }

    val queue = remember(macID, live) {
        HostSizePolicySaveQueue(
            send = { pending ->
                val payload = JSONObject().put("mode", pending.first).put("order", JSONArray(pending.second))
                hostSizePolicy(live.request("set-host-size-policy", JSONObject().put("policy", payload), macId = macID))
            },
            onConfirmed = { actual ->
                confirmed = actual
                if (queued == null) {
                    mode = actual.first
                    order = actual.second
                }
            },
            onNewestFailure = { error ->
                saveError = hostSizeError(error, loading = false)
                confirmed?.let { (confirmedMode, confirmedOrder) -> mode = confirmedMode; order = confirmedOrder }
            },
        )
    }

    fun enqueue(next: Pair<String, List<String>>) {
        val optimistic = hostSizeMode(next.first) to next.second.filter(::validHostSizeToken).take(32)
        mode = optimistic.first
        order = optimistic.second
        queued = optimistic
        saveError = null
        if (!queue.offer(optimistic)) return
        saving = true
        saveEpoch += 1
        scope.launch {
            try { queue.drain() } finally {
                saving = false
                queued = null
                saveEpoch += 1
            }
        }
    }

    LaunchedEffect(macID, connected) { reload() }
    val currentMode = mode
    val visibleOrder = normalizedHostSizeOrder(order, thisDeviceID)
    SettingsGroup(title = title, footer = saveError ?: currentMode?.let(::hostSizeExplanation).orEmpty()) {
        if (!connected && currentMode == null) SettingsItem(connectionHint)
        if (loading || saving) LinearProgressIndicator(Modifier.fillMaxWidth())
        loadError?.let { error ->
            Box(Modifier.testTag("sizing.retry")) {
                SettingsItem(error, "Retry") { scope.launch { reload() } }
            }
        }
        if (currentMode != null) {
            Box(Modifier.testTag("sizing.mode")) {
                hostSizeModes.forEach { (value, label) ->
                    SettingsItem(label, if (currentMode == value) "✓" else null) {
                        val nextOrder = if (value == "priority" && order.isEmpty()) visibleOrder else order
                        enqueue(value to nextOrder)
                    }
                }
            }
        }
    }
    if (currentMode == "priority") SettingsGroup("Priority Order") {
        visibleOrder.forEachIndexed { index, token ->
            Box(Modifier.testTag("sizing.order.${index + 1}")) {
                ReorderSettingsItem(hostSizeOrderLabel(token, thisDeviceID), index, visibleOrder.size, { destination ->
                    enqueue("priority" to moveSettingsKey(visibleOrder, index, destination))
                })
            }
        }
    }
}
