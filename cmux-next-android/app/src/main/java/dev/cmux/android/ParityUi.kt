package dev.cmux.android

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsBottomHeight
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.ArrowBack
import androidx.compose.material.icons.filled.ArrowForward
import androidx.compose.material.icons.filled.ArrowUpward
import androidx.compose.material.icons.filled.Assignment
import androidx.compose.material.icons.filled.Bolt
import androidx.compose.material.icons.filled.BugReport
import androidx.compose.material.icons.filled.ChatBubble
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Code
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.DarkMode
import androidx.compose.material.icons.filled.DesktopWindows
import androidx.compose.material.icons.filled.Devices
import androidx.compose.material.icons.filled.Done
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.filled.Forward
import androidx.compose.material.icons.filled.Group
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.HelpOutline
import androidx.compose.material.icons.filled.Home
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material.icons.filled.Language
import androidx.compose.material.icons.filled.LightMode
import androidx.compose.material.icons.filled.Link
import androidx.compose.material.icons.filled.List
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Menu
import androidx.compose.material.icons.filled.MoreHoriz
import androidx.compose.material.icons.filled.Notifications
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Send
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.SmartToy
import androidx.compose.material.icons.filled.Splitscreen
import androidx.compose.material.icons.filled.TextFields
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material.icons.filled.Tune
import androidx.compose.material.icons.filled.Videocam
import androidx.compose.material.icons.filled.Wifi
import androidx.compose.material.icons.filled.Workspaces
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Divider
import androidx.compose.material3.DrawerValue
import androidx.compose.material3.rememberDrawerState
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FloatingActionButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalDrawerSheet
import androidx.compose.material3.ModalNavigationDrawer
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.ui.input.pointer.consume
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch

/** Android shell parity surface. State is intentionally explicit so the Kotlin UI can bind to
 * the shared Rust model without duplicating navigation policy in each screen. */
private object ParityColors {
    val black = Color(0xFF000000)
    val panel = Color(0xFF111114)
    val panel2 = Color(0xFF1B1B20)
    val panel3 = Color(0xFF27272D)
    val text = Color(0xFFF5F5F7)
    val secondary = Color(0xFF9B9BA4)
    val accent = Color(0xFF8575FF)
    val green = Color(0xFF39D980)
    val red = Color(0xFFFF5A67)
    val orange = Color(0xFFFFB340)
    val cyan = Color(0xFF65D8FF)
}

private enum class ParityRootTab(val title: String) { CHIEF("Chief"), WORKSPACES("Workspaces"), FEED("Feed"), SETTINGS("Settings") }
private enum class AuthStep { INTRO, SIGN_IN, PAIR, READY }
private enum class Connection { CONNECTED, CONNECTING, OFFLINE, ERROR }
private enum class WorkspaceTabType { TERMINAL, AGENT, BROWSER, SIMULATOR, SCREEN_SHARING, NEW_TAB }

private data class ParityWorkspace(
    val id: String,
    val title: String,
    val mac: String,
    val branch: String,
    val tabCount: Int,
    val connection: Connection,
    val unread: Int = 0,
    val pinned: Boolean = false,
)

private data class ParityTab(val title: String, val type: WorkspaceTabType, val state: String = "Ready")

private val parityWorkspaces = listOf(
    ParityWorkspace("cmux", "cmux", "Lawrence's MacBook Pro", "feat-cmux-next", 6, Connection.CONNECTED, 2, true),
    ParityWorkspace("platform", "cmux-platform", "Lawrence's MacBook Pro", "main", 3, Connection.CONNECTED),
    ParityWorkspace("ghostty", "ghostty", "mini-cmuxs-mac-mini-2", "main", 2, Connection.CONNECTING),
    ParityWorkspace("android", "cmux-next-android", "Lawrence's MacBook Pro", "feat-android", 4, Connection.CONNECTED, 1),
    ParityWorkspace("offline", "offline-demo", "Aziz's MacBook Pro", "release", 1, Connection.OFFLINE),
)

private val parityTabs = listOf(
    ParityTab("zsh", WorkspaceTabType.TERMINAL, "Running"),
    ParityTab("Claude Code", WorkspaceTabType.AGENT, "Waiting for you"),
    ParityTab("cmux.app", WorkspaceTabType.BROWSER, "Connected"),
    ParityTab("iPhone 17 Pro", WorkspaceTabType.SIMULATOR, "Live"),
    ParityTab("Mac screen", WorkspaceTabType.SCREEN_SHARING, "Connected"),
    ParityTab("New tab", WorkspaceTabType.NEW_TAB, ""),
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ParityApp(start: String? = null) {
    var auth by rememberSaveable { mutableStateOf(if (start == "onboarding") AuthStep.INTRO else AuthStep.READY) }
    var appearance by rememberSaveable { mutableStateOf("dark") }
    val colors = if (appearance == "dark") darkColorScheme(
        background = ParityColors.black, surface = ParityColors.panel, primary = ParityColors.accent,
        onBackground = ParityColors.text, onSurface = ParityColors.text,
    ) else lightColorScheme(primary = Color(0xFF5E4EEA))
    MaterialTheme(colorScheme = colors) {
        when (auth) {
            AuthStep.INTRO -> IntroScreen { auth = AuthStep.SIGN_IN }
            AuthStep.SIGN_IN -> SignInScreen { auth = AuthStep.PAIR }
            AuthStep.PAIR -> PairingScreen { auth = AuthStep.READY }
            AuthStep.READY -> ParityShell(
                start = start,
                dark = appearance == "dark",
                onToggleAppearance = { appearance = if (appearance == "dark") "light" else "dark" },
            )
        }
    }
}

@Composable
private fun IntroScreen(continueOnboarding: () -> Unit) {
    Column(Modifier.fillMaxSize().background(ParityColors.black).padding(28.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Spacer(Modifier.weight(1f))
        Box(Modifier.size(100.dp).clip(RoundedCornerShape(28.dp)).background(ParityColors.accent), contentAlignment = Alignment.Center) {
            Text("cm", color = Color.White, fontSize = 34.sp, fontWeight = FontWeight.Black, letterSpacing = (-2).sp)
        }
        Spacer(Modifier.height(24.dp))
        Text("cmux", color = ParityColors.text, fontSize = 36.sp, fontWeight = FontWeight.Bold)
        Spacer(Modifier.height(10.dp))
        Text("Your Macs, terminals and agents,\nin your pocket.", color = ParityColors.secondary, fontSize = 17.sp, lineHeight = 23.sp, textAlign = TextAlign.Center)
        Spacer(Modifier.weight(1f))
        Button(continueOnboarding, Modifier.fillMaxWidth().height(54.dp), shape = RoundedCornerShape(27.dp), colors = ButtonDefaults.buttonColors(containerColor = ParityColors.text, contentColor = Color.Black)) { Text("Get started", fontWeight = FontWeight.Bold) }
        Spacer(Modifier.height(10.dp))
        Text("Already have an account? Sign in", color = ParityColors.secondary, fontSize = 13.sp, modifier = Modifier.clickable(continueOnboarding).padding(12.dp))
    }
}

@Composable
private fun SignInScreen(next: () -> Unit) {
    var email by rememberSaveable { mutableStateOf("") }
    var showError by rememberSaveable { mutableStateOf(false) }
    Column(Modifier.fillMaxSize().background(ParityColors.black).padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) { Text("Sign in", color = ParityColors.text, fontSize = 28.sp, fontWeight = FontWeight.Bold); Spacer(Modifier.weight(1f)); Icon(Icons.Filled.Lock, "Secure sign in", tint = ParityColors.secondary) }
        Spacer(Modifier.height(8.dp)); Text("Connect to the same account you use on cmux.", color = ParityColors.secondary, modifier = Modifier.fillMaxWidth())
        Spacer(Modifier.height(28.dp))
        SignInProvider("Continue with Google", Icons.Filled.Language, Color.White, Color.Black, next)
        SignInProvider("Continue with GitHub", Icons.Filled.Code, ParityColors.panel2, ParityColors.text, next)
        Spacer(Modifier.height(18.dp)); Text("or use email", color = ParityColors.secondary, fontSize = 13.sp)
        Spacer(Modifier.height(10.dp))
        OutlinedTextField(email, { email = it; showError = false }, Modifier.fillMaxWidth(), label = { Text("Email") }, singleLine = true, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email, imeAction = ImeAction.Next))
        Spacer(Modifier.height(10.dp))
        Button({ if (email.contains("@")) next() else showError = true }, Modifier.fillMaxWidth().height(52.dp), shape = RoundedCornerShape(26.dp), colors = ButtonDefaults.buttonColors(containerColor = ParityColors.accent)) { Text("Continue", fontWeight = FontWeight.Bold) }
        if (showError) Text("Enter a valid email address", color = ParityColors.red, fontSize = 13.sp, modifier = Modifier.padding(top = 8.dp))
        Spacer(Modifier.weight(1f)); Text("By continuing, you agree to cmux's Terms and Privacy Policy.", color = ParityColors.secondary, fontSize = 12.sp, textAlign = TextAlign.Center)
    }
}

