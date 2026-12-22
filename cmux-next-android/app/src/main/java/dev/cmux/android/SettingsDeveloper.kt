package dev.cmux.android

import android.app.Activity
import android.content.ClipData
import android.content.Intent
import android.content.SharedPreferences
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.view.FrameMetrics
import android.view.Window
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.progressSemantics
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Science
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.zIndex
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathMeasure
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.inset
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.FileProvider
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.launch
import kotlinx.coroutines.CancellationException
import org.json.JSONArray
import java.io.File
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.net.URI
import java.net.URISyntaxException

internal data class DeveloperVariant(
    val name: String,
    val title: String,
    val default: String,
    val options: Map<String, String>,
) {
    val key get() = "devswitch.$name"
    fun selected(value: String?) = value?.takeIf { it in options } ?: default
    fun availableIn(demo: Boolean) = demo || name != "billing.enabled"
}

private fun variant(name: String, title: String, default: String, vararg choices: Pair<String, String>) =
    DeveloperVariant(name, title, default, choices.toMap())

// CmuxMobileModel/DevSwitches/DevSwitchCatalog.swift order. The JVM test checks these
// entries against the shared checkout's declarations, including defaults and choices.
internal val developerVariants = listOf(
    variant("shell.toolbarPlacement", "Toolbar Placement", "top",
        "top" to "Top",
        "bottom" to "Bottom (thumb row)",
    ),
    variant("tabs.history", "Tab History", "dock",
        "dock" to "Thumb Dock",
        "today" to "Today",
        "split" to "Split Back",
        "address" to "Address Pill",
        "hold" to "Hold Back",
    ),
    variant("tabs.liveNeighbors", "Live Neighbor Tabs", "on",
        "on" to "On",
        "off" to "Off (snapshots)",
    ),
    variant("tabs.newTabMenu", "New Tab Menu", "on",
        "on" to "Chip menu",
        "off" to "Old chip (stops at last tab)",
    ),
    variant("tabs.newTabNow", "Instant New Tab", "on",
        "on" to "Open at once",
        "off" to "Wait for the Mac",
    ),
    variant("tabs.quickSlide", "Quick Slide", "dock",
        "dock" to "Fisheye dock",
        "scrub" to "Hold-and-scrub strip",
        "rail" to "Edge index rail",
        "drop" to "Pull-down tab drawer",
        "fling" to "Momentum fling",
        "off" to "Off",
    ),
    variant("billing.enabled", "Billing", "off",
        "off" to "Off (as v1 ships)",
        "on" to "On (demo plans)",
    ),
    variant("features.feed", "Feed", "off",
        "off" to "Off (hidden, as Release)",
        "on" to "On (tab, routes and loads)",
    ),
    variant("chat.gallery", "Agent Chat Gallery", "off",
        "off" to "Off",
        "on" to "On (opens at launch)",
    ),
    variant("workspaces.liveStructure", "Workspaces Live Structure", "off",
        "off" to "Off (reorders wait for rest)",
        "on" to "On (next frame, animated, anchored)",
    ),
    variant("debug.linkOverlay", "Link Overlay", "off",
        "off" to "Off",
        "on" to "On (path, RTT, echo)",
    ),
    variant("ui.spinner", "Spinner (all roles)", "auto",
        "auto" to "Per role",
        "spokes" to "Spokes",
        "dots" to "Dots",
        "chevron" to "Chevron (cmux)",
        "classic" to "Classic (before)",
    ),
    variant("ui.spinner.page", "Spinner: page loading", "spokes",
        "spokes" to "Spokes",
        "dots" to "Dots",
        "chevron" to "Chevron (cmux)",
        "classic" to "Classic (before)",
    ),
    variant("ui.spinner.inline", "Spinner: inline", "spokes",
        "spokes" to "Spokes",
        "dots" to "Dots",
        "chevron" to "Chevron (cmux)",
        "classic" to "Classic (before)",
    ),
    variant("ui.spinner.button", "Spinner: button", "spokes",
        "spokes" to "Spokes",
        "dots" to "Dots",
        "chevron" to "Chevron (cmux)",
        "classic" to "Classic (before)",
    ),
    variant("ui.spinner.thinking", "Spinner: agent thinking", "dots",
        "spokes" to "Spokes",
        "dots" to "Dots",
        "chevron" to "Chevron (cmux)",
        "classic" to "Classic (before)",
    ),
    variant("ui.spinner.connecting", "Spinner: reaching a Mac", "spokes",
        "spokes" to "Spokes",
        "dots" to "Dots",
        "chevron" to "Chevron (cmux)",
        "classic" to "Classic (before)",
    ),
    variant("stress.mockAgents", "Mock Agent Stress", "off",
        "off" to "Off",
        "on" to "On",
    ),
    variant("features.screenSharing", "Screen Sharing", "off",
        "off" to "Hidden (as v1 ships)",
        "on" to "Shown",
    ),
    variant("features.claudeTeams", "Launch Claude Teams", "off",
        "off" to "Hidden (as v1 ships)",
        "on" to "Shown",
    ),
    variant("features.codexTeams", "Launch Codex Teams", "off",
        "off" to "Hidden (as v1 ships)",
        "on" to "Shown",
    ),
    variant("features.chiefCalls", "Chief Calls", "off",
        "off" to "Hidden (as v1 ships)",
        "on" to "Shown",
    ),
    variant("features.webrtcTransport", "WebRTC Transport", "off",
        "off" to "Hidden (as v1 ships)",
        "on" to "Shown",
    ),
    variant("features.matchMacTheme", "Match Mac Theme", "off",
        "off" to "Hidden (as v1 ships)",
        "on" to "Shown",
    ),
    variant("features.longPressMenus", "Long-Press Menus", "off",
        "off" to "Hidden (as v1 ships)",
        "on" to "Shown",
    ),
    variant("tabs.quickSlideLanding", "Quick Slide Landing", "snapshot",
        "snapshot" to "Frozen picture, opens at the end",
        "early" to "Frozen picture, opens at the lift",
        "live" to "Live card, opens at the end",
    ),
    variant("features.voice", "Voice Mode", "off",
        "off" to "Hidden (as v1 ships)",
        "on" to "Shown",
    ),
    variant("browser.keybar", "Browser Key Bar", "groups",
        "groups" to "Glass Groups",
        "capsule" to "One Capsule",
        "caps" to "Key Caps",
    ),
    variant("telemetry.uplink", "Telemetry uplink", "off",
        "off" to "Off (Debug builds send nothing)",
        "on" to "On (unavailable on Android)",
    ),
    variant("chat.telegram", "Agent Chat: Telegram-style List", "off",
        "off" to "Off (collection view)",
        "on" to "On",
    ),
    variant("perf.dashboard", "Perf Dashboard", "off",
        "off" to "Off",
        "on" to "On this device",
    ),
    variant("chat.list", "Chat List", "steady",
        "steady" to "Steady (exact heights first)",
        "steady-trust" to "Steady, no first-show check",
        "classic" to "Classic",
    ),
    variant("chat.pace", "Chat Streaming Pace", "smooth",
        "smooth" to "Smooth (even pace)",
        "off" to "Off (as it arrives)",
    ),
    variant("perf.monitor", "Performance Monitor", "off",
        "off" to "Off",
        "on" to "On",
    ),
    variant("workspaces.firstList", "Workspaces First List", "pages",
        "pages" to "First page, then the rest",
        "whole" to "Whole list in one reply",
    ),
    variant("workspaces.paging", "Workspaces Paging", "100",
        "100" to "100 workspaces a page",
        "off" to "Every workspace at once",
    ),
    variant("workspaces.fastScrollHold", "Workspaces Fast Scroll Hold", "off",
        "off" to "Off (every change at once)",
        "on" to "On (structure waits for a fast scroll to slow)",
        "list" to "List applies only (the Mac's trees do not wait)",
    ),
    variant("workspaces.liveCopies", "Workspaces Live Copies", "after",
        "after" to "After the apply (only the rows that left)",
        "before" to "Before the apply (every row that might leave)",
    ),
    variant("workspaces.liveCull", "Workspaces Live Cull", "on",
        "on" to "On (a list at rest gives the cells back)",
        "off" to "Off (cells stay until the next scroll)",
    ),
    variant("workspaces.rowDisk", "Workspaces Row Disk", "sqlite",
        "sqlite" to "SQLite (a table by row key)",
        "file" to "File (append-only, as before; from the next launch)",
    ),
    variant("workspaces.rowWindow", "Workspaces Row Window", "1000",
        "1000" to "1,000 workspaces in memory",
        "300" to "300 workspaces in memory",
        "off" to "Every workspace in memory",
    ),
    variant("tabs.contentPaging", "Swipe Between Tabs", "on",
        "on" to "On",
        "off" to "Off (strip and grid only)",
    ),
    variant("onboarding.permissions", "Permissions Page", "off",
        "off" to "Off",
        "checklist" to "Checklist (recommended)",
        "cards" to "Cards",
        "recommended" to "Recommended",
        "minimal" to "Minimal",
    ),
    variant("palette.style", "Command Palette Style", "sheet",
        "sheet" to "Sheet (today)",
        "spotlight" to "A · Spotlight drop",
        "thumb" to "B · Thumb palette",
        "grid" to "C · Command grid",
        "detent" to "D · Detent sheet",
    ),
    variant("workspaces.knob", "Workspaces Scroll Indicator", "app",
        "app" to "Drawn by the app: the place in the whole list",
        "length" to "The system's, on a list as long as all its rows",
        "system" to "The system's: the place in the pages held",
        "proxy" to "The system's, of an empty scroll view over the list",
    ),
    variant("conversation.knob", "Conversation Scroll Indicator", "app",
        "app" to "Drawn by the app: the place in the conversation reached so far",
        "system" to "The system's: the place in the messages held",
    ),
    variant("tabs.pageMenu", "Page Menu", "full",
        "full" to "Same rows as the tab drawer",
        "page" to "A: the page's own tools",
        "submenu" to "B: page tools + More submenu",
        "palette" to "C: four tools + All Actions…",
        "drawer" to "D: opens the tab drawer",
    ),
    variant("chat.jumpTop", "Chat Jump to Top", "pages",
        "pages" to "Scroll to oldest held turn",
        "swap" to "Slide down",
        "fade" to "Dissolve",
        "cut" to "Cut",
    ),
    variant("debug.caretTrace", "Caret Trace", "off",
        "off" to "Off",
        "on" to "On (rolling file)",
    ),
    variant("chat.indicator", "Chat Scroll Indicator", "app",
        "app" to "Drawn by cmux: the place in the whole chat (steady list)",
        "length" to "The system's, on a list as long as the whole chat (steady list)",
        "pages" to "The system's: the place in the turns held",
    ),
    variant("tabs.hiddenPause", "Pause Hidden Tab Pages", "off",
        "off" to "Off (as before)",
        "on" to "On",
    ),
    variant("workspaces.deflate", "Workspaces Compression", "auto",
        "auto" to "Ask the Mac for it",
        "off" to "Off (compare without it)",
    ),
    variant("workspaces.omitEmpty", "Workspaces Omit Empty", "auto",
        "auto" to "Ask the Mac for it",
        "off" to "Off (compare without it)",
    ),
    variant("workspaces.slim", "Workspaces Slim Rows", "auto",
        "auto" to "Ask the Mac for it",
        "v1" to "First slim row only (compare without v2)",
        "off" to "Off (compare without it)",
    ),
    variant("chat.pagesAhead", "Chat Pages Kept Ahead", "on",
        "on" to "On",
        "off" to "Off (read as you scroll)",
    ),
    variant("terminal.deflateStream", "Terminal Output Compression", "auto",
        "auto" to "Ask the Mac for it",
        "off" to "Off (compare without it)",
    ),
    variant("chat.stackStill", "Chat Rows Still as the Composer Settles", "on",
        "on" to "Composer placed by how the history came; stack frames use the list's height now",
        "off" to "Composer placed by the newest change; stack frames use the last laid-out height",
    ),
    variant("compose.icons", "New Workspace Icons", "tile",
        "tile" to "Bordered tile (today)",
        "bare" to "A · Bare glyph",
        "soft" to "B · Soft tile",
        "circle" to "C · Circle",
        "baseline" to "D · Title-aligned glyph",
        "filled" to "E · Filled glyph",
    ),
    variant("compose.glyphs", "New Workspace Glyphs", "symbols",
        "symbols" to "SF Symbols (today)",
        "sidebar" to "1 · Sidebar",
        "orbit" to "2 · Orbit",
        "pixel" to "3 · Pixel",
        "duotone" to "4 · Duotone",
        "prompt" to "5 · Prompt",
    ),
    variant("terminal.knob", "Cursor Knob Look", "bloom",
        "dot" to "Dot (before)",
        "chevrons" to "1 · Rim chevrons",
        "dial" to "2 · Dial notch",
        "knurl" to "3 · Grip ridges",
        "dpad" to "4 · Direction pad",
        "stick" to "5 · Thumbstick",
        "bloom" to "6 · Bloom on touch (shipped)",
    ),
    variant("tabs.workspacesIcon", "Workspaces Tab Icon", "panes",
        "stack" to "A · Terminal stack (cmux)",
        "panes" to "B · Split panes (cmux)",
        "sidebar" to "C · Vertical tabs (cmux)",
        "terminal" to "D · Terminal on window",
        "windows" to "E · Mac windows",
        "rail" to "F · Sidebar squares",
        "layers" to "Stacked layers (before)",
    ),
    variant("tabs.chiefMark", "Chief Tab Mark", "live",
        "live" to "Chief's avatar (live)",
        "unset" to "No avatar (house)",
        "letter" to "One letter (L)",
        "letters" to "Two letters (AZ)",
        "emoji" to "Emoji (🦊)",
        "symbolic" to "Non-Latin (字)",
    ),
    variant("features.voiceControl", "Voice Control", "off",
        "off" to "Hidden (as v1 ships)",
        "on" to "Shown (iPhone only for now)",
    ),
)

