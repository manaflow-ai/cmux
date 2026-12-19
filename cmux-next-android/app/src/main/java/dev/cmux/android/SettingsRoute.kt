package dev.cmux.android

import android.content.SharedPreferences
import android.os.Build
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner
import kotlinx.coroutines.launch
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.IntOffset
import kotlin.math.roundToInt
import androidx.compose.ui.unit.sp

internal fun sizingMacRoute(macID: String): String = "terminal/sizing/$macID"
internal fun sizingMacIDFromPath(path: String): String? = path.removePrefix("terminal/sizing/").takeIf {
    path.startsWith("terminal/sizing/") && it.isNotBlank()
}

internal fun settingsDemoTeam(prefs: SharedPreferences): String =
    when (val id = prefs.getString("activeTeam", "demo")) {
        "personal-demo" -> "Personal"
        "fleet" -> "Build Fleet"
        else -> id?.takeIf { it.startsWith("demo-") }?.removePrefix("demo-") ?: "Manaflow"
    }

/** Tests count settings recompositions while 84 mock workspaces change their badges. */
internal object SettingsScrollProbe {
    @Volatile var onDemoComposition: ((WorkspaceSource) -> Unit)? = null
}

@Composable
internal fun SettingsRoute(start: String, menu: () -> Unit, open: (String) -> Unit) {
    val prefs = LocalPrefs.current
    var revision by remember(prefs) { mutableIntStateOf(0) }
    DisposableEffect(prefs) {
        val observer = SharedPreferences.OnSharedPreferenceChangeListener { _, _ -> revision++ }
        prefs.registerOnSharedPreferenceChangeListener(observer)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(observer) }
    }
    CompositionLocalProvider(LocalSettingsRevision provides revision) {
        SettingsStack(start.removePrefix("settings-"), menu, open)
    }
}