@Composable
private fun SignInProvider(label: String, icon: androidx.compose.ui.graphics.vector.ImageVector, background: Color, foreground: Color, onClick: () -> Unit) {
    Button(onClick, Modifier.fillMaxWidth().height(52.dp).padding(vertical = 4.dp), shape = RoundedCornerShape(26.dp), colors = ButtonDefaults.buttonColors(containerColor = background, contentColor = foreground)) { Icon(icon, null, Modifier.size(20.dp)); Spacer(Modifier.width(10.dp)); Text(label, fontWeight = FontWeight.SemiBold) }
}

@Composable
private fun PairingScreen(done: () -> Unit) {
    var code by rememberSaveable { mutableStateOf("") }
    var connecting by rememberSaveable { mutableStateOf(false) }
    Column(Modifier.fillMaxSize().background(ParityColors.black).padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Spacer(Modifier.height(20.dp)); Icon(Icons.Filled.Link, null, tint = ParityColors.accent, modifier = Modifier.size(50.dp)); Spacer(Modifier.height(16.dp))
        Text("Connect a Mac", color = ParityColors.text, fontSize = 28.sp, fontWeight = FontWeight.Bold)
        Text("Open cmux on your Mac and enter the six-character code.", color = ParityColors.secondary, textAlign = TextAlign.Center, modifier = Modifier.padding(top = 8.dp))
        Spacer(Modifier.height(28.dp)); OutlinedTextField(code, { code = it.uppercase().take(6) }, Modifier.fillMaxWidth(), label = { Text("Pairing code") }, singleLine = true, textStyle = TextStyle(fontFamily = FontFamily.Monospace, fontSize = 24.sp, letterSpacing = 6.sp, textAlign = TextAlign.Center))
        Spacer(Modifier.height(14.dp)); Button({ connecting = true }, Modifier.fillMaxWidth().height(52.dp), shape = RoundedCornerShape(26.dp), enabled = code.length == 6 && !connecting, colors = ButtonDefaults.buttonColors(containerColor = ParityColors.accent)) { if (connecting) Text("Connecting…") else Text("Connect") }
        if (connecting) { Spacer(Modifier.height(14.dp)); LinearProgressIndicator(Modifier.fillMaxWidth(), color = ParityColors.accent); Spacer(Modifier.height(12.dp)); Text("Waiting for approval on your Mac", color = ParityColors.secondary) }
        Spacer(Modifier.weight(1f)); OutlinedButton({ connecting = false; code = "" }, Modifier.fillMaxWidth()) { Text("Scan QR code") }; Spacer(Modifier.height(8.dp)); TextButton(done) { Text("Skip for now") }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ParityShell(start: String?, dark: Boolean, onToggleAppearance: () -> Unit) {
    val startTab = when (start?.lowercase()) { "workspaces" -> ParityRootTab.WORKSPACES; "feed" -> ParityRootTab.FEED; "settings", "more" -> ParityRootTab.SETTINGS; else -> ParityRootTab.CHIEF }
    var tab by rememberSaveable { mutableStateOf(startTab) }
    var drawer by rememberSaveable { mutableStateOf(false) }
    var selectedWorkspace by rememberSaveable { mutableStateOf<String?>(null) }
    var search by rememberSaveable { mutableStateOf(false) }
    var refresh by rememberSaveable { mutableStateOf(false) }
    val snackbar = remember { SnackbarHostState() }
    val scope = rememberCoroutineScope()
    val drawerState = rememberDrawerState(initialValue = DrawerValue.Closed)
    LaunchedEffect(drawer) { if (drawer) drawerState.open() else drawerState.close() }
    ModalNavigationDrawer(drawerState = drawerState, onDismissRequest = { drawer = false }, gesturesEnabled = true, drawerContent = {
        ModalDrawerSheet(drawerContainerColor = ParityColors.panel) { TeamDrawer(onClose = { drawer = false }, onSelect = { tab = it; drawer = false }) }
    }) {
        Scaffold(
            containerColor = ParityColors.black,
            snackbarHost = { SnackbarHost(snackbar) },
            topBar = {
                if (selectedWorkspace == null && !search) TopAppBar(
                    title = { Text(if (tab == ParityRootTab.CHIEF) "Chief" else tab.title, fontWeight = FontWeight.Bold, color = ParityColors.text) },
                    navigationIcon = { IconButton({ drawer = true }) { Icon(Icons.Filled.Menu, "Open teams") } },
                    actions = { IconButton({ search = true }) { Icon(Icons.Filled.Search, "Search") }; if (tab == ParityRootTab.WORKSPACES) IconButton({ refresh = !refresh }) { Icon(Icons.Filled.Refresh, "Refresh") } },
                    colors = TopAppBarDefaults.topAppBarColors(containerColor = ParityColors.black),
                )
            },
            bottomBar = {
                if (selectedWorkspace == null && !search) NavigationBar(containerColor = ParityColors.panel) {
                    listOf(ParityRootTab.CHIEF to Icons.Filled.ChatBubble, ParityRootTab.WORKSPACES to Icons.Filled.Workspaces, ParityRootTab.FEED to Icons.Filled.Notifications, ParityRootTab.SETTINGS to Icons.Filled.Settings).forEach { (item, icon) ->
                        NavigationBarItem(selected = tab == item, onClick = { tab = item }, icon = { if (item == ParityRootTab.FEED) BadgedBox({ Badge { Text("2") } }) { Icon(icon, null) } else Icon(icon, null) }, label = { Text(item.title) }, colors = NavigationBarItemDefaults.colors(selectedIconColor = ParityColors.text, selectedTextColor = ParityColors.text, indicatorColor = ParityColors.panel2, unselectedIconColor = ParityColors.secondary, unselectedTextColor = ParityColors.secondary))
                    }
                }
            },
            floatingActionButton = { if (selectedWorkspace == null && (tab == ParityRootTab.CHIEF || tab == ParityRootTab.WORKSPACES)) FloatingActionButton({ scope.launch { snackbar.showSnackbar("New conversation is ready") } }, containerColor = ParityColors.accent, contentColor = Color.White) { Icon(Icons.Filled.Add, "New") } },
        ) { padding ->
            Box(Modifier.fillMaxSize().padding(padding)) {
                when {
                    search -> SearchOverlay(close = { search = false }, openWorkspace = { selectedWorkspace = it; search = false })
                    selectedWorkspace != null -> WorkspacePage(workspace = parityWorkspaces.first { it.id == selectedWorkspace }, back = { selectedWorkspace = null }, snackbar = snackbar)
                    tab == ParityRootTab.CHIEF -> ChiefHome(openWorkspace = { selectedWorkspace = it })
                    tab == ParityRootTab.WORKSPACES -> WorkspacesPage(refresh = refresh, openWorkspace = { selectedWorkspace = it })
                    tab == ParityRootTab.FEED -> FeedPage(snackbar)
                    tab == ParityRootTab.SETTINGS -> SettingsPage(dark = dark, toggleAppearance = onToggleAppearance)
                }
            }
        }
    }
}

@Composable
private fun TeamDrawer(onClose: () -> Unit, onSelect: (ParityRootTab) -> Unit) {
    Column(Modifier.fillMaxSize().padding(20.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) { Box(Modifier.size(38.dp).clip(RoundedCornerShape(10.dp)).background(ParityColors.orange), contentAlignment = Alignment.Center) { Text("M", color = Color.Black, fontWeight = FontWeight.Bold) }; Spacer(Modifier.width(12.dp)); Column { Text("Manaflow", color = ParityColors.text, fontWeight = FontWeight.Bold); Text("Personal team", color = ParityColors.secondary, fontSize = 12.sp) }; Spacer(Modifier.weight(1f)); IconButton(onClose) { Icon(Icons.Filled.Close, "Close") } }
        Spacer(Modifier.height(22.dp)); DrawerRow(Icons.Filled.ChatBubble, "Chief") { onSelect(ParityRootTab.CHIEF) }; DrawerRow(Icons.Filled.Workspaces, "Workspaces") { onSelect(ParityRootTab.WORKSPACES) }; DrawerRow(Icons.Filled.Notifications, "Feed", "2") { onSelect(ParityRootTab.FEED) }; DrawerRow(Icons.Filled.Settings, "Settings") { onSelect(ParityRootTab.SETTINGS) }
        Spacer(Modifier.height(18.dp)); Divider(color = ParityColors.panel2); Spacer(Modifier.height(12.dp)); Text("CONNECTED MACS", color = ParityColors.secondary, fontSize = 11.sp, fontWeight = FontWeight.Bold); Spacer(Modifier.height(8.dp)); MacConnectionRow("Lawrence's MacBook Pro", Connection.CONNECTED); MacConnectionRow("mini-cmuxs-mac-mini-2", Connection.CONNECTING); MacConnectionRow("Aziz's MacBook Pro", Connection.OFFLINE)
        Spacer(Modifier.weight(1f)); OutlinedButton({}, Modifier.fillMaxWidth()) { Icon(Icons.Filled.Add, null); Spacer(Modifier.width(8.dp)); Text("Connect another Mac") }
    }
}

@Composable private fun DrawerRow(icon: androidx.compose.ui.graphics.vector.ImageVector, label: String, badge: String? = null, onClick: () -> Unit) { Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).clickable(onClick).padding(13.dp), verticalAlignment = Alignment.CenterVertically) { Icon(icon, null, tint = ParityColors.secondary); Spacer(Modifier.width(14.dp)); Text(label, color = ParityColors.text, fontSize = 16.sp, modifier = Modifier.weight(1f)); if (badge != null) Badge { Text(badge) } } }
@Composable private fun MacConnectionRow(name: String, state: Connection) { Row(Modifier.fillMaxWidth().padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) { Icon(Icons.Filled.Devices, null, tint = ParityColors.secondary, modifier = Modifier.size(20.dp)); Spacer(Modifier.width(12.dp)); Text(name, color = ParityColors.text, fontSize = 14.sp, modifier = Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis); ConnectionDot(state) } }
@Composable private fun ConnectionDot(connection: Connection) { Box(Modifier.size(9.dp).clip(CircleShape).background(when (connection) { Connection.CONNECTED -> ParityColors.green; Connection.CONNECTING -> ParityColors.orange; Connection.OFFLINE, Connection.ERROR -> ParityColors.secondary })) }