private val byName = developerVariants.associateBy { it.name }
private val gateKeys = mapOf(
    "features.feed" to "feed",
    "features.chiefCalls" to "calls",
    "features.voice" to "voice",
    "features.screenSharing" to "screenSharing",
    "features.matchMacTheme" to "matchMacThemeAvailable",
    "features.longPressMenus" to "longPressMenusAvailable",
    "billing.enabled" to "billingDemo",
)
private val visualSwitches = setOf(
    "tabs.workspacesIcon", "tabs.chiefMark",
    "tabs.history", "tabs.contentPaging", "tabs.pageMenu", "shell.toolbarPlacement",
    "compose.icons", "compose.glyphs", "palette.style", "workspaces.knob", "browser.keybar", "terminal.knob",
    "chat.indicator", "chat.jumpTop", "conversation.knob", "ui.spinner", "ui.spinner.page",
    "ui.spinner.inline", "ui.spinner.button", "ui.spinner.thinking", "ui.spinner.connecting",
)

internal data class DeveloperEdit(val entry: DeveloperVariant, val value: String?)

/** Untrusted links can choose a known display option. Privileged switches stay in the app. */
internal fun developerLink(text: String): List<DeveloperEdit>? {
    if (text.length !in 1..256) return null
    val url = try { URI(text) } catch (_: URISyntaxException) { return null }
    if (!url.scheme.equals("cmux-dev", true) || !url.rawAuthority.equals("switch", true) ||
        url.rawPath !in listOf("", "/") || url.rawFragment != null) return null
    val fields = mutableMapOf<String, String>()
    for (part in url.rawQuery?.split('&') ?: return null) {
        val name = part.substringBefore('=')
        val value = part.substringAfter('=', "")
        if (name !in setOf("name", "value", "reset") || value.isEmpty() || fields.put(name, value) != null) return null
    }
    val name = fields["name"]
    if (name == null) {
        if (fields != mapOf("reset" to "1")) return null
        return developerVariants.filter { it.name in visualSwitches }.map { DeveloperEdit(it, null) }
    }
    if (name !in visualSwitches) return null
    val entry = byName[name] ?: return null
    val pick = fields["value"]
    if (pick == null) {
        if (fields["reset"] != "1") return null
    } else if ("reset" in fields || pick !in entry.options) return null
    return listOf(DeveloperEdit(entry, pick))
}