@Composable
private fun SettingsStack(start: String, menu: () -> Unit, open: (String) -> Unit) {
    val colors = MaterialTheme.colorScheme
    val prefs = settingsPrefs()
    val demo = LocalDemo.current
    val identity = LocalIdentity.current
    if (BuildConfig.DEBUG && demo && SettingsScrollProbe.onDemoComposition != null) {
        val source = workspaceSource()
        SideEffect { SettingsScrollProbe.onDemoComposition?.invoke(source) }
    }
    val focus = LocalFocusManager.current
    var email by remember { mutableStateOf(if (demo) "aziz@example.com" else "") }
    var accountName by remember { mutableStateOf(if (demo) "Aziz Albahar" else "Account") }
    var team by remember { mutableStateOf<IdentityTeam?>(null) }
    var macCount by remember { mutableStateOf<Int?>(null) }
    val developer = BuildConfig.DEBUG
    val billingScene = if (developer && demo && start.startsWith("billing-")) start.removePrefix("billing-") else null
    val transportScene = if (developer && demo && start.startsWith("transport-")) start.removePrefix("transport-") else null
    val initialPage = when {
        billingScene != null -> "billing"
        transportScene != null -> "transport"
        else -> start
    }
    val features = SettingsFeatures(
        team = if (demo) settingsDemoTeam(prefs) else team?.name,
        demo = demo,
        developer = developer,
        internalPage = developer && demo && start == "internal",
        calls = developer && (prefs.getBoolean("calls", false) || prefs.getBoolean("voice", false) || demo && start == "calls"),
        cloud = demo && developer && prefs.getBoolean("cloud", false),
        screenSharing = developer && prefs.getBoolean("screenSharing", false),
        billingDemo = developer && (prefs.getBoolean("billingDemo", false) || demo && initialPage == "billing"),
        matchMac = developer && prefs.getBoolean("matchMacThemeAvailable", false),
        longPressMenus = developer && (prefs.getBoolean("longPressMenusAvailable", false) || demo && start in setOf("long-press", "general")),
    )
    val catalog = remember(features) { settingsCatalog(features) }
    val defaultRoute = catalog.firstOrNull { it.id == initialPage }?.path?.joinToString("/").orEmpty()
    var path by rememberSaveable(start) { mutableStateOf(defaultRoute) }
    val sizingMacID = sizingMacIDFromPath(path)
    val page = if (sizingMacID != null) "sizing" else path.substringAfterLast('/')
    var browserMacId by rememberSaveable { mutableStateOf("") }
    var browserMacName by rememberSaveable { mutableStateOf("") }
    val title = if (page == "sign-ins") browserMacName
        else catalog.firstOrNull { it.id == page }?.title
            ?: stringResource(R.string.ios_model_mobile_navigation_settings)
    val onEnabled = LocalDrawerEnabled.current
    DisposableEffect(onEnabled, page) {
        onEnabled(page.isEmpty())
        onDispose { onEnabled(true) }
    }
    var query by rememberSaveable {
        mutableStateOf(when (start) { "search" -> "terminal"; "empty" -> "xyzzy"; else -> "" })
    }
    val state = rememberSaveableStateHolder()
    val go: (String) -> Unit = { id ->
        focus.clearFocus()
        when {
            id == "back" -> path = path.substringBeforeLast('/', "")
            id.startsWith("sizing-mac:") -> path = sizingMacRoute(id.removePrefix("sizing-mac:"))
            id == "cloud-machines" -> open("chief-machines")
            id == "cloud-automations" -> open("chief-automations")
            id == "cloud-github" -> open("chief-github")
            id == "screen-sharing" -> open("screen-sharing")
            else -> catalog.firstOrNull { it.id == id }?.let { path = it.path.joinToString("/") }
        }
    }
    LaunchedEffect(page, demo) {
        if (demo || page.isNotEmpty()) return@LaunchedEffect
        try {
            email = identity.accountEmail().orEmpty()
            accountName = identity.accountName() ?: email.substringBefore("@").ifBlank { "Account" }
        } catch (_: IdentityError) {
            email = ""
            accountName = "Account"
        }
        launch { try { team = identity.teams().firstOrNull { it.selected } } catch (_: IdentityError) { team = null } }
        launch { try { macCount = identity.devices().count { it.kind == "mac" } } catch (_: IdentityError) { macCount = null } }
    }
    BackHandler(page.isNotEmpty() || query.isNotEmpty()) {
        if (page.isNotEmpty()) go("back")
        else { focus.clearFocus(); query = "" }
    }
    if (page == "notifications") {
        Box(Modifier.fillMaxSize().background(colors.background).statusBarsPadding()) {
            FeedNotifications(start = "feed-notifications", back = { go("back") }, open = open)
        }
        return
    }
    val dark = colors.background.luminance() < .5f
    val background = if (dark) colors.background else colors.surface
    BoxWithConstraints(Modifier.fillMaxSize().background(background)) {
        val width = constraints.maxWidth.toFloat()
        var drag by remember(path) { mutableFloatStateOf(0f) }
        Column(
            Modifier.fillMaxSize().offset { IntOffset(drag.roundToInt(), 0) }
                .background(background).statusBarsPadding().testTag("settings.${page.ifEmpty { "root" }}"),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Box(Modifier.widthIn(max = 720.dp).fillMaxWidth().heightIn(min = 52.dp).padding(horizontal = 16.dp)) {
                val root = page.isEmpty()
                Box(
                    Modifier.align(Alignment.CenterStart).size(44.dp).clip(CircleShape)
                        .background(if (dark) Color(0xff222224) else Color(0xfff6f6fa))
                        .border(.5.dp, colors.outlineVariant, CircleShape)
                        .clickable(role = Role.Button) { if (root) menu() else go("back") },
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        if (root) Icons.Default.Menu else Icons.AutoMirrored.Filled.KeyboardArrowLeft,
                        if (root) "Teams" else "Back",
                        tint = colors.onBackground, modifier = Modifier.size(if (root) 28.dp else 32.dp),
                    )
                }
                Text(
                    title, Modifier.align(Alignment.Center).padding(horizontal = 50.dp).semantics { heading() },
                    color = colors.onBackground, fontSize = 17.sp, fontWeight = FontWeight.SemiBold,
                )
            }
            state.SaveableStateProvider(path.ifEmpty { "settings" }) {
                val scroll = rememberScrollState()
                LaunchedEffect(query) { if (query.isNotEmpty() && page.isEmpty()) scroll.scrollTo(0) }
                LaunchedEffect(transportScene, page) {
                    if (page == "transport" && transportScene != null && transportScene != "offline") {
                        scroll.scrollTo(scroll.maxValue)
                    }
                }
                Column(
                    Modifier.widthIn(max = 720.dp).fillMaxWidth().verticalScroll(scroll).padding(horizontal = 16.dp)
                        .padding(top = if (page.isEmpty()) 4.dp else 14.dp, bottom = 32.dp),
                    verticalArrangement = Arrangement.spacedBy(if (page.isEmpty()) 35.dp else 28.dp),
                ) {
                    when (page) {
                        "" -> {
                            val count = if (demo) demoSettingsMacs(prefs).size else macCount
                            val teamId = if (demo) prefs.getString("activeTeam", "demo") else team?.id
                            Column(verticalArrangement = Arrangement.spacedBy(20.dp)) {
                                SettingsSearch(query) { query = it }
                                if (query.isBlank()) {
                                    SettingsRootGroup(listOf(catalog.first().copy(title = accountName)), go, email, count)
                                } else {
                                    val results = searchSettings(query, catalog)
                                    if (results.isEmpty()) {
                                        Column(
                                            Modifier.fillMaxWidth().padding(vertical = 96.dp),
                                            horizontalAlignment = Alignment.CenterHorizontally,
                                        ) {
                                            Icon(Icons.Default.Search, null, Modifier.size(54.dp), tint = colors.onSurfaceVariant)
                                            Text("No Results", color = colors.onBackground, fontSize = 21.sp, fontWeight = FontWeight.SemiBold)
                                            SettingsNote("Try a different search.")
                                        }
                                    } else SettingsRootGroup(results, go, email, count, catalog, teamId)
                                }
                            }
                            if (query.isBlank()) {
                                catalog.filter { it.group > 0 }.groupBy { it.group }.values.forEach { group ->
                                    SettingsRootGroup(group, go, email, count, teamId = teamId)
                                }
                                SettingsSignOut { open("signout") }
                            }
                        }
                        "account", "team", "devices", "transport", "folder-access", "billing" ->
                            SettingsAccount(page, go, open, billingScene, transportScene)
                        "developer", "internal", "switches", "perf", "events", "timeline" ->
                            if (developer) SettingsDeveloper(page, go, open)
                        "appearance" -> SettingsAppearance(features.matchMac, go)
                        "accent" -> SettingsAccents()
                        "general" -> SettingsGeneral(features.longPressMenus, go)
                        "long-press" -> SettingsLongPress()
                        "terminal", "key-bar" -> SettingsTerminal(page, go)
                        "sizing" -> SettingsTerminal(page, go, sizingMacID)
                        "browser" -> SettingsBrowser { mac ->
                            browserMacId = mac.id
                            browserMacName = mac.name
                            path = "browser/sign-ins"
                        }
                        "sign-ins" -> SettingsBrowserSignIns(browserMacId)
                        "composer" -> SettingsComposer()
                        "calls" -> SettingsCalls(open)
                        "privacy" -> SettingsPrivacy(go)
                        "help", "about", "acknowledgements" -> SettingsInfo(page, go)
                    }
                }
            }
        }
        if (page.isNotEmpty()) {
            Box(
                Modifier.fillMaxHeight().width(20.dp).draggable(
                    state = rememberDraggableState { delta -> drag = (drag + delta).coerceIn(0f, width) },
                    orientation = Orientation.Horizontal,
                    onDragStopped = { velocity ->
                        if (drag > width * .35f || velocity > 750f) go("back")
                        drag = 0f
                    },
                ),
            )
        }
    }
}