@Composable
private fun ChiefHome(openWorkspace: (String) -> Unit) {
    var composer by rememberSaveable { mutableStateOf("") }
    val focus = LocalFocusManager.current
    LazyColumn(Modifier.fillMaxSize().imePadding().padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item { Spacer(Modifier.height(4.dp)); Text("Ask Chief about your Macs", color = ParityColors.secondary, fontSize = 14.sp); ChiefMessage("Chief", "Good evening. I can see 2 Macs, 4 workspaces and 3 active agents.", false); ChiefMessage("You", "What's running right now?", true); ChiefMessage("Chief", "Claude Code is waiting in cmux, while Codex is finishing the platform migration.", false) }
        item { Text("Needs you", color = ParityColors.text, fontWeight = FontWeight.Bold, fontSize = 16.sp, modifier = Modifier.padding(top = 6.dp)); Card(colors = CardDefaults.cardColors(containerColor = ParityColors.panel), shape = RoundedCornerShape(16.dp), modifier = Modifier.fillMaxWidth()) { Column(Modifier.padding(14.dp)) { Row(verticalAlignment = Alignment.CenterVertically) { Icon(Icons.Filled.Bolt, null, tint = ParityColors.orange); Spacer(Modifier.width(8.dp)); Text("Claude Code · cmux", color = ParityColors.text, fontWeight = FontWeight.SemiBold); Spacer(Modifier.weight(1f)); Text("2m", color = ParityColors.secondary, fontSize = 12.sp) }; Spacer(Modifier.height(8.dp)); Text("Run the iOS kit tests on the fleet Mac before pushing?", color = ParityColors.text); Spacer(Modifier.height(10.dp)); Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) { Button({ }, colors = ButtonDefaults.buttonColors(containerColor = ParityColors.accent)) { Text("Yes") }; OutlinedButton({}) { Text("Later") } } } } }
        item { Text("Active workspaces", color = ParityColors.text, fontWeight = FontWeight.Bold, fontSize = 16.sp, modifier = Modifier.padding(top = 6.dp)); parityWorkspaces.filter { it.connection == Connection.CONNECTED }.forEach { workspace -> WorkspaceCompactRow(workspace) { openWorkspace(workspace.id) } } }
        item { Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(24.dp)).background(ParityColors.panel2).padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) { BasicTextField(composer, { composer = it }, Modifier.weight(1f), textStyle = TextStyle(color = ParityColors.text, fontSize = 16.sp), singleLine = true, keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send), decorationBox = { inner -> if (composer.isEmpty()) Text("Message Chief", color = ParityColors.secondary); inner() }); IconButton({ focus.clearFocus(); composer = "" }, enabled = composer.isNotBlank()) { Icon(Icons.Filled.ArrowUpward, "Send", tint = if (composer.isNotBlank()) ParityColors.text else ParityColors.secondary, modifier = Modifier.clip(CircleShape).background(if (composer.isNotBlank()) ParityColors.accent else ParityColors.panel3).padding(7.dp)) } } }
        item { Spacer(Modifier.height(90.dp)) }
    }
}
@Composable private fun ChiefMessage(author: String, body: String, mine: Boolean) { Row(Modifier.fillMaxWidth(), horizontalArrangement = if (mine) Arrangement.End else Arrangement.Start) { Column(Modifier.widthIn(max = 320.dp).clip(RoundedCornerShape(18.dp)).background(if (mine) ParityColors.accent else ParityColors.panel).padding(12.dp)) { Text(author, color = if (mine) Color.White.copy(alpha = .7f) else ParityColors.secondary, fontSize = 12.sp, fontWeight = FontWeight.Bold); Spacer(Modifier.height(4.dp)); Text(body, color = Color.White, fontSize = 15.sp, lineHeight = 21.sp) } } }