internal fun applyDevSwitchLink(uri: Uri, prefs: SharedPreferences): Boolean {
    if (!BuildConfig.DEBUG) return false
    val edits = developerLink(uri.toString()) ?: return false
    val editor = prefs.edit()
    edits.forEach { editor.change(it.entry, it.value) }
    editor.apply()
    return true
}

internal fun SharedPreferences.Editor.change(entry: DeveloperVariant, value: String?) {
    val gate = gateKeys[entry.name]
    if (value == null || value == entry.default) {
        remove(entry.key)
        if (gate != null) remove(gate)
    } else {
        require(value in entry.options)
        putString(entry.key, value)
        if (gate != null) putBoolean(gate, value == "on")
    }
}

@Composable
internal fun SettingsDeveloper(page: String, go: (String) -> Unit, open: (String) -> Unit) {
    if (!BuildConfig.DEBUG) return
    when (page) {
        "internal" -> if (LocalDemo.current) InternalOptions()
        "switches" -> VariantList()
        "perf" -> BenchPage(open)
        "events" -> EventInspector()
        "timeline" -> SessionTimeline()
        else -> DeveloperHome(go, open)
    }
}

@Composable
private fun DeveloperHome(go: (String) -> Unit, open: (String) -> Unit) {
    val demo = LocalDemo.current
    val prefs = settingsPrefs()
    val launch = LocalLaunchPrefs.current
    val activity = LocalContext.current as? Activity
    val withMock = remember { launch.getBoolean("developer.mock", false) }
    var mock by remember { mutableStateOf(withMock) }
    val demos = mapOf(
        "chief" to "Chief", "workspaces" to "Workspaces", "agent" to "Agent chat",
        "terminal" to "Terminal", "sidebar" to "Team sidebar",
    )
    var scene by remember { mutableStateOf(launch.getString("developer.demo", "chief")) }
    var changed by remember { mutableStateOf(false) }
    SettingsGroup("Developer", "Sample user, teams and Macs for checking layout. Applies at next launch.") {
        SettingsItem("Connection details") { go("transport") }
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 5.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text("Mock (layout only)", Modifier.weight(1f), fontSize = 17.sp)
            Switch(mock, onCheckedChange = {
                mock = it
                launch.edit().putBoolean("developer.mock", it).apply()
            }, modifier = Modifier.testTag("settings.developer.mock"))
        }
        if (demo) SettingsToggle("Slow mock approval", "developer.slowApproval")
        if (mock) {
            var show by remember { mutableStateOf(false) }
            Box {
                SettingsItem("Demo at next launch", demos[scene]) { show = true }
                DropdownMenu(show, onDismissRequest = { show = false }) {
                    demos.forEach { (id, title) ->
                        DropdownMenuItem(text = { Text(title) }, onClick = {
                            launch.edit().putString("developer.demo", id).apply()
                            scene = id
                            changed = true
                            show = false
                        })
                    }
                }
            }
        }
        SettingsItem("Switches") { go("switches") }
        SettingsItem("Performance") { go("perf") }
        SettingsItem("Event Inspector") { go("events") }
        SettingsItem("Session Timeline", when {
            !demo -> "Not available"
            prefs.getBoolean("developer.demoTimeline", false) -> "On"
            else -> "Off"
        }) { go("timeline") }
        SettingsItem("Service", if (demo) "Mock" else "Staging")
        if (mock != withMock || changed) SettingsItem("Quit to apply", destructive = true) {
            activity?.finishAndRemoveTask()
        }
    }
    if (prefs.getString("devswitch.stress.mockAgents", null) == "on") {
        if (demo) StressControls(open) else SettingsNote("Open a demo to seed mock workspaces.")
    }
}

