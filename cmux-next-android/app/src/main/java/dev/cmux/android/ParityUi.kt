package dev.cmux.android

import android.content.SharedPreferences
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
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
import androidx.compose.ui.platform.LocalConfiguration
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
    val chiefInbox = LocalChiefInbox.current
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
    val window = LocalConfiguration.current
    val wide = WorkspaceLayout(window.screenWidthDp, window.screenHeightDp, null, true).wide
    var wideSearchRequest by rememberSaveable(teamKey, start, linkSequence) { mutableIntStateOf(0) }
    val showDesktop = !demo && route == "screen-sharing"
    val embedded = BuildConfig.DEBUG && demo && prefs.getBoolean("demo.embedAgentInWorkspace", false)
    val standaloneAgent = pushedAgentScene(start, route, demo, wide, embedded)
    val fullScreen = showDesktop || standaloneAgent
    val open: (String) -> Unit = { next ->
        if (next == "signout" || isOnboarding(next)) exit(next)
        else if (wide && next == "search") {
            // Open the sidebar without destroying its stack or the selected detail.
            wideSearchRequest++
            if (tab != RootTab.WORKSPACES) route = RootTab.WORKSPACES.route
        } else {
            val target = RootTab.forRoute(next, feed)
            if (tab == target || next != target.route) {
                if (target == RootTab.WORKSPACES) wideSearchRequest = 0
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
                if (id != teamKey) FeedActionCapability.invalidateTeam(teamKey.orEmpty())
                if (demo) demoTeam = id
                prefs.edit().putString("activeTeam", id).apply()
                route = "chief"
                showTeams = false
            },
        ) {
            val barVisible = pressing || settling || (!immersive && !fullScreen && (feed || tab != RootTab.FEED))
            val navigation: @Composable () -> Unit = {
                if (barVisible) {
                    RootBar(
                        tab, feed, wide,
                        needsYou = workspaceBadge(),
                        feedCount = if (feed) feedBadge() else 0,
                        chiefCount = if (tab == RootTab.CHIEF) 0 else chiefInbox?.session?.tabBadge ?: 0,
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
                            val keepWorkspace = wide && tab == RootTab.WORKSPACES && target == tab
                            if (!openedUnderPress && !keepWorkspace) {
                                if (target != tab) view.performHapticFeedback(android.view.HapticFeedbackConstants.CLOCK_TICK)
                                open(target.route)
                            }
                        },
                        search = { open("search") },
                    )
                }
            }
            // Consume the status inset above the tablet bar. Nested screens still
            // own it when the bar is hidden or placed at the bottom of the window.
            val top = if (wide && barVisible) Modifier.statusBarsPadding() else Modifier
            Column(Modifier.fillMaxSize().then(top)) {
                if (wide) navigation()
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
                                        StandaloneAgentPage(route, open)
                                    } else WorkspacesRoute(
                                        route, menu, setImmersive, open = open, searchRequest = wideSearchRequest,
                                    ) { kind, tabId ->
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
                if (!wide) navigation()
            }
        }
    }
}