@Composable
private fun WorkspacesPage(refresh: Boolean, openWorkspace: (String) -> Unit) {
    var query by rememberSaveable { mutableStateOf("") }
    var filter by rememberSaveable { mutableStateOf("All") }
    val visible = parityWorkspaces.filter { it.title.contains(query, true) || it.mac.contains(query, true) }.filter { filter == "All" || (filter == "Connected" && it.connection == Connection.CONNECTED) || (filter == "Offline" && it.connection != Connection.CONNECTED) }
    LazyColumn(Modifier.fillMaxSize().padding(horizontal = 16.dp)) {
        item { if (refresh) LinearProgressIndicator(Modifier.fillMaxWidth(), color = ParityColors.accent); OutlinedTextField(query, { query = it }, Modifier.fillMaxWidth().padding(vertical = 10.dp), singleLine = true, placeholder = { Text("Search workspaces") }, leadingIcon = { Icon(Icons.Filled.Search, null) }); Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) { listOf("All", "Connected", "Offline").forEach { choice -> FilterChip(choice, filter == choice) { filter = choice } } }; Spacer(Modifier.height(12.dp)); Text("WORKSPACES", color = ParityColors.secondary, fontSize = 12.sp, fontWeight = FontWeight.Bold) }
        if (visible.isEmpty()) item { EmptyState(Icons.Filled.Workspaces, "No workspaces", "Try a different search or connect a Mac.") }
        items(visible, key = { it.id }) { workspace -> WorkspaceRow(workspace) { openWorkspace(workspace.id) } }
        item { Spacer(Modifier.height(90.dp)) }
    }
}
@Composable private fun FilterChip(label: String, selected: Boolean, onClick: () -> Unit) { Text(label, color = if (selected) Color.White else ParityColors.secondary, fontSize = 13.sp, modifier = Modifier.clip(RoundedCornerShape(16.dp)).background(if (selected) ParityColors.accent else ParityColors.panel2).clickable(onClick).padding(horizontal = 14.dp, vertical = 8.dp)) }
@Composable private fun WorkspaceRow(workspace: ParityWorkspace, onClick: () -> Unit) { Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).clickable(onClick).padding(vertical = 14.dp, horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) { Box(Modifier.size(44.dp).clip(RoundedCornerShape(12.dp)).background(ParityColors.panel2), contentAlignment = Alignment.Center) { Icon(Icons.Filled.Folder, null, tint = ParityColors.accent) }; Spacer(Modifier.width(12.dp)); Column(Modifier.weight(1f)) { Row(verticalAlignment = Alignment.CenterVertically) { Text(workspace.title, color = ParityColors.text, fontSize = 17.sp, fontWeight = FontWeight.SemiBold); if (workspace.pinned) { Spacer(Modifier.width(6.dp)); Icon(Icons.Filled.Lock, "Pinned", tint = ParityColors.orange, modifier = Modifier.size(13.dp)) } }; Text(workspace.mac, color = ParityColors.secondary, fontSize = 13.sp); Text("${workspace.branch} · ${workspace.tabCount} tabs", color = ParityColors.secondary, fontSize = 12.sp) }; Column(horizontalAlignment = Alignment.End) { ConnectionDot(workspace.connection); if (workspace.unread > 0) { Spacer(Modifier.height(5.dp)); Badge { Text(workspace.unread.toString()) } } } } }
@Composable private fun WorkspaceCompactRow(workspace: ParityWorkspace, onClick: () -> Unit) { Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(13.dp)).background(ParityColors.panel).clickable(onClick).padding(12.dp), verticalAlignment = Alignment.CenterVertically) { Icon(Icons.Filled.Folder, null, tint = ParityColors.accent); Spacer(Modifier.width(10.dp)); Column(Modifier.weight(1f)) { Text(workspace.title, color = ParityColors.text, fontWeight = FontWeight.SemiBold); Text("${workspace.mac} · ${workspace.branch}", color = ParityColors.secondary, fontSize = 12.sp) }; ConnectionDot(workspace.connection) } }