@Composable
private fun InternalOptions() {
    val prefs = settingsPrefs()
    val key = "developer.indicator"
    val current = prefs.getString(key, "app") ?: "app"
    val initial = rememberSaveable { current }
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
        Icon(Icons.Default.Science, null, Modifier.size(48.dp), tint = MaterialTheme.colorScheme.onBackground)
        Text("cmux INTERNAL", fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
        SettingsNote("Choices the team tries on real phones before everyone gets them.")
    }
    val footer = if (current != initial) "Changed. Close and reopen cmux to apply."
        else "How the Workspaces list shows where you are among all your workspaces."
    SettingsGroup(stringResource(R.string.ios_settings_mobile_internal_workspacesindicator_header), footer) {
        listOf(
            Triple("app", "Drawn by cmux", "cmux draws the indicator at your place in the whole list."),
            Triple("length", "System, on the Full-Length List", "The system's own indicator, on a list as long as all its workspaces."),
        ).forEach { (value, title, detail) ->
            SettingsItem(title, if (current == value) "✓" else null, detail) {
                prefs.edit().putString(key, value).apply()
            }
        }
    }
}

@Composable
private fun VariantList() {
    val prefs = settingsPrefs()
    val demo = LocalDemo.current
    val stored = prefs.all
    val extra = stored.keys.filter { it.startsWith("devswitch.") && it.removePrefix("devswitch.") !in byName }
    var lab by rememberSaveable { mutableStateOf(false) }
    SettingsGroup(footer = "A choice updates the corresponding preference. Experimental options apply only where the Android feature is available.") {
        developerVariants.forEach { item ->
            if (!item.availableIn(demo)) return@forEach
            key(item.name) {
                val value = item.selected(stored[item.key] as? String)
                val suffix = if (value == item.default) " (default)" else ""
                var show by remember { mutableStateOf(false) }
                Box(Modifier.testTag("settings.devswitch." + item.name)) {
                    SettingsItem(item.title, item.options.getValue(value) + suffix, item.name) { show = true }
                    DropdownMenu(expanded = show, onDismissRequest = { show = false }) {
                        item.options.forEach { (pick, label) ->
                            DropdownMenuItem(
                                text = { Text(label + if (pick == item.default) " (default)" else "") },
                                leadingIcon = {
                                    if (pick == value) Icon(Icons.Default.Check, "Selected")
                                    else Spacer(Modifier.size(24.dp))
                                },
                                onClick = {
                                    prefs.edit().also { it.change(item, pick) }.apply()
                                    show = false
                                },
                            )
                        }
                    }
                }
            }
        }
    }
    if (extra.isNotEmpty()) SettingsGroup("Not in the catalog") {
        extra.sorted().forEach { key ->
            SettingsItem(key.removePrefix("devswitch."), "Reset") { prefs.edit().remove(key).apply() }
        }
    }
    SettingsGroup {
        SettingsItem("Spinner Lab") { lab = !lab }
        if (lab) SpinnerLab()
    }
    SettingsGroup {
        SettingsItem("Reset All to Defaults", destructive = true) {
            val editor = prefs.edit()
            developerVariants.forEach { editor.change(it, null) }
            extra.forEach { editor.remove(it) }
            editor.remove("cloud").apply()
        }
    }
    if (demo) SettingsGroup("Android") {
        SettingsToggle("Cloud", "cloud")
        SettingsToggle("Terminal and Chat", "terminalChat", true)
    }
}

private val roles = mapOf(
    "page" to "Page loading", "inline" to "Inline", "button" to "Button",
    "thinking" to "Agent thinking", "connecting" to "Connecting",
)
private val styles = listOf("spokes", "dots", "chevron", "classic")

internal fun spinnerStyle(role: String, everywhere: String?, local: String?, debug: Boolean): String {
    if (debug) {
        if (everywhere != null && everywhere in styles) return everywhere
        if (role in roles && local != null && local in styles) return local
    }
    return if (role == "thinking") "dots" else "spokes"
}

@Composable
internal fun CmuxSpinner(
    modifier: Modifier = Modifier,
    color: Color = MaterialTheme.colorScheme.primary,
    strokeWidth: Dp = 2.dp,
    role: String = "inline",
) {
    val prefs = LocalPrefs.current
    val globalKey = "devswitch.ui.spinner"
    val localKey = "$globalKey.$role"
    fun activeStyle() = spinnerStyle(role, prefs.getString(globalKey, null), prefs.getString(localKey, null), BuildConfig.DEBUG)
    var style by remember(prefs, role) { mutableStateOf(activeStyle()) }
    if (BuildConfig.DEBUG) DisposableEffect(prefs, role) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == null || key == globalKey || key == localKey) style = activeStyle()
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    val size = when (role) { "page" -> 28.dp; "thinking" -> 22.dp; else -> 14.dp }
    DrawSpinner(style, modifier.size(size), color, strokeWidth)
}

/** The shared CmuxSpinnerLayer's geometry and periods, with a static reduced-motion pose. */
@Composable
private fun DrawSpinner(style: String, modifier: Modifier, color: Color, strokeWidth: Dp = 2.dp) {
    val period = when (style) { "spokes" -> 1000; "dots" -> 1400; else -> 2000 }
    val phase = remember(style) { mutableFloatStateOf(0f) }
    if (android.animation.ValueAnimator.areAnimatorsEnabled()) {
        LaunchedEffect(style) {
            while (isActive) {
                val millis = System.currentTimeMillis()
                phase.floatValue = (millis % period).toFloat() / period
                if (style == "spokes") delay(125L - millis % 125L) else withFrameNanos { }
            }
        }
    }
    val outline = remember { Path() }
    val runner = remember { Path() }
    val measure = remember { PathMeasure() }
    Canvas(modifier.progressSemantics()) {
        val d = size.minDimension
        if (d <= 0f) return@Canvas
        val turn = phase.floatValue
        when (style) {
            "spokes" -> {
                val width = maxOf(1.5.dp.toPx(), d * .123f)
                repeat(8) { i ->
                    rotate(((turn * 8).toInt() - i) * 45f) {
                        drawLine(color.copy(alpha = color.alpha * (1f - i * .12f)),
                            Offset(d * .5f, width / 2), Offset(d * .5f, d * .36f - width / 2),
                            width, StrokeCap.Round)
                    }
                }
            }
            "dots" -> repeat(3) { i ->
                val t = (turn + 1f - i / 6f) % 1f
                val q = when {
                    t < .28f -> t / .28f
                    t < .62f -> (.62f - t) / .34f
                    else -> 0f
                }
                val lift = q * q * (3f - 2f * q)
                val dot = maxOf(2.5.dp.toPx(), d * .2f)
                drawCircle(color.copy(alpha = color.alpha * (.28f + .72f * lift)),
                    dot * .5f * (.86f + .14f * lift), Offset(center.x + (i - 1) * 1.75f * dot, center.y))
            }
            "chevron" -> {
                val width = maxOf(1.2.dp.toPx(), d / 13)
                val pen = Stroke(width, cap = StrokeCap.Round, join = StrokeJoin.Round)
                val unit = (d - width) * .86f / 126f
                val x = center.x - 44 * unit
                val y = center.y - 63 * unit
                outline.reset()
                outline.moveTo(x + 88 * unit, center.y)
                outline.lineTo(x, y + 126 * unit)
                outline.lineTo(x, y + 86 * unit)
                outline.lineTo(x + 48 * unit, center.y)
                outline.lineTo(x, y + 40 * unit)
                outline.lineTo(x, y)
                outline.close()
                measure.setPath(outline, true)
                val length = measure.length
                runner.reset()
                measure.getSegment(length * turn, length * minOf(turn + .32f, 1f), runner, true)
                if (turn > .68f) measure.getSegment(0f, length * (turn - .68f), runner, true)
                drawPath(outline, color.copy(alpha = color.alpha * .16f), style = pen)
                drawPath(runner, color, style = pen)
            }
            else -> {
                val line = minOf(strokeWidth.toPx(), d / 3)
                inset(line / 2) {
                    drawArc(color, turn * 360f - 90f, .72f * 360, false,
                        style = Stroke(width = line, cap = StrokeCap.Round))
                }
            }
        }
    }
}