@Composable
private fun SettingsSearch(query: String, set: (String) -> Unit) {
    val colors = MaterialTheme.colorScheme
    val dark = colors.background.luminance() < .5f
    Row(
        Modifier.fillMaxWidth().heightIn(min = 42.dp).background(if (dark) colors.surface else Color(0xffe3e3e9), CircleShape)
            .padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Icon(Icons.Default.Search, null, Modifier.size(21.dp), tint = colors.onSurfaceVariant)
        BasicTextField(
            query, set, Modifier.weight(1f).padding(vertical = 8.dp).semantics { contentDescription = "Search Settings" },
            singleLine = true, textStyle = TextStyle(fontSize = 17.sp, color = colors.onBackground),
            cursorBrush = SolidColor(colors.primary),
            decorationBox = { inner ->
                if (query.isEmpty()) Text("Search Settings", color = colors.onSurfaceVariant, fontSize = 17.sp)
                inner()
            },
        )
        if (query.isNotEmpty()) IconButton(onClick = { set("") }, modifier = Modifier.size(32.dp)) {
            Icon(Icons.Default.Cancel, "Clear search", tint = colors.onSurfaceVariant)
        }
    }
}

@Composable
private fun notificationSummary(): String {
    val prefs = settingsPrefs()
    if (LocalDemo.current) return if (prefs.getBoolean("notifications", true))
        stringResource(R.string.ios_voice_chieflive_value_on)
    else stringResource(R.string.ios_voice_chieflive_value_off)
    val context = LocalContext.current
    val lifecycle = LocalView.current.findViewTreeLifecycleOwner()?.lifecycle
    var enabled by remember(context) { mutableStateOf(allowsFeedNotices(context)) }
    DisposableEffect(lifecycle, context) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) enabled = allowsFeedNotices(context)
        }
        lifecycle?.addObserver(observer)
        onDispose { lifecycle?.removeObserver(observer) }
    }
    return when {
        enabled -> stringResource(R.string.ios_voice_chieflive_value_on)
        Build.VERSION.SDK_INT >= 33 && !prefs.getBoolean("askedNotifications", false) -> "Not set"
        else -> stringResource(R.string.ios_voice_chieflive_value_off)
    }
}