@Composable
private fun WorkspacePage(workspace: ParityWorkspace, back: () -> Unit, snackbar: SnackbarHostState) {
    var selected by rememberSaveable { mutableStateOf(0) }
    var overview by rememberSaveable { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val tabs = parityTabs.take(workspace.tabCount.coerceAtMost(parityTabs.size))
    Column(Modifier.fillMaxSize().background(ParityColors.black)) {
        Row(Modifier.fillMaxWidth().padding(start = 4.dp, end = 8.dp, top = 6.dp), verticalAlignment = Alignment.CenterVertically) { IconButton(back) { Icon(Icons.Filled.ArrowBack, "Back to workspaces") }; Column(Modifier.weight(1f)) { Text(workspace.title, color = ParityColors.text, fontWeight = FontWeight.Bold); Text(workspace.mac, color = ParityColors.secondary, fontSize = 12.sp) }; ConnectionDot(workspace.connection); IconButton({ overview = !overview }) { Icon(if (overview) Icons.Filled.Close else Icons.Filled.Splitscreen, "Tab overview") }; IconButton({ scope.launch { snackbar.showSnackbar("Workspace actions") } }) { Icon(Icons.Filled.MoreHoriz, "More actions") } }
        if (overview) TabOverview(tabs, selected, onSelect = { selected = it; overview = false }, onClose = { }) else {
            TabStrip(tabs, selected, onSelect = { selected = it }, onMove = { delta -> selected = (selected + delta).coerceIn(0, tabs.lastIndex) })
            if (workspace.connection == Connection.OFFLINE) OfflineBanner { }
            Box(Modifier.fillMaxSize()) { if (tabs.isEmpty()) EmptyState(Icons.Filled.Workspaces, "No tabs", "Create a tab on the Mac to get started.") else WorkspaceTabContent(tabs[selected], onCommand = { scope.launch { snackbar.showSnackbar(it) } }) }
        }
    }
}
@Composable private fun TabStrip(tabs: List<ParityTab>, selected: Int, onSelect: (Int) -> Unit, onMove: (Int) -> Unit) { Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 8.dp, vertical = 8.dp).pointerInput(tabs, selected) { detectDragGestures(onDragEnd = { }) { change, amount -> if (kotlin.math.abs(amount.x) > 20) { change.consume(); onMove(if (amount.x < 0) 1 else -1) } } }, horizontalArrangement = Arrangement.spacedBy(6.dp)) { tabs.forEachIndexed { index, tab -> Row(Modifier.clip(RoundedCornerShape(9.dp)).background(if (index == selected) ParityColors.panel3 else ParityColors.panel).clickable { onSelect(index) }.padding(horizontal = 11.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) { Icon(tab.type.icon(), null, tint = if (index == selected) ParityColors.accent else ParityColors.secondary, modifier = Modifier.size(15.dp)); Spacer(Modifier.width(6.dp)); Text(tab.title, color = if (index == selected) ParityColors.text else ParityColors.secondary, fontSize = 13.sp, maxLines = 1) } }; Row(Modifier.clip(RoundedCornerShape(9.dp)).background(ParityColors.panel).clickable { onSelect(tabs.lastIndex) }.padding(horizontal = 11.dp, vertical = 8.dp)) { Icon(Icons.Filled.Add, "New tab", tint = ParityColors.secondary, modifier = Modifier.size(16.dp)) } } }
@Composable private fun TabOverview(tabs: List<ParityTab>, selected: Int, onSelect: (Int) -> Unit, onClose: () -> Unit) { LazyColumn(Modifier.fillMaxSize().padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) { item { Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) { Text("Tabs", color = ParityColors.text, fontSize = 20.sp, fontWeight = FontWeight.Bold); Spacer(Modifier.weight(1f)); Text("${tabs.size} open", color = ParityColors.secondary) } }; itemsIndexed(tabs) { index, tab -> Card(Modifier.fillMaxWidth().clickable { onSelect(index) }, colors = CardDefaults.cardColors(containerColor = if (index == selected) ParityColors.panel3 else ParityColors.panel), shape = RoundedCornerShape(14.dp)) { Row(Modifier.padding(14.dp), verticalAlignment = Alignment.CenterVertically) { Box(Modifier.size(46.dp).clip(RoundedCornerShape(10.dp)).background(ParityColors.black), contentAlignment = Alignment.Center) { Icon(tab.type.icon(), null, tint = ParityColors.accent) }; Spacer(Modifier.width(12.dp)); Column(Modifier.weight(1f)) { Text(tab.title, color = ParityColors.text, fontWeight = FontWeight.SemiBold); Text(tab.state, color = ParityColors.secondary, fontSize = 13.sp) }; Icon(Icons.Filled.Close, "Close ${tab.title}", tint = ParityColors.secondary) } } }; item { Spacer(Modifier.height(70.dp)) } } }
private fun WorkspaceTabType.icon() = when (this) { WorkspaceTabType.TERMINAL -> Icons.Filled.Terminal; WorkspaceTabType.AGENT -> Icons.Filled.SmartToy; WorkspaceTabType.BROWSER -> Icons.Filled.Language; WorkspaceTabType.SIMULATOR -> Icons.Filled.Devices; WorkspaceTabType.SCREEN_SHARING -> Icons.Filled.Videocam; WorkspaceTabType.NEW_TAB -> Icons.Filled.Add }
@Composable private fun OfflineBanner(onRetry: () -> Unit) { Row(Modifier.fillMaxWidth().background(Color(0xFF2B2020)).padding(horizontal = 14.dp, vertical = 9.dp), verticalAlignment = Alignment.CenterVertically) { Icon(Icons.Filled.Wifi, null, tint = ParityColors.red, modifier = Modifier.size(16.dp)); Spacer(Modifier.width(8.dp)); Text("This Mac is offline", color = ParityColors.text, fontSize = 13.sp, modifier = Modifier.weight(1f)); TextButton(onRetry) { Text("Retry", color = ParityColors.orange) } } }
@Composable private fun WorkspaceTabContent(tab: ParityTab, onCommand: (String) -> Unit) { when (tab.type) { WorkspaceTabType.TERMINAL -> TerminalTab(onCommand); WorkspaceTabType.AGENT -> AgentTab(onCommand); WorkspaceTabType.BROWSER -> BrowserTab(onCommand); WorkspaceTabType.SIMULATOR -> SimulatorTab(); WorkspaceTabType.SCREEN_SHARING -> ScreenSharingTab(); WorkspaceTabType.NEW_TAB -> NewTabTab(onSelect = onCommand) } }