@Composable
private fun SpinnerLab() {
    val color = MaterialTheme.colorScheme.primary
    var sizes by rememberSaveable { mutableStateOf(false) }
    Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        FilterChip(!sizes, { sizes = false }, { Text("Roles") })
        FilterChip(sizes, { sizes = true }, { Text("Sizes") })
    }
    if (!sizes) {
        roles.forEach { (role, label) ->
            Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically) {
                Text(label, Modifier.weight(1f))
                CmuxSpinner(Modifier.size(24.dp).testTag("spinnerLab.role.$role"), role = role)
            }
        }
    } else {
        styles.forEach { style ->
            Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(14.dp)) {
                Text(style.replaceFirstChar { it.uppercase() }, Modifier.weight(1f))
                for (side in listOf(14, 20, 28)) {
                    DrawSpinner(style, Modifier.size(side.dp).testTag("spinnerLab.$style.$side"), color)
                }
            }
        }
    }
}

internal data class DeveloperLoad(
    val name: String,
    val rows: Int,
    val workers: Int,
    val frequency: Float,
    val groups: Int = 0,
    val addMs: Long = 0,
    val closeMs: Long = 0,
    val moveMs: Long = 0,
    val burst: Int = 0,
)

private val loads = listOf(
    DeveloperLoad("Light", 120, 8, 2f, addMs = 5000),
    DeveloperLoad("Aziz's Mac", 545, 40, 2f, addMs = 1000, closeMs = 3000, moveMs = 4000),
    DeveloperLoad("Heavy", 2000, 200, 3f, addMs = 1000, closeMs = 2000, moveMs = 2000, burst = 100),
    DeveloperLoad("Worst case", 10000, 500, 3f, addMs = 500, closeMs = 1000, moveMs = 1000, burst = 300),
    DeveloperLoad("10,000 still rows", 10000, 0, 0f),
)

internal fun DeveloperLoad.row(index: Int): WsItem {
    val id = "stress-$index"
    val tab = WsTab("$id-agent", "Codex", "agent")
    return WsItem(
        id, "Workspace " + (index + 1), "studio", "Mac Studio", listOf(tab), tab.id,
        branch = "main", task = "Codex", busy = index < workers,
        status = if (index < workers) "Working" else "Done",
        group = if (groups > 0) "Group " + (index % groups + 1) else null,
    )
}

internal data class DeveloperSample(
    val at: Long,
    val cpuMs: Long,
    val heapMB: Long,
    val frames: Long,
    val over50ms: Long,
) {
    fun json(): JSONObject = JSONObject().put("at", at).put("cpuMs", cpuMs).put("heapMB", heapMB)
        .put("frames", frames).put("over50ms", over50ms)
}

internal fun performanceExport(debug: Boolean, recording: Boolean, samples: List<DeveloperSample>): String? {
    if (!debug || !recording || samples.isEmpty()) return null
    val data = JSONArray()
    samples.takeLast(600).forEach { data.put(it.json()) }
    return JSONObject().put("samples", data).toString()
}

/** Bounded events from the explicit offline demo only. Never record live account events
 * without a grant from the service. No free-form names or values enter this format. */
internal enum class DemoMetric { OPEN, WORKSPACES, MACS, BACKGROUND, RESUME, BENCH_START, BENCH_STOP }

internal class DemoTimeline {
    private val events = ArrayDeque<String>()
    val size get() = events.size
    var dropped = 0
        private set
    var enabled = false
        private set

    fun configure(demo: Boolean, optedIn: Boolean) {
        enabled = demo && optedIn
        if (!enabled) {
            events.clear()
            dropped = 0
        }
    }

    fun note(kind: DemoMetric, count: Int, at: Long = System.currentTimeMillis()) {
        if (!enabled) return
        if (events.size >= 256) {
            events.removeFirst()
            dropped++
        }
        events.addLast(JSONObject().put("at", at).put("kind", kind.name).put("count", count).toString())
    }

    fun export() = events.joinToString("\n")
}

internal fun benchWindow(total: Int, current: Int, visibleIndex: Int, whole: Boolean): Int {
    if (whole) return total
    val window = minOf(total, maxOf(100, current))
    return if (visibleIndex >= window - 20) minOf(total, window + 100) else window
}

private class Benchmark(
    val load: DeveloperLoad,
    val seconds: Int,
    val scroll: String,
    val whole: Boolean,
) {
    var visible = benchWindow(load.rows, 0, -1, whole)
    var frequency = load.frequency
    var allRows = emptyList<WsItem>()
    val started = SystemClock.elapsedRealtime()
    var changes = 0
    var stallCount = 0
    var frameCount = 0
    val elapsed get() = SystemClock.elapsedRealtime() - started
}

private object DeveloperRecorder {
    var run by mutableStateOf<Benchmark?>(null)
    var rows by mutableStateOf<List<WsItem>?>(null)
    var result by mutableStateOf("")
    var latest by mutableStateOf("")
    val recording = ArrayDeque<DeveloperSample>()
    val timeline = DemoTimeline()
    var listLoad by mutableStateOf("")
    var sampleCount by mutableIntStateOf(0)

    fun reveal(next: Int) {
        val bench = run ?: return
        if (next > bench.visible && bench.visible < bench.allRows.size) {
            bench.visible = minOf(next, bench.allRows.size)
            rows = bench.allRows.take(bench.visible)
        }
    }
    val events = mutableStateListOf<String>()
    var sequence = 0