@Composable
private fun SettingsRootGroup(
    entries: List<SettingsEntry>,
    go: (String) -> Unit,
    email: String,
    macCount: Int?,
    searchIn: List<SettingsEntry>? = null,
    teamId: String? = null,
) {
    val prefs = settingsPrefs()
    val colors = MaterialTheme.colorScheme
    val large = LocalDensity.current.fontScale > 1.25f || LocalConfiguration.current.screenWidthDp < 320
    SettingsGroup {
        entries.forEachIndexed { index, entry ->
            val tile = entry.parent ?: entry.id
            val identity = tile == "account" && searchIn == null
            val label = entry.title
            val detail = if (identity) email else searchIn?.firstOrNull { it.id == entry.parent }?.title
            val value = if (searchIn != null) null else when (entry.id) {
                "billing" -> prefs.getString("demoPlan", "Free")
                "notifications" -> notificationSummary()
                "calls" -> settingsCallSummary()
                "devices" -> macCount?.toString()
                "transport" -> when (prefs.getString("transport", "builtin")) {
                    "webrtc" -> "WebRTC"
                    "tailscale" -> "Tailscale"
                    else -> "Built-in"
                }
                "appearance" -> when (LocalAppearanceSelection.current?.value ?: prefs.getString("appearance", "system")) {
                    "light" -> "Light"
                    "dark" -> "Dark"
                    else -> "Automatic"
                }
                "terminal" -> "${prefs.getInt("terminalFontSize", 12)} pt"
                "browser" -> when (prefs.getString("browserOpenDefault", DEFAULT_BROWSER_OPEN_PLACEMENT)) {
                    "stream" -> "Stream"
                    "automatic" -> "Automatic"
                    else -> "On Android"
                }
                "composer" -> if (prefs.getString("followUp", "queue") == "steer") "Steer" else "Queue"
                "privacy" -> if (prefs.getBoolean("lock", false)) "Device lock" else null
                "about" -> BuildConfig.VERSION_NAME
                else -> null
            }
            val height = when { identity -> 76.dp; tile == "team" -> 60.dp; else -> 64.dp }
            Row(
                Modifier.fillMaxWidth().heightIn(min = height).testTag("settings.${entry.id}")
                    .clickable(role = Role.Button) { go(entry.id) }
                    .padding(horizontal = 20.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                SettingsTile(tile, when {
                    identity && label != "Account" -> label.split(' ').take(2).joinToString("") { it.take(1).uppercase() }
                    tile == "team" -> prefs.getString("teamEmoji.$teamId", null) ?: label.take(1).uppercase()
                    else -> null
                }, teamId)
                Spacer(Modifier.width(14.dp))
                Column(Modifier.weight(1f)) {
                    Text(label, color = colors.onSurface, fontSize = 17.sp,
                        fontWeight = if (identity) FontWeight.SemiBold else FontWeight.Normal)
                    if (!detail.isNullOrBlank()) Text(detail, color = colors.onSurfaceVariant, fontSize = 13.sp)
                    if (large && value != null) Text(value, color = colors.onSurfaceVariant, fontSize = 15.sp)
                }
                if (!large && value != null) {
                    val badge = tile == "devices"
                    Text(
                        value, color = colors.onSurfaceVariant, fontSize = if (badge) 15.sp else 17.sp,
                        fontWeight = if (badge) FontWeight.SemiBold else FontWeight.Normal,
                        modifier = if (badge) Modifier.background(colors.surfaceVariant, CircleShape)
                            .padding(horizontal = 10.dp, vertical = 2.dp) else Modifier,
                    )
                }
                Spacer(Modifier.width(6.dp))
                SettingsChevron()
            }
            if (index < entries.lastIndex) HorizontalDivider(
                Modifier.padding(start = 64.dp, end = 20.dp), thickness = .5.dp, color = colors.outlineVariant,
            )
        }
    }
}

@Composable
private fun SettingsTile(id: String, initials: String?, teamId: String?) {
    val prefs = settingsPrefs()
    val (icon, top, base) = when (id) {
        "team" -> Triple(Icons.Default.Group, 0xffbc5cec, 0xffbc5cec)
        "devices" -> Triple(Icons.Default.Devices, 0xff4fa3ff, 0xff1f6feb)
        "transport", "calls" -> Triple(if (id == "calls") Icons.Default.Call else Icons.Default.CellTower, 0xff5edb7c, 0xff29b04d)
        "appearance" -> Triple(Icons.Default.Contrast, 0xff8c86ff, 0xff5a4fe0)
        "terminal" -> Triple(Icons.Default.Terminal, 0xff4a4a50, 0xff1f1f23)
        "browser" -> Triple(Icons.Default.Language, 0xff7cd3ff, 0xff2fa6e6)
        "composer" -> Triple(Icons.Default.Keyboard, 0xffffb55c, 0xfff5841f)
        "notifications" -> Triple(Icons.Default.Notifications, 0xffff7a6e, 0xffe9443a)
        "privacy" -> Triple(Icons.Default.BackHand, 0xff4fa3ff, 0xff1f6feb)
        "developer", "internal" -> Triple(Icons.Default.Build, 0xff4a4a50, 0xff1f1f23)
        "help" -> Triple(Icons.Default.QuestionMark, 0xff5ccfe6, 0xff1d9bb8)
        "about" -> Triple(Icons.Default.Info, 0xffff8ab8, 0xffec4f8f)
        "account" -> Triple(Icons.Default.Person, 0xffa5a5ac, 0xff7c7c84)
        "screen-sharing" -> Triple(Icons.Default.Cast, 0xff8c86ff, 0xff5a4fe0)
        "billing" -> Triple(Icons.Default.CreditCard, 0xff4fa3ff, 0xff1f6feb)
        "cloud-machines", "cloud-github", "cloud-automations" -> Triple(Icons.Default.Cloud, 0xff7cd3ff, 0xff2fa6e6)
        else -> Triple(Icons.Default.Settings, 0xffa5a5ac, 0xff7c7c84)
    }
    val side = (30 * LocalDensity.current.fontScale).coerceIn(30f, 44f).dp
    val shape = RoundedCornerShape(side * .28f)
    val customColor = if (id != "team" || teamId == null) null else {
        val style = TeamBadgeStyle.read(prefs, teamId)
        if (style.transparent) Color.Transparent else Color(android.graphics.Color.parseColor(style.color))
    }
    Box(Modifier.size(side).clip(shape).background(Brush.verticalGradient(listOf(customColor ?: Color(top), customColor ?: Color(base))))
        .border(.5.dp, Color.White.copy(alpha = .14f), shape), contentAlignment = Alignment.Center) {
        if (initials != null) Text(initials, color = Color.White, fontSize = if (initials.length == 1) 14.sp else 12.sp,
            fontWeight = FontWeight.SemiBold, maxLines = 1)
        else Icon(icon, null, Modifier.size(side * .64f), tint = Color.White)
    }
}

@Composable
private fun SettingsSignOut(confirm: () -> Unit) {
    var prompting by remember { mutableStateOf(false) }
    SettingsGroup(footer = "cmux ${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})") {
        SettingsItem("Sign out", destructive = true) { prompting = true }
    }
    if (prompting) AlertDialog(
        onDismissRequest = { prompting = false }, title = { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_title)) },
        confirmButton = { TextButton(onClick = { prompting = false; confirm() }) {
            Text("Sign out", color = MaterialTheme.colorScheme.error)
        } },
        dismissButton = { TextButton(onClick = { prompting = false }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
    )
}