@Composable private fun TerminalTab(onCommand: (String) -> Unit) { var input by rememberSaveable { mutableStateOf("") }; val output = listOf("$ git status --short", " M cmux-next-ios/", "?? cmux-next-android/", "$ cargo test -p cmux-mobile-link", "running 42 tests", "test result: ok. 42 passed") ; Column(Modifier.fillMaxSize().background(Color(0xFF050506)).imePadding()) { Row(Modifier.fillMaxWidth().padding(12.dp), verticalAlignment = Alignment.CenterVertically) { Icon(Icons.Filled.Terminal, null, tint = ParityColors.green); Spacer(Modifier.width(8.dp)); Text("zsh", color = ParityColors.text, fontFamily = FontFamily.Monospace); Spacer(Modifier.weight(1f)); Text("Connected", color = ParityColors.green, fontSize = 12.sp) }; Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(horizontal = 14.dp, vertical = 8.dp)) { output.forEach { Text(it, color = if (it.startsWith("test result")) ParityColors.green else ParityColors.text, fontFamily = FontFamily.Monospace, fontSize = 13.sp, lineHeight = 20.sp) } }; Row(Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 10.dp), horizontalArrangement = Arrangement.spacedBy(7.dp)) { listOf("⌃C", "⌃D", "↑", "↓", "Tab", "Esc", "⌘K").forEach { key -> Text(key, color = ParityColors.text, fontFamily = FontFamily.Monospace, modifier = Modifier.clip(RoundedCornerShape(7.dp)).background(ParityColors.panel2).clickable { onCommand("Sent $key") }.padding(horizontal = 13.dp, vertical = 10.dp)) } }; Row(Modifier.fillMaxWidth().padding(10.dp).clip(RoundedCornerShape(12.dp)).background(ParityColors.panel2).padding(horizontal = 12.dp, vertical = 5.dp), verticalAlignment = Alignment.CenterVertically) { BasicTextField(input, { input = it }, Modifier.weight(1f), textStyle = TextStyle(color = ParityColors.text, fontFamily = FontFamily.Monospace, fontSize = 14.sp), singleLine = true, decorationBox = { inner -> if (input.isEmpty()) Text("Type a command…", color = ParityColors.secondary, fontFamily = FontFamily.Monospace); inner() }); IconButton({ if (input.isNotBlank()) { onCommand("Ran: $input"); input = "" } }, enabled = input.isNotBlank()) { Icon(Icons.Filled.ArrowUpward, "Run command", tint = if (input.isNotBlank()) ParityColors.accent else ParityColors.secondary) } } } }

@Composable private fun AgentTab(onCommand: (String) -> Unit) { var draft by rememberSaveable { mutableStateOf("") }; Column(Modifier.fillMaxSize().imePadding()) { LazyColumn(Modifier.weight(1f).padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) { item { Spacer(Modifier.height(8.dp)); Text("Claude Code", color = ParityColors.text, fontSize = 18.sp, fontWeight = FontWeight.Bold); Text("cmux · feat-cmux-next", color = ParityColors.secondary, fontSize = 13.sp) }; item { ChiefMessage("You", "Audit the Android parity surface and list what is missing.", true) }; item { ChiefMessage("Claude Code", "I found the Chief, Workspaces, Feed and Settings routes. The terminal and browser tabs are connected to the shared model.", false) }; item { Card(colors = CardDefaults.cardColors(containerColor = ParityColors.panel), shape = RoundedCornerShape(12.dp)) { Column(Modifier.padding(12.dp)) { Row(verticalAlignment = Alignment.CenterVertically) { Icon(Icons.Filled.Assignment, null, tint = ParityColors.accent); Spacer(Modifier.width(8.dp)); Text("Needs approval", color = ParityColors.text, fontWeight = FontWeight.SemiBold) }; Spacer(Modifier.height(6.dp)); Text("Run the Android emulator proof suite?", color = ParityColors.text); Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.padding(top = 10.dp)) { Button({ onCommand("Approved") }, colors = ButtonDefaults.buttonColors(containerColor = ParityColors.accent)) { Text("Approve") }; OutlinedButton({ onCommand("Declined") }) { Text("Decline") } } } } } }; Row(Modifier.fillMaxWidth().padding(10.dp).clip(RoundedCornerShape(24.dp)).background(ParityColors.panel2).padding(horizontal = 14.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) { Icon(Icons.Filled.Add, "Attach", tint = ParityColors.secondary); Spacer(Modifier.width(8.dp)); BasicTextField(draft, { draft = it }, Modifier.weight(1f), textStyle = TextStyle(color = ParityColors.text, fontSize = 15.sp), singleLine = false, decorationBox = { inner -> if (draft.isEmpty()) Text("Message agent…", color = ParityColors.secondary); inner() }); IconButton({ if (draft.isNotBlank()) { onCommand("Message sent"); draft = "" } }) { Icon(Icons.Filled.Send, "Send", tint = ParityColors.accent) } } } }

