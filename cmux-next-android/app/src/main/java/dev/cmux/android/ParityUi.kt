package dev.cmux.android

import android.content.SharedPreferences
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import kotlinx.coroutines.delay
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

internal val LocalImmersive = staticCompositionLocalOf<(Boolean) -> Unit> { {} }
internal val LocalDrawerEnabled = staticCompositionLocalOf<(Boolean) -> Unit> { {} }

@Composable
internal fun ParityShell(start: String, linkSequence: Int, exit: (String) -> Unit) {
    WorkspaceProvider {
        if (BuildConfig.DEBUG) DeveloperSessionMetrics()
        ChiefProvider { ShellContent(start, linkSequence, exit) }
    }
}

@Composable
private fun ShellContent(start: String, linkSequence: Int, exit: (String) -> Unit) {
    val prefs = LocalPrefs.current
    val demo = LocalDemo.current
    val view = LocalView.current
    var feed by remember(prefs) {
        mutableStateOf(BuildConfig.DEBUG && (prefs.getBoolean("feed", false) || demo && start.startsWith("feed")))
    }
    DisposableEffect(prefs) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { p, key ->
            if (key == "feed" || key == null) feed = BuildConfig.DEBUG && p.getBoolean("feed", false)
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    var route by rememberSaveable(start, linkSequence) { mutableStateOf(start) }
    TelemetryUsage(route)
    val tab = RootTab.forRoute(route, feed)
    var showTeams by rememberSaveable(start, linkSequence) { mutableStateOf(start == "sidebar") }
    var immersive by rememberSaveable(tab) { mutableStateOf(false) }
    val setImmersive: (Boolean) -> Unit = remember(tab) { { value -> immersive = value } }
    var drawerEnabled by remember { mutableStateOf(true) }
    val setDrawerEnabled: (Boolean) -> Unit = remember { { enabled -> drawerEnabled = enabled } }
    val stacks = rememberSaveableStateHolder()
    var demoTeam by remember { mutableStateOf(prefs.getString("activeTeam", null)) }
    val liveTeam by LocalLive.current.teamId.collectAsState()
    val teamKey = if (demo) demoTeam ?: "demo" else liveTeam
    // Each root has its own stack. A Search tap also needs to replace any
    // previously saved Workspaces destination, even from a different tab.
    fun stackKey(root: RootTab) = listOf(teamKey, root.name).joinToString("/")
    val revisions = remember { mutableStateMapOf<String, Int>() }
    val stack = stackKey(tab)
    // Keep the selected item mounted through the release of a press. A link
    // received while the finger is down must not be popped by that same press.
    var pressing by remember { mutableStateOf(false) }
    var settling by remember { mutableStateOf(false) }
    var pressedRoute by remember { mutableStateOf<String?>(null) }
    var pressedLink by remember { mutableIntStateOf(0) }
    var pressedTab by remember { mutableStateOf<RootTab?>(null) }
    LaunchedEffect(pressing, settling) {
        if (settling && !pressing) {
            delay(500)
            settling = false
            pressedTab = null
        }
    }
    val showDesktop = !demo && route == "screen-sharing"
    // The direct chat fixture uses the conversation header. The tabs fixture
    // and agents entered through a workspace keep the workspace toolbar.
    val standaloneAgent = demo && start == "agent" && route == "agent"
    val fullScreen = showDesktop || standaloneAgent
    val open: (String) -> Unit = { next ->
        if (next == "signout" || isOnboarding(next)) exit(next)
        else {
            val target = RootTab.forRoute(next, feed)
            if (tab == target || next != target.route) {
                val targetStack = stackKey(target)
                if (tab == target) {
                    revisions[targetStack] = (revisions[targetStack] ?: 0) + 1
                    immersive = false
                } else {
                    stacks.removeState(targetStack)
                }
            }
            route = next
        }
    }
    LaunchedEffect(tab) { prefs.edit().putString("tab", tab.route).apply() }
    LaunchedEffect(feed) {
        if (!feed && route.startsWith("feed")) route = "chief"
    }
    BackHandler(tab != RootTab.CHIEF && !immersive) { open("chief") }
    BackHandler(tab == RootTab.FEED && !feed || fullScreen) { open("workspaces") }
    FeedProvider(feed, teamKey) {
        TeamContainer(
            opened = showTeams, enabled = drawerEnabled && !immersive && !fullScreen,
            change = { showTeams = it },
            select = { id ->
                if (demo) demoTeam = id
                prefs.edit().putString("activeTeam", id).apply()
                route = "chief"
                showTeams = false
            },
        ) {
            Column(Modifier.fillMaxSize()) {
                Box(Modifier.weight(1f).fillMaxWidth()) {
                    val menu: () -> Unit = { showTeams = true }
                    CompositionLocalProvider(
                        LocalDrawerEnabled provides setDrawerEnabled,
                        LocalImmersive provides setImmersive,
                    ) {
                        stacks.SaveableStateProvider(stack) {
                            key(revisions[stack] ?: 0, start, linkSequence) {
                                when (tab) {
                                    RootTab.CHIEF -> ChiefRoute(route, menu, open)
                                    RootTab.WORKSPACES -> if (showDesktop) {
                                        Box(Modifier.fillMaxSize().statusBarsPadding()) {
                                            DesktopViewer(route, open)
                                        }
                                    } else if (standaloneAgent) {
                                        Box(Modifier.fillMaxSize().systemBarsPadding()) {
                                            AgentRoute("agent", "agent", open, standalone = true)
                                        }
                                    } else WorkspacesRoute(route, menu, setImmersive, open = open) { kind, tabId ->
                                        key(tabId) {
                                            TelemetryUsage(kind)
                                            val scene = if (route.startsWith(kind)) route else kind
                                            when (kind) {
                                                "terminal", "terminal-chat" -> TerminalRoute(scene, tabId, open)
                                                "agent" -> AgentRoute(scene, tabId, open)
                                                "browser" -> BrowserRoute(scene, tabId, open)
                                                "screen-sharing", "simulator", "stream-browser" -> StreamRoute(scene, tabId, open)
                                                else -> Text("This tab is unavailable", Modifier.align(Alignment.Center))
                                            }
                                        }
                                    }
                                    RootTab.FEED -> FeedRoute(route, menu, open)
                                    RootTab.SETTINGS -> SettingsRoute(route, menu, open)
                                }
                            }
                        }
                    }
                }
                if (pressing || settling || (!immersive && !fullScreen && (feed || tab != RootTab.FEED))) {
                    RootBar(
                        tab, feed,
                        needsYou = workspaceBadge(),
                        feedCount = if (feed) feedBadge() else 0,
                        pressed = { down ->
                            if (down) {
                                pressedRoute = route
                                pressedLink = linkSequence
                                pressedTab = tab
                            }
                            pressing = down
                            settling = !down
                        },
                        choose = { target ->
                            val openedUnderPress = pressedTab == target &&
                                (pressedRoute != route || pressedLink != linkSequence || immersive || fullScreen)
                            if (!openedUnderPress) {
                                if (target != tab) view.performHapticFeedback(android.view.HapticFeedbackConstants.CLOCK_TICK)
                                open(target.route)
                            }
                        },
                        search = { open("search") },
                    )
                }
            }
        }
    }
}

/** AppRoot has already removed max(navigation, IME) from the usable window.
 * Chief's root bar rests just above navigation, so the keyboard covers it
 * from the bottom up. Only the uncovered height separates the field and IME.
 * Hardware or floating keyboards leave the bottom inset unchanged. */
internal fun rootBarSpace(tab: RootTab, height: Int, imeBottom: Int, navigationBottom: Int): Int {
    if (tab != RootTab.CHIEF) return height
    val covered = (imeBottom - navigationBottom).coerceAtLeast(0)
    return (height - covered).coerceAtLeast(0)
}

@Composable
private fun RootBarSlot(tab: RootTab, content: @Composable () -> Unit) {
    if (tab != RootTab.CHIEF) {
        content()
        return
    }
    val ime = WindowInsets.ime
    val navigation = WindowInsets.navigationBars
    // Measure in the same frame as AppRoot's imePadding. Keep the bar mounted
    // across a press, but leave it unplaced when entirely behind the keyboard.
    Layout(content = content) { children, constraints ->
        val bar = children.single().measure(constraints)
        val visible = rootBarSpace(tab, bar.height, ime.getBottom(this), navigation.getBottom(this))
        layout(bar.width, visible) {
            if (visible > 0) bar.placeRelative(0, 0)
        }
    }
}

@Composable
private fun RootBar(
    tab: RootTab,
    feed: Boolean,
    needsYou: Int,
    feedCount: Int,
    pressed: (Boolean) -> Unit,
    choose: (RootTab) -> Unit,
    search: () -> Unit,
) {
    RootBarSlot(tab) {
        RootBarContent(tab, feed, needsYou, feedCount, pressed, choose, search)
    }
}

@Composable
private fun RootBarContent(
    tab: RootTab,
    feed: Boolean,
    needsYou: Int,
    feedCount: Int,
    pressed: (Boolean) -> Unit,
    choose: (RootTab) -> Unit,
    search: () -> Unit,
) {
    val onPress by rememberUpdatedState(pressed)
    val palette = MaterialTheme.colorScheme
    val dark = palette.background.luminance() < .5f
    val glass = if (dark) Color(0xff1f1f21) else Color(0xfff8f8fa)
    val label = palette.onBackground
    val capsule = Modifier.shadow(if (dark) 1.dp else 7.dp, CircleShape).clip(CircleShape).background(glass)
    Row(
        Modifier.fillMaxWidth().wrapContentWidth().widthIn(max = 540.dp)
            .padding(horizontal = 14.dp, vertical = 6.dp)
            .pointerInput(Unit) {
                awaitEachGesture {
                    awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                    onPress(true)
                    try {
                        do {
                            val event = awaitPointerEvent(PointerEventPass.Final)
                        } while (event.changes.any { it.pressed })
                    } finally {
                        onPress(false)
                    }
                }
            },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(9.dp),
    ) {
        Row(capsule.weight(1f).selectableGroup().padding(4.dp)) {
            for (item in RootTab.shown(feed)) {
                val selected = item == tab
                val icon = when (item) {
                    RootTab.CHIEF -> Icons.Default.ChatBubble
                    RootTab.WORKSPACES -> Icons.Default.Layers
                    RootTab.FEED -> Icons.Default.Notifications
                    RootTab.SETTINGS -> Icons.Default.Settings
                }
                Column(
                    Modifier.weight(1f).testTag("shell.tab.${item.route}").clip(CircleShape)
                        .background(if (selected) label.copy(alpha = .11f) else Color.Transparent)
                        .selectable(selected, role = Role.Tab, onClick = { choose(item) })
                        .heightIn(min = 52.dp).padding(vertical = 4.dp),
                    verticalArrangement = Arrangement.Center,
                    horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    BadgedBox(badge = {
                        val count = when (item) {
                            RootTab.WORKSPACES -> needsYou
                            RootTab.FEED -> feedCount
                            else -> 0
                        }
                        if (count > 0) {
                            Badge(containerColor = Color(0xffff383c), contentColor = Color.White) {
                                Text(count.toString(), fontSize = 10.sp)
                            }
                        }
                    }) { Icon(icon, null, Modifier.size(24.dp), tint = label) }
                    Text(
                        item.title, color = label, fontWeight = FontWeight.Medium,
                        fontSize = 11.sp, lineHeight = 15.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }
        Box(capsule.testTag("shell.search").size(60.dp).clickable(role = Role.Button, onClick = search), contentAlignment = Alignment.Center) {
            Icon(Icons.Default.Search, "Search", Modifier.size(29.dp), tint = label)
        }
    }
}