    // Only hard-coded operation names and numbers enter the journal.
    fun note(event: String, count: Int) {
        if (events.size >= 128) events.removeAt(0)
        events.add(JSONObject().put("seq", ++sequence).put("event", event).put("count", count)
            .put("timeMs", System.currentTimeMillis()).toString())
    }

    fun start(load: DeveloperLoad, seconds: Int, style: String, whole: Boolean = true) {
        stop()
        run = Benchmark(load, seconds, style, whole)
        timeline.note(DemoMetric.BENCH_START, load.rows)
        note("bench.start", load.rows)
    }

    fun stop() {
        val previous = run ?: return
        result = "${previous.load.name} · ${previous.elapsed / 1000} s · ${previous.changes} changes · " +
            "${previous.frameCount} frames · ${previous.stallCount} over 50 ms"
        note("bench.stop", previous.changes)
        timeline.note(DemoMetric.BENCH_STOP, previous.changes)
        run = null
        rows = null
    }

    fun clear() {
        stop()
        events.clear()
        recording.clear()
        sampleCount = 0
        listLoad = ""
        timeline.configure(false, false)
        result = ""
        latest = ""
    }
}

internal fun developerStressRows(): List<WsItem>? = if (BuildConfig.DEBUG) DeveloperRecorder.rows else null

@Composable
internal fun DeveloperStressScroll(state: LazyListState) {
    if (!BuildConfig.DEBUG || !LocalDemo.current) return
    val run = DeveloperRecorder.run ?: return
    if (!run.whole) LaunchedEffect(run, state) {
        snapshotFlow { state.layoutInfo.visibleItemsInfo.lastOrNull()?.index ?: -1 }.collect { index ->
            DeveloperRecorder.reveal(benchWindow(run.allRows.size, run.visible, index, false))
        }
    }
    if (run.scroll == "off") return
    LaunchedEffect(run, state) {
        var direction = 1
        var tick = 0
        while (isActive) {
            delay(250L)
            val end = state.layoutInfo.totalItemsCount - 1
            if (end < 1) continue
            val jump = if (run.scroll == "hard") listOf(64, 2, 105, 8, 1)[tick++ % 5] else 5
            val next = (state.firstVisibleItemIndex + direction * jump).coerceIn(0, end)
            if (next == end || next == 0) direction *= -1
            state.animateScrollToItem(next)
        }
    }
}

private suspend fun runBenchmark(run: Benchmark) {
    val load = run.load
    var rows = withContext(Dispatchers.Default) { List(load.rows) { load.row(it) } }
    var next = rows.size
    var lastMs = 0L
    if (DeveloperRecorder.run !== run) return
    fun publish() {
        run.allRows = rows
        DeveloperRecorder.rows = if (run.whole) rows else rows.take(run.visible)
    }
    publish()
    fun due(now: Long, every: Long) = every > 0 && now / every > lastMs / every
    while (DeveloperRecorder.run === run) {
        delay(if (run.frequency > 0f) (1000 / run.frequency).toLong().coerceAtLeast(50) else 500L)
        if (DeveloperRecorder.run !== run) return
        val now = run.elapsed
        if (run.seconds > 0 && now >= run.seconds * 1000L) {
            DeveloperRecorder.stop()
            break
        }
        if (run.frequency == 0f) continue
        val turn = run.changes
        rows = withContext(Dispatchers.Default) {
            val list = rows.toMutableList()
            val count = if (due(now, 5000)) load.workers + load.burst else load.workers
            repeat(minOf(count, list.size)) { index ->
                val position = (turn + index) % list.size
                list[position] = list[position].copy(status = "Working · ${turn + index}", busy = true)
            }
            if (due(now, load.addMs) && list.size < 11000) list.add(0, load.row(next++))
            if (due(now, load.closeMs) && list.size > 1) list.removeAt(list.lastIndex)
            if (due(now, load.moveMs)) list.add(0, list.removeAt(list.lastIndex))
            list
        }
        if (DeveloperRecorder.run !== run) break
        run.changes += load.workers + if (due(now, 5000)) load.burst else 0
        publish()
        lastMs = now
    }
}

/** Bounded on-device metrics. No content, stack traces, paths, device IDs or remote logging. */
@Composable
internal fun DeveloperMonitor() {
    if (!BuildConfig.DEBUG) return
    val demo = LocalDemo.current
    val prefs = LocalPrefs.current
    val window = (LocalContext.current as? Activity)?.window ?: return
    val recorder = DeveloperRecorder
    val lifecycle = LocalView.current.findViewTreeLifecycleOwner()?.lifecycle ?: return
    var foreground by remember(lifecycle) {
        mutableStateOf(lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED))
    }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, _ ->
            foreground = lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
            if (!foreground) recorder.stop()
            recorder.timeline.note(if (foreground) DemoMetric.RESUME else DemoMetric.BACKGROUND, 1)
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    val run = recorder.run.takeIf { demo }
    fun enabled() = prefs.getString("devswitch.perf.monitor", null) == "on"
    var recording by remember(prefs) { mutableStateOf(enabled()) }
    DisposableEffect(prefs) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == "devswitch.perf.monitor" || key == null) {
                recording = enabled()
                if (!recording) {
                    recorder.recording.clear()
                    recorder.latest = ""
                    recorder.sampleCount = 0
                }
            }
            if (key == "developer.demoTimeline" || key == null) {
                recorder.timeline.configure(demo, prefs.getBoolean("developer.demoTimeline", false))
                recorder.timeline.note(DemoMetric.OPEN, 1)
            }
        }
        recorder.timeline.configure(demo, prefs.getBoolean("developer.demoTimeline", false))
        recorder.timeline.note(DemoMetric.OPEN, 1)
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose {
            prefs.unregisterOnSharedPreferenceChangeListener(listener)
            recorder.clear()
        }
    }
    if (!foreground) return
    if (run != null) LaunchedEffect(run) { runBenchmark(run) }
    if (!recording && run == null) return
    val frames = remember { LongArray(2) }
    DisposableEffect(window) {
        val listener = Window.OnFrameMetricsAvailableListener { _, metrics, _ ->
            val time = metrics.getMetric(FrameMetrics.TOTAL_DURATION)
            frames[0]++
            recorder.run?.let { it.frameCount++ }
            if (time > 50_000_000) {
                frames[1]++
                recorder.run?.let { it.stallCount++ }
            }
        }
        window.addOnFrameMetricsAvailableListener(listener, Handler(Looper.getMainLooper()))
        onDispose { window.removeOnFrameMetricsAvailableListener(listener) }
    }
    LaunchedEffect(recording) {
        var cpu = Process.getElapsedCpuTime()
        while (isActive) {
            delay(1000)
            val next = Process.getElapsedCpuTime()
            val used = (Runtime.getRuntime().totalMemory() - Runtime.getRuntime().freeMemory()) / 1048576
            recorder.latest = "CPU ${next - cpu} ms · Heap $used MB · ${frames[0]} frames · ${frames[1]} over 50 ms"
            if (recording && enabled()) {
                if (recorder.recording.size == 600) recorder.recording.removeFirst()
                recorder.recording.addLast(DeveloperSample(System.currentTimeMillis(), next - cpu, used, frames[0], frames[1]))
                recorder.sampleCount++
                recorder.note("frame.count", frames[0].toInt())
            }
            frames.fill(0)
            cpu = next
        }
    }
}