@Composable
private fun StandaloneAgentPage(route: String, open: (String) -> Unit) {
    val backSwipeState = rememberComposerBackSwipeState()
    ComposerBackSwipeHandler(backSwipeState, enabled = true) { open("workspaces") }
    Box(Modifier.composerBackSwipeSurface(backSwipeState).fillMaxSize().systemBarsPadding()
        .testTag("agent.page")) {
        AgentRoute(route, "agent", open, manageOriginBack = false, origin = AgentChatOrigin(
            back = { open("workspaces") }, workspace = "cmux",
        ))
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
    wide: Boolean,
    needsYou: Int,
    feedCount: Int,
    chiefCount: Int,
    pressed: (Boolean) -> Unit,
    choose: (RootTab) -> Unit,
    search: () -> Unit,
) {
    if (wide) {
        TabletRootBar(tab, feed, needsYou, feedCount, chiefCount, pressed, choose, search)
    } else {
        RootBarSlot(tab) {
            RootBarContent(tab, feed, needsYou, feedCount, chiefCount, pressed, choose, search)
        }
    }
}

@Composable
private fun Modifier.observeTabPress(pressed: (Boolean) -> Unit): Modifier {
    val onPress by rememberUpdatedState(pressed)
    return pointerInput(Unit) {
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
    }
}

@Composable
internal fun TabletRootBar(
    tab: RootTab,
    feed: Boolean,
    needsYou: Int,
    feedCount: Int,
    chiefCount: Int,
    pressed: (Boolean) -> Unit,
    choose: (RootTab) -> Unit,
    search: () -> Unit,
) {
    val palette = MaterialTheme.colorScheme
    val dark = palette.background.luminance() < .5f
    val background = if (dark) Color(0xff202022) else Color(0xfff1f1f3)
    val selectedFill = if (dark) Color(0xff08080a) else Color.White
    // Keep all tabs reachable under large type without shrinking their hit regions.
    Box(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 5.dp), contentAlignment = Alignment.Center) {
        Row(
            Modifier.testTag("shell.tablet.bar").shadow(2.dp, CircleShape)
                .background(background)
                .horizontalScroll(rememberScrollState()).padding(horizontal = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Row(Modifier.selectableGroup().observeTabPress(pressed)) {
                for (item in RootTab.shown(feed)) {
                    val selected = item == tab
                    val count = when (item) {
                        RootTab.CHIEF -> chiefCount
                        RootTab.WORKSPACES -> needsYou
                        RootTab.FEED -> feedCount
                        else -> 0
                    }
                    Box(
                        Modifier.testTag("shell.tab.${item.route}").clip(CircleShape)
                            .selectable(selected, role = Role.Tab, onClick = { choose(item) })
                            .heightIn(min = 48.dp).padding(vertical = 4.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Box(
                            Modifier.background(if (selected) selectedFill else Color.Transparent, CircleShape)
                                .heightIn(min = 40.dp).padding(horizontal = 17.dp, vertical = 6.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(item.title, color = palette.onBackground, fontSize = 17.sp,
                                fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium, maxLines = 1)
                        }
                        if (count > 0) {
                            Badge(modifier = Modifier.align(Alignment.TopEnd),
                                containerColor = Color(0xffff383c), contentColor = Color.White) {
                                Text(count.toString(), fontSize = 10.sp)
                            }
                        }
                    }
                }
            }
            IconButton(onClick = search, modifier = Modifier.testTag("shell.search")) {
                Icon(Icons.Default.Search, "Search", Modifier.size(22.dp), tint = palette.onBackground)
            }
        }
    }
}

@Composable
private fun RootBarContent(
    tab: RootTab,
    feed: Boolean,
    needsYou: Int,
    feedCount: Int,
    chiefCount: Int,
    pressed: (Boolean) -> Unit,
    choose: (RootTab) -> Unit,
    search: () -> Unit,
) {
    val palette = MaterialTheme.colorScheme
    val dark = palette.background.luminance() < .5f
    val glass = if (dark) Color(0xff1f1f21) else Color(0xfff8f8fa)
    val label = palette.onBackground
    val capsule = Modifier.shadow(if (dark) 1.dp else 7.dp, CircleShape).clip(CircleShape).background(glass)
    Row(
        Modifier.fillMaxWidth().wrapContentWidth().widthIn(max = 540.dp)
            .padding(horizontal = 14.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(9.dp),
    ) {
        // Search is a separate action. Only a tab press may defer hiding the bar.
        Row(capsule.weight(1f).selectableGroup().observeTabPress(pressed).padding(4.dp)) {
            for (item in RootTab.shown(feed)) {
                val selected = item == tab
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
                            RootTab.CHIEF -> chiefCount
                            RootTab.WORKSPACES -> needsYou
                            RootTab.FEED -> feedCount
                            else -> 0
                        }
                        if (count > 0) {
                            Badge(containerColor = Color(0xffff383c), contentColor = Color.White) {
                                Text(count.toString(), fontSize = 10.sp)
                            }
                        }
                    }) {
                        when (item) {
                            RootTab.CHIEF -> ChiefTabGlyph(selected, label)
                            RootTab.WORKSPACES -> WorkspacesTabGlyph(selected, label)
                            RootTab.FEED -> Icon(Icons.Default.Notifications, null, Modifier.size(24.dp), tint = label)
                            RootTab.SETTINGS -> Icon(Icons.Default.Settings, null, Modifier.size(24.dp), tint = label)
                        }
                    }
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