@Composable private fun BrowserTab(onCommand: (String) -> Unit) { var address by rememberSaveable { mutableStateOf("https://cmux.app") }; Column(Modifier.fillMaxSize()) { Row(Modifier.fillMaxWidth().padding(10.dp).clip(RoundedCornerShape(11.dp)).background(ParityColors.panel2).padding(horizontal = 10.dp, vertical = 5.dp), verticalAlignment = Alignment.CenterVertically) { Icon(Icons.Filled.Lock, "Secure", tint = ParityColors.green, modifier = Modifier.size(15.dp)); Spacer(Modifier.width(7.dp)); BasicTextField(address, { address = it }, Modifier.weight(1f), textStyle = TextStyle(color = ParityColors.text, fontSize = 13.sp), singleLine = true); IconButton({ onCommand("Reloaded $address") }) { Icon(Icons.Filled.Refresh, "Reload", tint = ParityColors.secondary) } }; Box(Modifier.weight(1f).fillMaxWidth().padding(16.dp).clip(RoundedCornerShape(16.dp)).background(Color(0xFF15151A)), contentAlignment = Alignment.Center) { Column(horizontalAlignment = Alignment.CenterHorizontally) { Icon(Icons.Filled.Language, null, tint = ParityColors.accent, modifier = Modifier.size(52.dp)); Spacer(Modifier.height(12.dp)); Text("cmux", color = ParityColors.text, fontSize = 28.sp, fontWeight = FontWeight.Bold); Text("Your connected workspace", color = ParityColors.secondary); Spacer(Modifier.height(20.dp)); Button({ onCommand("Opened cmux.app") }, colors = ButtonDefaults.buttonColors(containerColor = ParityColors.accent)) { Text("Open dashboard") } } }; Row(Modifier.fillMaxWidth().padding(10.dp), horizontalArrangement = Arrangement.SpaceEvenly) { IconButton({ onCommand("Back") }) { Icon(Icons.Filled.ArrowBack, "Back") }; IconButton({ onCommand("Forward") }) { Icon(Icons.Filled.ArrowForward, "Forward") }; IconButton({ onCommand("Share") }) { Icon(Icons.Filled.Share, "Share") }; IconButton({ onCommand("New tab") }) { Icon(Icons.Filled.Add, "New tab") } } } }
@Composable private fun SimulatorTab() { Column(Modifier.fillMaxSize().padding(18.dp), horizontalAlignment = Alignment.CenterHorizontally) { Text("iPhone 17 Pro", color = ParityColors.text, fontSize = 18.sp, fontWeight = FontWeight.Bold); Text("Live simulator stream", color = ParityColors.secondary, fontSize = 13.sp); Spacer(Modifier.height(16.dp)); Box(Modifier.width(250.dp).height(500.dp).clip(RoundedCornerShape(28.dp)).background(Color(0xFF1A1A21)).border(3.dp, ParityColors.panel3, RoundedCornerShape(28.dp)), contentAlignment = Alignment.Center) { Column(horizontalAlignment = Alignment.CenterHorizontally) { Icon(Icons.Filled.Devices, null, tint = ParityColors.accent, modifier = Modifier.size(48.dp)); Spacer(Modifier.height(10.dp)); Text("Simulator ready", color = ParityColors.text); Text("Touch events are forwarded", color = ParityColors.secondary, fontSize = 12.sp) } } } }
@Composable private fun ScreenSharingTab() { Column(Modifier.fillMaxSize().padding(18.dp)) { Row(verticalAlignment = Alignment.CenterVertically) { Icon(Icons.Filled.Videocam, null, tint = ParityColors.green); Spacer(Modifier.width(8.dp)); Text("Mac screen", color = ParityColors.text, fontWeight = FontWeight.Bold); Spacer(Modifier.weight(1f)); Text("Live", color = ParityColors.green, fontSize = 12.sp) }; Spacer(Modifier.height(14.dp)); Box(Modifier.fillMaxWidth().weight(1f).clip(RoundedCornerShape(14.dp)).background(Color(0xFF17171C)), contentAlignment = Alignment.Center) { Column(horizontalAlignment = Alignment.CenterHorizontally) { Icon(Icons.Filled.DesktopWindows, null, tint = ParityColors.secondary, modifier = Modifier.size(50.dp)); Text("Screen sharing preview", color = ParityColors.secondary, modifier = Modifier.padding(top = 10.dp)) } }; Spacer(Modifier.height(12.dp)); Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceEvenly) { OutlinedButton({}) { Icon(Icons.Filled.Pause, null); Spacer(Modifier.width(6.dp)); Text("Pause") }; OutlinedButton({}) { Icon(Icons.Filled.Share, null); Spacer(Modifier.width(6.dp)); Text("Share") } } } }
@Composable private fun NewTabTab(onSelect: (String) -> Unit) { Column(Modifier.fillMaxSize().padding(18.dp)) { Text("New tab", color = ParityColors.text, fontSize = 21.sp, fontWeight = FontWeight.Bold); Text("Choose what to open in this workspace", color = ParityColors.secondary, modifier = Modifier.padding(top = 5.dp)); Spacer(Modifier.height(18.dp)); listOf("Terminal" to Icons.Filled.Terminal, "Agent chat" to Icons.Filled.SmartToy, "Browser" to Icons.Filled.Language, "Screen sharing" to Icons.Filled.Videocam).forEach { (label, icon) -> Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(ParityColors.panel).clickable { onSelect("Opened $label") }.padding(15.dp), verticalAlignment = Alignment.CenterVertically) { Icon(icon, null, tint = ParityColors.accent); Spacer(Modifier.width(14.dp)); Text(label, color = ParityColors.text, fontSize = 16.sp, modifier = Modifier.weight(1f)); Icon(Icons.Filled.ArrowForward, null, tint = ParityColors.secondary) }; Spacer(Modifier.height(9.dp)) } } }

@Composable private fun FeedPage(snackbar: SnackbarHostState) { val scope = rememberCoroutineScope(); var filter by rememberSaveable { mutableStateOf("All") }; val events = listOf(Triple("Needs your answer", "Claude Code · cmux", "Run the iOS kit tests on the fleet Mac before pushing?"), Triple("Finished", "Codex · cmux-platform", "Migrated device registry to Hyperdrive. 14 files changed, tests green."), Triple("Artifact", "Claude Code · cmux-next-android", "Emulator screenshots of the Workspaces tab are ready.")); LazyColumn(Modifier.fillMaxSize().padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) { item { Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) { listOf("All", "Needs you", "Done").forEach { FilterChip(it, filter == it) { filter = it } } }; Spacer(Modifier.height(8.dp)) }; items(events.filter { filter == "All" || (filter == "Needs you" && it.first == "Needs your answer") || (filter == "Done" && it.first != "Needs your answer") }) { event -> Card(colors = CardDefaults.cardColors(containerColor = ParityColors.panel), shape = RoundedCornerShape(16.dp), modifier = Modifier.fillMaxWidth()) { Column(Modifier.padding(15.dp)) { Row { Text(event.second, color = ParityColors.secondary, fontSize = 12.sp, modifier = Modifier.weight(1f)); Text("now", color = ParityColors.secondary, fontSize = 12.sp) }; Text(event.first, color = if (event.first == "Needs your answer") ParityColors.orange else ParityColors.text, fontWeight = FontWeight.Bold, fontSize = 16.sp, modifier = Modifier.padding(top = 5.dp)); Text(event.third, color = ParityColors.text, fontSize = 14.sp, lineHeight = 20.sp, modifier = Modifier.padding(top = 5.dp)); if (event.first == "Needs your answer") Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.padding(top = 10.dp)) { Button({ scope.launch { snackbar.showSnackbar("Approved") } }, colors = ButtonDefaults.buttonColors(containerColor = ParityColors.accent)) { Text("Approve") }; OutlinedButton({ scope.launch { snackbar.showSnackbar("Saved for later") } }) { Text("Later") } } } } }; item { Spacer(Modifier.height(80.dp)) } } }