@Composable
private fun BenchPage(open: (String) -> Unit) {
    val demo = LocalDemo.current
    val prefs = settingsPrefs()
    val context = LocalContext.current
    val recorder = DeveloperRecorder
    val run = recorder.run
    val monitor = byName.getValue("perf.monitor")
    val active = prefs.getString(monitor.key, null) == "on"
    val scope = rememberCoroutineScope()
    var shareError by remember { mutableStateOf(false) }
    var sharing by remember { mutableStateOf(false) }
    SettingsGroup("Last Workspaces List Load") {
        SettingsItem(recorder.listLoad.ifBlank { "No list load yet." })
    }
    SettingsGroup("Monitor", "Measures CPU, heap use, frames and stalls while cmux is open. The latest ten minutes stay on this device.") {
        Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Text(monitor.title, Modifier.weight(1f), fontSize = 17.sp)
            Switch(active, {
                prefs.edit().also { editor -> editor.change(monitor, if (it) "on" else null) }.apply()
            })
        }
        if (recorder.latest.isNotEmpty()) SettingsItem(recorder.latest)
        if (active && recorder.sampleCount > 0) {
            if (prefs.getString("devswitch.perf.dashboard", "off") == "on") PerformanceChart()
            if (sharing) CmuxSpinner(Modifier.padding(20.dp), role = "button")
            else SettingsItem("Share Recording") {
                val snapshot = recorder.recording.toList()
                sharing = true
                shareError = false
                scope.launch {
                    try {
                        val uri = withContext(Dispatchers.IO) {
                            val data = performanceExport(BuildConfig.DEBUG, active, snapshot) ?: return@withContext null
                            val dir = File(context.cacheDir, "previews/performance")
                            check(dir.isDirectory || dir.mkdirs())
                            dir.listFiles()?.filter { it.lastModified() < System.currentTimeMillis() - 86_400_000L }
                                ?.forEach { it.delete() }
                            val file = File.createTempFile("cmux-performance-", ".json", dir)
                            file.writeText(data)
                            FileProvider.getUriForFile(context, context.packageName + ".files", file)
                        }
                        if (uri != null && prefs.getString(monitor.key, null) == "on") {
                            val share = Intent(Intent.ACTION_SEND).setType("application/json")
                                .putExtra(Intent.EXTRA_STREAM, uri)
                                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            share.clipData = ClipData.newRawUri("cmux performance", uri)
                            context.startActivity(Intent.createChooser(share, "Share Recording"))
                        }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        shareError = true
                    } finally {
                        sharing = false
                    }
                }
            }
            if (shareError) SettingsNote("Couldn’t share this recording. Try again.")
        }
    }
    SettingsGroup("Workspaces stress bench", "Loads workspaces on a simulated Mac. Stop restores the demo list.") {
        when {
            !demo -> SettingsItem("Open a demo to run the stress bench.")
            run != null -> SettingsItem("Stop " + run.load.name, destructive = true) { recorder.stop() }
            else -> {
                SettingsChoice("Run for", "bench.seconds", mapOf(
                    "0" to "Until stopped", "30" to "30 s", "60" to "60 s", "180" to "3 min", "600" to "10 min"), "60")
                SettingsChoice("Scroll the list for me", "bench.scroll", mapOf(
                    "off" to "No", "skim" to "Skim", "hard" to "Hard, with flings and turns"), "off")
                SettingsToggle("Every workspace at once (no pages)", "bench.whole")
                loads.forEach { load ->
                    SettingsItem(load.name, detail = "${load.rows} rows · ${load.workers} busy at ${load.frequency} Hz") {
                        recorder.start(load, prefs.getString("bench.seconds", "60")?.toIntOrNull() ?: 60,
                            prefs.getString("bench.scroll", "off") ?: "off",
                            whole = prefs.getBoolean("bench.whole", false) ||
                                prefs.getString("devswitch.workspaces.paging", "100") == "off" ||
                                prefs.getString("devswitch.workspaces.firstList", "pages") == "whole")
                        open("workspaces")
                    }
                }
            }
        }
    }
    if (recorder.result.isNotEmpty()) SettingsGroup("Last run") { SettingsItem(recorder.result) }
}

@Composable
private fun StressControls(open: (String) -> Unit) {
    val prefs = settingsPrefs()
    val recorder = DeveloperRecorder
    var rate by rememberSaveable { mutableFloatStateOf(prefs.getFloat("stress.rate", 2f)) }
    SettingsGroup("Stress", "All activity stays on this phone.") {
        SettingsChoice("Workspaces", "stress.count", listOf("50", "200", "500", "1000", "2000").associateWith { it }, "200")
        SettingsChoice("Groups", "stress.groups", (1..8).associate { it.toString() to it.toString() }, "6")
        Column(Modifier.padding(horizontal = 20.dp, vertical = 10.dp)) {
            Text("Activity · $rate changes/s")
            Slider(rate, { rate = it }, valueRange = 0f..20f, steps = 39,
                onValueChangeFinished = {
                    prefs.edit().putFloat("stress.rate", rate).apply()
                    recorder.run?.takeIf { it.load.groups > 0 }?.frequency = rate
                })
        }
        SettingsItem(if (recorder.run != null) "Seed Again" else "Seed") {
            val count = prefs.getString("stress.count", "200")?.toIntOrNull()?.coerceIn(1, 2000) ?: 200
            val groups = prefs.getString("stress.groups", "6")?.toIntOrNull()?.coerceIn(1, 8) ?: 6
            recorder.start(DeveloperLoad("Mock agents", count, 1, rate, groups), 0, "off")
            open("workspaces")
        }
        if (recorder.run != null) SettingsItem("Clear", destructive = true) { recorder.stop() }
    }
}