@Composable private fun SettingsPage(dark: Boolean, toggleAppearance: () -> Unit) { var biometrics by rememberSaveable { mutableStateOf(true) }; var notifications by rememberSaveable { mutableStateOf(true) }; LazyColumn(Modifier.fillMaxSize().padding(16.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) { item { SettingsCard("ACCOUNT") { SettingsRow(Icons.Filled.Group, "Account", "lawrence@manaflow.ai"); SettingsRow(Icons.Filled.Group, "Team", "Manaflow"); SettingsRow(Icons.Filled.Devices, "Paired Macs", "2") } }; item { SettingsCard("APPEARANCE") { SettingsRow(Icons.Filled.DarkMode, "Theme", if (dark) "Dark" else "Light", onClick = toggleAppearance); SettingsRow(Icons.Filled.Tune, "Accent color", "Purple"); SettingsRow(Icons.Filled.TextFields, "Terminal font", "SF Mono · 14 pt") } }; item { SettingsCard("SECURITY") { SettingsToggleRow(Icons.Filled.Lock, "Require biometrics", "Unlock with fingerprint or face", biometrics) { biometrics = it }; SettingsToggleRow(Icons.Filled.Notifications, "Notifications", "Approvals and agent messages", notifications) { notifications = it } } }; item { SettingsCard("CONNECTION") { SettingsRow(Icons.Filled.Wifi, "Transport", "WebRTC · WireGuard fallback"); SettingsRow(Icons.Filled.Link, "Connection details", "Direct and relay paths"); SettingsRow(Icons.Filled.Refresh, "Sync", "Last synced just now") } }; item { SettingsCard("SUPPORT") { SettingsRow(Icons.Filled.HelpOutline, "Help and diagnostics", "Share a redacted report"); SettingsRow(Icons.Filled.Info, "About cmux", "Version 0.1.0") } }; item { Text("cmux · Android parity preview", color = ParityColors.secondary, fontSize = 12.sp, modifier = Modifier.fillMaxWidth().padding(vertical = 12.dp), textAlign = TextAlign.Center); Spacer(Modifier.height(70.dp)) } } }
@Composable private fun SettingsCard(title: String, content: @Composable ColumnScope.() -> Unit) { Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(15.dp)).background(ParityColors.panel)) { Text(title, color = ParityColors.secondary, fontSize = 11.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(start = 16.dp, top = 13.dp, bottom = 7.dp)); content() } }
@Composable private fun SettingsRow(icon: androidx.compose.ui.graphics.vector.ImageVector, label: String, value: String, onClick: (() -> Unit)? = null) { Row(Modifier.fillMaxWidth().then(if (onClick != null) Modifier.clickable(onClick) else Modifier).padding(horizontal = 16.dp, vertical = 13.dp), verticalAlignment = Alignment.CenterVertically) { Icon(icon, null, tint = ParityColors.accent, modifier = Modifier.size(20.dp)); Spacer(Modifier.width(12.dp)); Text(label, color = ParityColors.text, fontSize = 15.sp, modifier = Modifier.weight(1f)); Text(value, color = ParityColors.secondary, fontSize = 13.sp); if (onClick != null) { Spacer(Modifier.width(6.dp)); Icon(Icons.Filled.ArrowForward, null, tint = ParityColors.secondary, modifier = Modifier.size(17.dp)) } } }
@Composable private fun SettingsToggleRow(icon: androidx.compose.ui.graphics.vector.ImageVector, label: String, detail: String, checked: Boolean, onCheckedChange: (Boolean) -> Unit) { Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 9.dp), verticalAlignment = Alignment.CenterVertically) { Icon(icon, null, tint = ParityColors.accent, modifier = Modifier.size(20.dp)); Spacer(Modifier.width(12.dp)); Column(Modifier.weight(1f)) { Text(label, color = ParityColors.text, fontSize = 15.sp); Text(detail, color = ParityColors.secondary, fontSize = 12.sp) }; Switch(checked, onCheckedChange) } }

@Composable private fun SearchOverlay(close: () -> Unit, openWorkspace: (String) -> Unit) { var query by rememberSaveable { mutableStateOf("") }; Column(Modifier.fillMaxSize().background(ParityColors.black).padding(16.dp)) { Row(verticalAlignment = Alignment.CenterVertically) { IconButton(close) { Icon(Icons.Filled.Close, "Close search") }; OutlinedTextField(query, { query = it }, Modifier.weight(1f), singleLine = true, placeholder = { Text("Search everything") }, leadingIcon = { Icon(Icons.Filled.Search, null) }); }; Spacer(Modifier.height(16.dp)); if (query.isBlank()) { Text("RECENT", color = ParityColors.secondary, fontSize = 11.sp, fontWeight = FontWeight.Bold); listOf("feat-cmux-next", "emulator screenshot", "WireGuard").forEach { SearchResult(Icons.Filled.History, it, "Recent search") } } else { Text("RESULTS", color = ParityColors.secondary, fontSize = 11.sp, fontWeight = FontWeight.Bold); parityWorkspaces.filter { it.title.contains(query, true) || it.branch.contains(query, true) }.forEach { SearchResult(Icons.Filled.Workspaces, it.title, it.mac) { openWorkspace(it.id) } }; listOf("Terminal output", "Agent messages", "Files").filter { it.contains(query, true) }.forEach { SearchResult(Icons.Filled.Search, it, "Search result") } } }
@Composable private fun SearchResult(icon: androidx.compose.ui.graphics.vector.ImageVector, title: String, subtitle: String, onClick: (() -> Unit)? = null) { Row(Modifier.fillMaxWidth().then(if (onClick != null) Modifier.clickable(onClick) else Modifier).padding(vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) { Icon(icon, null, tint = ParityColors.secondary); Spacer(Modifier.width(12.dp)); Column { Text(title, color = ParityColors.text); Text(subtitle, color = ParityColors.secondary, fontSize = 12.sp) } } }
@Composable private fun EmptyState(icon: androidx.compose.ui.graphics.vector.ImageVector, title: String, message: String) { Column(Modifier.fillMaxWidth().padding(vertical = 80.dp), horizontalAlignment = Alignment.CenterHorizontally) { Icon(icon, null, tint = ParityColors.secondary, modifier = Modifier.size(44.dp)); Text(title, color = ParityColors.text, fontSize = 18.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(top = 12.dp)); Text(message, color = ParityColors.secondary, textAlign = TextAlign.Center, modifier = Modifier.padding(top = 6.dp)) } }