@Composable
private fun EventInspector() {
    val clipboard = LocalClipboardManager.current
    val recorder = DeveloperRecorder
    var filter by rememberSaveable { mutableStateOf("") }
    var copied by remember { mutableStateOf(false) }
    var selected by remember { mutableStateOf<String?>(null) }
    val records = recorder.events.asReversed().filter { it.contains(filter.trim(), ignoreCase = true) }
    OutlinedTextField(filter, { filter = it; copied = false }, Modifier.fillMaxWidth(),
        placeholder = { Text(stringResource(R.string.ios_workspaces_mobile_workspaces_filter)) }, singleLine = true)
    SettingsGroup("${records.size} events", "Only frame and local benchmark events appear here.") {
        if (records.isEmpty()) {
            SettingsItem(if (filter.isEmpty()) "No events" else "No matches",
                detail = if (filter.isEmpty()) "Start the Performance Monitor to record frame counts." else "Try another filter.")
        } else {
            SettingsItem(if (copied) "Copied" else "Copy as JSON Lines") {
                clipboard.setText(AnnotatedString(records.joinToString("\n")))
                copied = true
            }
            SettingsItem("Clear", destructive = true) { recorder.events.clear(); copied = false }
            records.forEach { event ->
                val data = JSONObject(event)
                SettingsItem(data.getString("event"), "#${data.getInt("seq")}", "Count · ${data.getInt("count")}") {
                    selected = event
                }
            }
        }
    }
    selected?.let { line ->
        AlertDialog(onDismissRequest = { selected = null }, title = { Text("Event") },
            text = { SelectionContainer { Text(JSONObject(line).toString(2)) } },
            confirmButton = { TextButton({ selected = null }) { Text("Done") } })
    }
}

/** Reads only the local presentation state. No API requests or workspace names. */
@Composable
internal fun DeveloperSessionMetrics() {
    if (!BuildConfig.DEBUG) return
    val workspace = workspaceSource()
    val prefs = LocalPrefs.current
    val demo = LocalDemo.current
    val recorder = DeveloperRecorder
    val overlayKey = "devswitch.debug.linkOverlay"
    var overlay by remember(prefs) { mutableStateOf(prefs.getString(overlayKey, null) == "on") }
    DisposableEffect(prefs) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == null || key == overlayKey) overlay = prefs.getString(overlayKey, null) == "on"
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    LaunchedEffect(workspace) {
        val start = SystemClock.elapsedRealtime()
        snapshotFlow { workspace.loading }.first { !it }
        val elapsed = SystemClock.elapsedRealtime() - start
        val state = if (workspace.failed) "Failed" else if (demo) "Demo" else "Loaded"
        recorder.listLoad = "$state · ${workspace.rows.size} rows · $elapsed ms"
    }
    if (demo) {
        LaunchedEffect(workspace) {
            snapshotFlow { workspace.rows.size }.collect { recorder.timeline.note(DemoMetric.WORKSPACES, it) }
        }
        LaunchedEffect(workspace) {
            snapshotFlow { workspace.macs.count { it.online } }.collect { recorder.timeline.note(DemoMetric.MACS, it) }
        }
    }
    if (overlay) {
        val live = LocalLive.current
        val identity = LocalIdentity.current
        val lifecycle = LocalView.current.findViewTreeLifecycleOwner()?.lifecycle
        val status by live.status.collectAsState()
        val selected by live.macId.collectAsState()
        val id = selected?.takeIf { status[it] == LiveStatus.CONNECTED }
        var report by remember(live, id) { mutableStateOf<SettingsLink?>(null) }
        if (!demo && id != null && lifecycle != null) {
            LaunchedEffect(live, id, lifecycle) {
                lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                    while (isActive) {
                        report = withContext(Dispatchers.IO) {
                            if (live.status.value[id] == LiveStatus.CONNECTED) identity.linkReport(id)?.display("") else null
                        }
                        delay(1000)
                    }
                }
            }
        }
        val active = if (demo) workspace.macs.count { it.online } else status.values.count { it == LiveStatus.CONNECTED }
        val pending = status.values.count { it == LiveStatus.CONNECTING }
        val summary = report?.let { link ->
            link.routeLabel + " · RTT " + link.rtt.substringBefore(" (") + " · Echo " + link.echo.substringBefore(" (")
        } ?: if (demo) "Demo · $active online" else "$active connected · $pending connecting"
        Box(Modifier.zIndex(2f).fillMaxWidth().statusBarsPadding().padding(4.dp), contentAlignment = Alignment.TopEnd) {
            Text(summary, Modifier.background(MaterialTheme.colorScheme.surfaceVariant, MaterialTheme.shapes.small)
                .padding(horizontal = 8.dp, vertical = 3.dp), color = MaterialTheme.colorScheme.onSurface, fontSize = 11.sp)
        }
    }
}

@Composable
private fun PerformanceChart() {
    val color = MaterialTheme.colorScheme.primary
    val error = MaterialTheme.colorScheme.error
    val count = DeveloperRecorder.sampleCount
    val data = remember(count) { DeveloperRecorder.recording.toList().takeLast(60) }
    if (data.isEmpty()) return
    val max = maxOf(data.maxOf { it.frames }, 1L)
    SettingsItem("Frames per sample", "$max peak", "Red marks frames over 50 ms.")
    Canvas(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 10.dp).height(86.dp)) {
        val width = size.width / 60f
        data.forEachIndexed { index, item ->
            val x = (index + 0.5f) * width
            val from = Offset(x, size.height)
            drawLine(color, from, Offset(x, size.height * (1f - item.frames.toFloat() / max)), width * .70f)
            if (item.over50ms > 0) {
                drawLine(error, from, Offset(x, size.height * (1f - item.over50ms.toFloat() / max)), width * .70f)
            }
        }
    }
}

@Composable
private fun SessionTimeline() {
    if (!LocalDemo.current) {
        SettingsGroup(footer = "A verified team grant is required. Nothing is recorded without one.") {
            SettingsItem("Record Session Timeline", "Not available")
        }
        return
    }
    val prefs = settingsPrefs()
    val active = prefs.getBoolean("developer.demoTimeline", false)
    val clipboard = LocalClipboardManager.current
    val events = DeveloperRecorder.timeline
    var copied by remember(active) { mutableStateOf(false) }
    var count by remember(active) { mutableIntStateOf(events.size) }
    var dropped by remember(active) { mutableIntStateOf(events.dropped) }
    SettingsGroup(footer = "Demo only. This records local counts and timings without names or content. Turning it off clears the timeline.") {
        SettingsToggle("Record Session Timeline", "developer.demoTimeline")
    }
    if (active) {
        LaunchedEffect(events) {
            while (isActive) {
                count = events.size
                dropped = events.dropped
                delay(1000)
            }
        }
        SettingsGroup("On This Device", "This demo never sends events. Copy Timeline puts the latest events on the clipboard as JSON lines.") {
            SettingsItem("Events on this device", count.toString())
            SettingsItem("Sent today", "0 KB")
            if (dropped > 0) SettingsItem("Dropped in bursts", dropped.toString())
            if (count > 0) SettingsItem(if (copied) "Copied" else "Copy Timeline") {
                clipboard.setText(AnnotatedString(events.export()))
                copied = true
            }
        }
    }
}
