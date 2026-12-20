package dev.cmux.android

import android.content.SharedPreferences
import android.view.KeyEvent
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner
import com.cmuxterm.mobile.ffi.terminalSizingReasonWire
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.collectLatest
import uniffi.cmux_mobile_link_ffi.TerminalSizeClaimState
import uniffi.cmux_mobile_link_ffi.terminalSizeClaimDefaultDelayMs
import uniffi.cmux_mobile_link_ffi.terminalSizeClaimUpdate

internal data class TerminalPalette(
    val background: Color = Color.Black,
    val foreground: Color = Color(0xfff5f5f7),
    val surface: Color = Color(0xff222224),
    val muted: Color = Color(0xff939396),
)

internal val LocalTerminalPalette = staticCompositionLocalOf { TerminalPalette() }

internal fun terminalPalette(theme: String?): TerminalPalette = when (theme) {
    "light" -> TerminalPalette(Color.White, Color(0xff18181a), Color(0xffe9e9ed), Color(0xff666668))
    "catppuccin-frappe" -> TerminalPalette(Color(0xff303446), Color(0xffc6d0f5), Color(0xff20222f), Color(0xffa5adce))
    "tomorrow-night-blue" -> TerminalPalette(Color(0xff002451), Color.White, Color(0xff0d1c32), Color(0xff99c2ff))
    "selenized-dark" -> TerminalPalette(Color(0xff103c48), Color(0xffcad8d9), Color(0xff112731), Color(0xffadbcbc))
    else -> TerminalPalette()
}

@Composable
internal fun TerminalRoute(start: String, tabId: String, open: (String) -> Unit) {
    val prefs = LocalPrefs.current
    val demo = LocalDemo.current
    val mac = LocalWorkspaceMac.current
    val live = LocalLive.current
    val rows by live.workspaces.collectAsState()
    val surface = LocalWorkspaceTab.current?.surface ?: tabId
    // A kept page follows its original terminal across a daemon restart, including
    // when the Mac assigns its old slot to a different shell before the next replay.
    var pinned by remember(mac, tabId, demo) { mutableStateOf<String?>(null) }
    val place = remember(rows, mac, surface, demo, pinned) {
        if (demo) null else TerminalPlace.from(rows, mac, surface, pinned)
    }
    LaunchedEffect(place?.terminal, place?.tabResource) {
        if (pinned == null) {
            pinned = place?.terminal?.takeIf { it.startsWith("term_") }
                ?: place?.tabResource?.takeIf { it.startsWith("tab_") }
        }
    }
    // iOS's demo terminal stays black even in a light app. Its explicit light
    // terminal theme is an independent choice.
    val theme = if (demo && start.startsWith("terminal-theme-")) start.removePrefix("terminal-theme-")
        else prefs.getString("terminalTheme", "system")
    val light = theme == "light"
    val font = prefs.getString("terminalFont", "monospace").orEmpty()
    val size = prefs.getInt("terminalFontSize", 12).coerceIn(9, 24) * LocalDensity.current.fontScale
    val themes by live.terminalThemes.frames.collectAsState()
    val host = if (demo) null else themes[mac] ?: themes[null]
    val fallback = terminalPalette(theme)
    val palette = host?.let {
        val background = Color(it.backgroundArgb)
        val foreground = Color(it.foregroundArgb)
        TerminalPalette(background, foreground, lerp(background, foreground, .12f), lerp(background, foreground, .62f))
    } ?: fallback
    var restart by remember { mutableIntStateOf(0) }
    var renderer by remember { mutableIntStateOf(0) }
    val scene = if (demo && restart == 0) start.substringBefore(':') else "terminal"
    val pair = rememberTerminalChatPair(place?.surface?.toString() ?: if (pinned == null) surface else "",
        demo && scene == "terminal-chat", revealTerminal = start == "terminal:$surface")
    CompositionLocalProvider(LocalTerminalPalette provides palette) {
        key(theme, font, size, demo, mac, tabId, renderer) {
            val screen = remember { TerminalDisplay(light, font, size, fallback.background.toArgb(), host) }
            LaunchedEffect(screen, host) { screen.applyHostTheme(host) }
            val controller = remember { TerminalController(screen) }
            TerminalAttachment(screen, place, controller, scene, prefs, pair.shown, restart)
            TerminalPage(
                scene, pair, place, screen, controller, open,
                retry = {
                    controller.phase = if (controller.previouslyAttached) TerminalPhase.RECONNECTING else TerminalPhase.CONNECTING
                    if (!demo) live.refresh()
                    if (screen.failed) renderer++
                    restart++
                },
            )
        }
    }
}

private class TerminalController(private val screen: TerminalDisplay) {
    var phase by mutableStateOf(TerminalPhase.CONNECTING)
    var session by mutableStateOf<TerminalSession?>(null)
    val demoInput = Channel<TerminalSend>(256)
    var notice by mutableStateOf<String?>(null)
    var omitted by mutableIntStateOf(0)
    var history by mutableIntStateOf(0)
    var hybridFallbacks = 0
    var previouslyAttached = false
    var shellEnded = false
    var lastPlace: TerminalPlace? = null
    var connectionLine by mutableStateOf("This terminal closed.")
    private val pending = DetachedTerminalKeys()
    var pendingUntil by mutableStateOf<Long?>(null)
        private set
    var fit by mutableStateOf(true)

    fun holdKeys(bytes: ByteArray) {
        val source = lastPlace ?: return
        if (!pending.append(source, bytes, System.nanoTime())) keysNotSent()
        pendingUntil = pending.expiresAtNs
    }

    fun expireKeys() {
        if (pending.expire(System.nanoTime())) keysNotSent()
        pendingUntil = pending.expiresAtNs
    }

    fun attached(next: TerminalSession) {
        val source = next.attachedPlace ?: return
        lastPlace = source
        previouslyAttached = true
        if (!pending.drain(source, System.nanoTime(), next::submit)) keysNotSent()
        pendingUntil = null
    }

    fun stop(status: TerminalPhase, line: String) {
        if (pending.discard(keepRefusing = true)) keysNotSent()
        pendingUntil = null
        connectionLine = line
        phase = status
        if (status == TerminalPhase.CLOSED) screen.checkpoint.clear()
    }

    private fun keysNotSent() {
        notice = "Keys typed while the Mac was unreachable weren’t sent."
    }

    fun send(item: TerminalSend, demo: Boolean) {
        val queued = phase == TerminalPhase.READY && if (demo) {
            demoInput.trySend(item).isSuccess
        } else session?.submit(item) == true
        if (queued) screen.script("revealForInput()") else {
            item.acknowledge?.invoke(false)
            notice = "Input wasn’t sent. Check your connection."
        }
    }
}

/** Android supplies the window flags and monotonic clock. Swift and Kotlin
 * share the deadline, warm-neighbour and cancellation rules in Rust. */
internal class TerminalViewportLease {
    private val delayNs = terminalSizeClaimDefaultDelayMs().toLong() * 1_000_000L
    private var state = TerminalSizeClaimState(
        pageShown = false, appActive = true, covered = false, obscured = false,
        neighbour = false, everShown = false, claims = true, releaseAtNs = null,
    )

    fun update(shown: Boolean, active: Boolean, covered: Boolean, obscured: Boolean, nowNs: Long) =
        terminalSizeClaimUpdate(
            state.copy(pageShown = shown, appActive = active, covered = covered,
                obscured = obscured, neighbour = !shown),
            delayNs, nowNs,
        ).also { state = it.state }
}

@Composable
private fun TerminalAttachment(
    screen: TerminalDisplay,
    place: TerminalPlace?,
    controller: TerminalController,
    scene: String,
    prefs: SharedPreferences,
    chat: Boolean,
    restart: Int,
) {
    val demo = LocalDemo.current
    val live = LocalLive.current
    val identity = LocalIdentity.current
    val status by live.status.collectAsState()
    val connected = status[LocalWorkspaceMac.current] == LiveStatus.CONNECTED
    val shellEnded = LocalWorkspaceTab.current?.shellEnded == true
    val lifecycle = checkNotNull(LocalView.current.findViewTreeLifecycleOwner()).lifecycle
    var stage by remember { mutableStateOf(lifecycle.currentState) }
    val shown = demo || stage.isAtLeast(Lifecycle.State.STARTED)
    val focused = LocalWindowInfo.current.isWindowFocused
    val tabVisible = LocalWorkspaceTabVisible.current
    val ime = WindowInsets.ime.getBottom(LocalDensity.current) > 0
    var settled by remember { mutableStateOf<TerminalGrid?>(null) }
    LaunchedEffect(screen.viewport, ime, screen.alternate) {
        val next = screen.viewport ?: return@LaunchedEffect
        if (settled != null) {
            // Shell history stays at its settled height behind the keyboard. Full-screen
            // programs receive one resize when the IME animation has finished.
            if (ime && !screen.alternate && settled?.cols == next.cols) return@LaunchedEffect
            delay(160)
        }
        settled = next
    }
    // A first attach must send the measured phone viewport even before
    // the settle effect runs. A transient sheet or tab switch keeps it
    // for one second. Backgrounding and an explicit opt-out release now.
    val resumed = stage.isAtLeast(Lifecycle.State.RESUMED)
    val wanted = terminalClaim(settled ?: screen.viewport, controller.fit, screen.alternate, resumed, focused, tabVisible, chat)
    val releaseNow = !shown || !controller.fit && !screen.alternate
    val lease = remember(screen) { TerminalViewportLease() }
    var held by remember(screen) { mutableStateOf<TerminalGrid?>(null) }
    LaunchedEffect(lease, wanted, releaseNow, resumed, focused, tabVisible, chat) {
        while (isActive) {
            val update = lease.update(tabVisible, !releaseNow, chat, !resumed || !focused, System.nanoTime())
            held = if (update.state.claims) wanted ?: held else null
            val at = update.recheckAtNs ?: break
            delay(((at - System.nanoTime() + 999_999L) / 1_000_000L).coerceAtLeast(1))
        }
    }
    val claim = if (releaseNow) null else wanted ?: held
    val currentClaim by rememberUpdatedState(claim)
    val ready = screen.viewport != null && !screen.failed
    DisposableEffect(screen) {
        controller.fit = prefs.getBoolean("fitToPhone", true)
        val preference = SharedPreferences.OnSharedPreferenceChangeListener { store, key ->
            if (key == "fitToPhone" || key == null) controller.fit = store.getBoolean("fitToPhone", true)
        }
        prefs.registerOnSharedPreferenceChangeListener(preference)
        val observer = LifecycleEventObserver { _, _ -> stage = lifecycle.currentState }
        lifecycle.addObserver(observer)
        onDispose {
            prefs.unregisterOnSharedPreferenceChangeListener(preference)
            controller.demoInput.cancel()
            lifecycle.removeObserver(observer)
            screen.dispose()
        }
    }
    LaunchedEffect(screen.failed) {
        if (screen.failed) controller.phase = TerminalPhase.RENDER_ERROR
    }
    LaunchedEffect(controller.pendingUntil) {
        val until = controller.pendingUntil ?: return@LaunchedEffect
        delay(((until - System.nanoTime() + 999_999L) / 1_000_000L).coerceAtLeast(0))
        controller.expireKeys()
    }
    LaunchedEffect(ready, shown, place?.generation, place?.surface, place?.terminal, place?.tabResource, connected, controller.history, restart, shellEnded) {
        if (!ready || !shown) return@LaunchedEffect
        if (shellEnded) {
            controller.shellEnded = true
            controller.stop(TerminalPhase.CLOSED, "Process exited")
            return@LaunchedEffect
        }
        // A successful restart is visible only once a fresh tree lists a
        // live shell. Keep the last frame until that shell actually exists.
        if (controller.shellEnded && (demo || connected && place != null)) {
            controller.shellEnded = false
            controller.lastPlace = null
            controller.previouslyAttached = false
            controller.phase = TerminalPhase.CONNECTING
        }
        // A new link or a foreground transition never takes back a view another
        // person claimed, nor restarts a terminal the Mac said has ended.
        if (controller.phase == TerminalPhase.HELD || controller.phase == TerminalPhase.CLOSED) return@LaunchedEffect
        screen.enablePrediction(!demo && prefs.getBoolean("predictiveEcho", false))
        if (demo) {
            when (scene) {
                "terminal-loading", "terminal-connecting" -> return@LaunchedEffect
                "terminal-error" -> { controller.phase = TerminalPhase.ERROR; return@LaunchedEffect }
                "terminal-refused" -> { controller.phase = TerminalPhase.REFUSED; return@LaunchedEffect }
                "terminal-offline", "terminal-disconnected" -> { controller.phase = TerminalPhase.OFFLINE; return@LaunchedEffect }
            }
            val sample = TerminalDemo()
            val grid = checkNotNull(screen.viewport)
            sample.resize(grid.cols, grid.rows)
            val fixture = if (scene == "terminal-select") "terminal-long" else scene
            screen.write(TerminalEvent.Bytes(sample.intro(fixture), grid))
            if (scene == "terminal-closed") {
                controller.phase = TerminalPhase.CLOSED
                return@LaunchedEffect
            }
            if (scene == "terminal-taken-over" || scene == "terminal-superseded") {
                val reason = if (scene == "terminal-taken-over") "disconnected-by" else "superseded"
                val event = org.json.JSONObject().put("reason", reason)
                    .put("by", org.json.JSONObject().put("device_name", "MacBook Pro"))
                val heldView = TerminalDetach.from(event, canResolve = true) as TerminalDetach.Held
                controller.stop(TerminalPhase.HELD, heldView.line)
                return@LaunchedEffect
            }
            controller.phase = TerminalPhase.READY
            launch {
                var current = grid
                snapshotFlow { settled }.collect { next ->
                    if (next == null || next == current) return@collect
                    screen.resizeDemo(next, sample.resize(next.cols, next.rows))
                    current = next
                }
            }
            launch {
                val streaming = scene == "terminal-streaming"
                var frames = 0
                while (isActive && (!streaming || frames++ < 600)) {
                    delay(if (streaming || sample.playingIntro) 16L else if (scene == "terminal-claude-stream") 120L else 900L)
                    if (!stage.isAtLeast(Lifecycle.State.STARTED)) continue
                    val bytes = sample.tick()
                    if (bytes.isNotEmpty()) screen.write(TerminalEvent.Bytes(bytes))
                }
            }
            for (item in controller.demoInput) {
                val response = sample.input(if (item.submit) item.data + 13.toByte() else item.data)
                if (response.isNotEmpty()) screen.write(TerminalEvent.Bytes(response))
                item.acknowledge?.invoke(true)
            }
            return@LaunchedEffect
        }
        val requested = controller.lastPlace ?: place
        if (!connected || requested == null) {
            if (connected) {
                // Newly created tabs can reach the UI before their first list-workspaces event.
                controller.phase = TerminalPhase.CONNECTING
                live.refresh()
                delay(8_000)
                controller.phase = TerminalPhase.ERROR
            } else controller.phase = TerminalPhase.OFFLINE
            return@LaunchedEffect
        }
        val retries = TerminalRetries()
        var retrying = controller.previouslyAttached || restart > 0
        while (isActive) {
            var attempt: TerminalSession? = null
            try {
                val hybrid = prefs.getBoolean("agentCLIHybrid", false) && controller.hybridFallbacks < 2
                // Resolve from the last confirmed identity even if the next
                // workspace event temporarily omits this terminal or renumbers it.
                val target = controller.lastPlace ?: requested
                val cursor = screen.checkpoint.forAttach(target, hybrid, controller.history)
                if (cursor == null) screen.checkpoint.clear()
                val next = TerminalSession(live, target, controller.history, identity.deviceId(), hybrid, cursor, retrying)
                attempt = next
                next.viewport.value = currentClaim
                controller.session = next
                coroutineScope {
                    val updates = launch {
                        next.phase.collectLatest {
                            if (controller.session !== next || next.detached != null) return@collectLatest
                            if (it == TerminalPhase.READY) controller.attached(next)
                            controller.phase = if (it == TerminalPhase.CONNECTING && controller.previouslyAttached)
                                TerminalPhase.RECONNECTING else it
                        }
                    }
                    try {
                        next.attach { source, event ->
                            if (controller.session !== next) return@attach
                            screen.write(event, source)
                            if (event.reset != null) withContext(Dispatchers.Main.immediate) {
                                controller.omitted = event.omitted
                            }
                        }
                    } finally {
                        updates.cancel()
                    }
                }
                break
            } catch (failure: Exception) {
                ensureActive()
                if (controller.session === attempt) controller.session = null
                attempt?.attachedPlace?.let {
                    controller.previouslyAttached = true
                    controller.lastPlace = it
                }
                when (val detach = attempt?.detached) {
                    TerminalDetach.Ended -> {
                        controller.stop(TerminalPhase.CLOSED, "This terminal closed.")
                        break
                    }
                    is TerminalDetach.Held -> {
                        controller.stop(TerminalPhase.HELD, detach.line)
                        break
                    }
                    TerminalDetach.Reattach -> Unit
                    null -> if (failure is TerminalEnded ||
                        failure is LiveError && failure.code == "terminal_not_found" && retries.missingOnMac
                    ) {
                        controller.stop(TerminalPhase.CLOSED, (failure as? TerminalEnded)?.line ?: TERMINAL_GONE)
                        break
                    }
                }
                if (failure is TerminalHybridLost) {
                    // One fresh keyframe attempt, then stay on PTY replay for this mirror.
                    screen.checkpoint.clear()
                    controller.hybridFallbacks++
                }
                if (attempt?.detached == null && failure is LiveError &&
                    failure.code in setOf("refused", "unpaired", "permission_denied")
                ) {
                    controller.stop(TerminalPhase.REFUSED, "The Mac refused this terminal.")
                    break
                }
                val wait = retries.nextDelayMs(attempt?.attachedAtNs?.let { System.nanoTime() - it })
                if (wait == null) {
                    controller.stop(TerminalPhase.ERROR, "Can’t reach this terminal.")
                    break
                }
                retrying = true
                controller.phase = TerminalPhase.RECONNECTING
                delay(wait)
            } finally {
                if (controller.session === attempt) controller.session = null
            }
        }
    }
    val session = controller.session
    val state = session?.sizing?.collectAsState()?.value
    val participant = session?.selfParticipant?.collectAsState()?.value
    LaunchedEffect(session, claim) { session?.viewport?.value = claim }
    LaunchedEffect(session, claim, state, participant, ready) {
        if (ready && session != null) {
            val info = terminalHostContext(claim, state, participant)
            screen.script("hostContext($info)")
        }
    }
}

/** Resolve the original touch against the actual layout, before the pager
 * moves the page. Only a drag inside an already focused editor moves its caret. */
private class TerminalPanRegions {
    var keys: LayoutCoordinates? = null
    var field: LayoutCoordinates? = null
    var grid: LayoutCoordinates? = null

    fun keepsDrag(origin: Offset, dx: Float, edge: Boolean, editing: Boolean, display: TerminalDisplay): Boolean {
        fun LayoutCoordinates?.hit() = this?.isAttached == true && boundsInRoot().contains(origin)
        return when {
            grid.hit() -> display.keepsHorizontalDrag(dx, edge)
            keys.hit() || editing && field.hit() -> !edge
            else -> false
        }
    }
}

@Composable
private fun TerminalPage(
    scene: String,
    pair: TerminalChatPair,
    place: TerminalPlace?,
    display: TerminalDisplay,
    controller: TerminalController,
    open: (String) -> Unit,
    retry: () -> Unit,
) {
    val palette = LocalTerminalPalette.current
    val shellRestart = LocalShellRestart.current
    val prefs = LocalPrefs.current
    val demo = LocalDemo.current
    val scope = rememberCoroutineScope()
    var artifacts by remember { mutableStateOf(scene == "terminal-files" || scene == "terminal-files-empty") }
    val browser = rememberFeedArtifactBrowser({ artifacts = true }, FeedArtifactSurface.Terminal)
    val clipboard = LocalClipboardManager.current
    val mac by LocalLive.current.macId.collectAsState()
    var find by remember { mutableStateOf(scene == "terminal-find") }
    val selecting = display.selection != TerminalSelection.NONE
    val copying = display.selection == TerminalSelection.COPY
    val panOwner = LocalWorkspacePanOwner.current
    val regions = remember(display) { TerminalPanRegions() }
    val copyFocus = remember { FocusRequester() }
    var sizing by remember { mutableStateOf(scene == "terminal-sizing") }
    var keyboard by remember { mutableIntStateOf(0) }
    var composer by remember { mutableStateOf(true) }
    var paste by remember { mutableIntStateOf(0) }
    var dock by remember { mutableStateOf(true) }
    var editing by remember { mutableStateOf(false) }
    DisposableEffect(panOwner, display, pair.shown, editing) {
        val wasEditing = editing
        if (!pair.shown) panOwner?.keepsDrag = { origin, dx, edge ->
            regions.keepsDrag(origin, dx, edge, wasEditing, display)
        }
        onDispose { panOwner?.keepsDrag = null }
    }
    var focusRequest by remember { mutableIntStateOf(0) }
    val tabVisible = LocalWorkspaceTabVisible.current
    // A pending tap belongs only to the visible terminal that received it.
    // Returning to a kept tab or closing chat must never replay navigation.
    var link by remember(display, tabVisible, pair.shown) { mutableStateOf<Pair<String, Boolean>?>(null) }
    val enabled = controller.phase == TerminalPhase.READY
    val acceptsKeys = enabled || !demo && controller.previouslyAttached &&
        controller.phase in setOf(TerminalPhase.RECONNECTING, TerminalPhase.OFFLINE, TerminalPhase.HELD, TerminalPhase.ERROR)
    fun retryOnInput() {
        if (controller.phase == TerminalPhase.HELD || controller.phase == TerminalPhase.ERROR && controller.previouslyAttached) retry()
    }
    val filesAllowed = demo || place != null && place.mac == mac
    val waitingForLink = controller.phase == TerminalPhase.OFFLINE || controller.phase == TerminalPhase.RECONNECTING ||
        controller.phase == TerminalPhase.CONNECTING && display.presented
    val delayNotice = !demo && waitingForLink && display.presented
    var showNotice by remember(delayNotice) { mutableStateOf(!delayNotice) }
    LaunchedEffect(delayNotice) {
        if (delayNotice) { delay(3_500); showNotice = true }
    }
    fun done() {
        display.script("releaseSelection()")
    }
    fun input(bytes: ByteArray) {
        if (bytes.isEmpty() || pair.shown || copying) return
        if (selecting) done()
        if (!demo && acceptsKeys && controller.phase != TerminalPhase.READY) {
            controller.holdKeys(bytes)
            retryOnInput()
            return
        }
        if (!demo && enabled) display.sent(bytes)
        controller.send(TerminalSend(bytes, false), demo)
    }
    fun select() {
        find = false
        when {
            copying -> done()
            display.alternate -> display.script("terminalSelection.all()")
            else -> display.script("terminalSelection.enter()")
        }
    }
    fun copy() {
        display.copySelection {
            if (it.isNotEmpty()) clipboard.setText(AnnotatedString(it))
            done()
        }
    }
    fun copyKey(stroke: TerminalStroke) {
        when (val key = terminalCopyKey(stroke)) {
            null -> Unit
            "esc" -> done()
            "y" -> copy()
            "all" -> display.script("terminalSelection.all()")
            else -> display.script("terminalSelection.move('$key')")
        }
    }
    fun preview(event: KeyEvent): Boolean {
        if (pair.shown || !enabled || event.keyCode == KeyEvent.KEYCODE_BACK) return false
        if (event.isMetaPressed && event.isShiftPressed && event.keyCode == KeyEvent.KEYCODE_M && !display.alternate) {
            if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) {
                find = false
                if (copying) done() else display.script("terminalSelection.enter(false)")
            }
            return true
        }
        if (!copying) return false
        if (event.action == KeyEvent.ACTION_DOWN) {
            val key = when (event.keyCode) {
                KeyEvent.KEYCODE_ESCAPE -> "esc"
                KeyEvent.KEYCODE_DPAD_LEFT -> "left"
                KeyEvent.KEYCODE_DPAD_DOWN -> "down"
                KeyEvent.KEYCODE_DPAD_UP -> "up"
                KeyEvent.KEYCODE_DPAD_RIGHT -> "right"
                else -> ""
            }
            val modified = event.isCtrlPressed || event.isMetaPressed
            val char = if (modified) event.getUnicodeChar(0) else event.unicodeChar
            copyKey(TerminalStroke(key, char.toChar().toString(), if (modified) terminalControl else 0))
        }
        return true
    }
    fun files() {
        if (!filesAllowed) {
            controller.notice = "Select this Mac before browsing its files."
            return
        }
        display.readLines { browser(it.joinToString("\n"), place?.cwd) }
    }
    SideEffect {
        display.onTap = {
            if (acceptsKeys && !pair.shown) {
                if (dock) keyboard++ else dock = true
            }
        }
        display.onLink = { destination, tapped ->
            if (tabVisible && !pair.shown && link == null) link = destination to tapped
        }
        display.onInput = ::input
        display.onOlder = {
            if (enabled && controller.omitted > 0) {
                controller.omitted = 0
                controller.history += 2_000
            }
        }
    }
    if (!pair.shown) {
        val view = LocalView.current
        val clear = controller.session?.historyClear?.collectAsState()?.value
        // Opening the drawer obscures this page. WorkspaceTabActions already
        // checks that the menu belongs to the active tab.
        val canClear = enabled && (demo || clear?.available(place) == true)
        fun clearHistory() {
            if (!canClear || pair.shown || controller.phase != TerminalPhase.READY) return
            if (demo) {
                if (selecting) done()
                controller.send(TerminalSend(byteArrayOf(12), false), demo = true)
                return
            }
            if (clear == null || controller.session?.historyClear?.value !== clear) return
            if (selecting) done()
            scope.launch {
                val cleared = withContext(Dispatchers.IO) { clear.clear() }
                if (!cleared && controller.session?.historyClear?.value === clear && !pair.shown) {
                    if (android.os.Build.VERSION.SDK_INT < 30 ||
                        !view.performHapticFeedback(android.view.HapticFeedbackConstants.REJECT)
                    ) controller.notice = "Couldn’t clear terminal history."
                }
            }
        }
        val selectionTitle = if (copying) "Exit Copy Mode" else if (display.alternate) "Select All" else "Select Text…"
        // A held action belongs to this attach. Never re-target it to a new Mac connection.
        key(clear) {
            WorkspacePageActions(
                "Files and Links" to ::files,
                "Paste" to { if (dock) paste++ else { dock = true; scope.launch { withFrameNanos { }; paste++ } }; Unit },
                "Find…" to { if (selecting) done(); dock = true; find = true },
                "Clear" to ::clearHistory,
                selectionTitle to ::select,
                disabled = when {
                    !enabled -> setOf("Files and Links", "Paste", "Find…", "Clear", selectionTitle)
                    !canClear -> setOf("Clear")
                    else -> emptySet()
                },
            )
        }
    }
    LaunchedEffect(scene, enabled, display.presented) {
        if (demo && enabled && display.presented && scene == "terminal-select") {
            display.script("terminalSelection.demo()")
        }
    }
    LaunchedEffect(copying, pair.shown) {
        if (copying && !pair.shown) copyFocus.requestFocus()
    }
    LaunchedEffect(pair.shown) {
        if (pair.shown) {
            if (selecting) done()
            find = false
            sizing = false
            paste = 0
            keyboard = 0
        }
    }
    BackHandler(selecting) { done() }
    Column(Modifier.fillMaxSize().background(palette.background).onPreviewKeyEvent { preview(it.nativeKeyEvent) }) {
        Box(Modifier.fillMaxWidth().weight(1f)) {
            AndroidView(
                factory = display::create,
                modifier = Modifier.fillMaxSize().onGloballyPositioned { regions.grid = it }
                    .alpha(if (pair.shown) 0f else 1f).testTag("terminal-grid"),
            )
            if (pair.shown) TerminalChatContent(pair, open, enabled, browser)
            if (!enabled && !pair.shown && showNotice) {
                val status = when (controller.phase) {
                    TerminalPhase.CONNECTING -> "Connecting…"
                    TerminalPhase.RECONNECTING -> "Reconnecting…"
                    TerminalPhase.HELD, TerminalPhase.CLOSED -> controller.connectionLine
                    TerminalPhase.REFUSED -> "The Mac refused this terminal."
                    TerminalPhase.ERROR -> "Can’t reach this terminal."
                    TerminalPhase.OFFLINE -> "This Mac is offline."
                    TerminalPhase.RENDER_ERROR -> "Can’t display the terminal."
                    TerminalPhase.READY -> ""
                }
                val loading = controller.phase == TerminalPhase.CONNECTING && !display.presented
                Surface(
                    Modifier.align(if (loading) Alignment.Center else Alignment.TopCenter)
                        .padding(12.dp).testTag("terminal-connection"),
                    shape = MaterialTheme.shapes.large, color = palette.surface,
                ) {
                    Row(Modifier.padding(horizontal = 16.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                        if (controller.phase in listOf(TerminalPhase.CONNECTING, TerminalPhase.RECONNECTING)) {
                            CmuxSpinner(Modifier.size(18.dp), role = "connecting")
                            Spacer(Modifier.width(8.dp))
                        }
                        Text(status, Modifier.weight(1f, fill = false), color = palette.foreground)
                        if (controller.phase == TerminalPhase.CLOSED && controller.shellEnded) {
                            if (shellRestart != null) {
                                TextButton(onClick = shellRestart.restart, enabled = !shellRestart.busy,
                                    modifier = Modifier.testTag("terminal.restartShell")) {
                                    Text(WorkspaceTabOp.Restart.title)
                                }
                            }
                        } else if (controller.phase == TerminalPhase.CONNECTING || controller.phase == TerminalPhase.CLOSED) {
                            TextButton(onClick = { open("workspaces") }) { Text(if (controller.phase == TerminalPhase.CLOSED) "Back" else stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) }
                        } else TextButton(onClick = retry) { Text(stringResource(R.string.ios_design_recovery_retry)) }
                    }
                }
            }
            if (selecting && !pair.shown) {
                // Overlay the grid so opening the menu never resizes the PTY.
                Surface(
                    Modifier.align(if (copying) Alignment.BottomCenter else Alignment.TopCenter)
                        .padding(8.dp).testTag(if (copying) "terminal.copyMode" else "terminal-selection")
                        .focusRequester(copyFocus).focusable(copying),
                    shape = CircleShape, color = palette.surface.copy(alpha = .96f),
                    contentColor = palette.foreground, shadowElevation = 5.dp,
                ) {
                    Row(Modifier.padding(horizontal = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                        if (copying) {
                            Text("Copy Mode", Modifier.padding(horizontal = 10.dp), style = MaterialTheme.typography.titleSmall)
                            Button(onClick = ::copy) { Text("Copy") }
                            TextButton(onClick = ::done) { Text("Done", color = palette.foreground) }
                        } else {
                            TextButton(onClick = ::copy) { Text("Copy", color = palette.foreground) }
                            VerticalDivider(Modifier.height(18.dp), color = palette.muted.copy(alpha = .4f))
                            TextButton(onClick = { display.script("terminalSelection.all()") }) {
                                Text("Select All", color = palette.foreground)
                            }
                        }
                    }
                }
            }
            if (display.away && !pair.shown && !selecting && prefs.getBoolean("terminalJumpToBottom", true)) {
                FilledTonalButton(
                    onClick = { display.script("moveBottom()") },
                    modifier = Modifier.align(Alignment.BottomCenter).padding(8.dp),
                ) { Icon(Icons.Default.KeyboardArrowDown, null); Text("Jump to bottom") }
            }
            if (!pair.shown) controller.notice?.let { line ->
                Surface(
                    modifier = Modifier.align(if (enabled) Alignment.TopCenter else Alignment.BottomCenter)
                        .padding(12.dp).testTag("terminal-notice"),
                    shape = MaterialTheme.shapes.large, color = palette.surface,
                ) {
                    Row(Modifier.padding(start = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text(line, color = palette.foreground, modifier = Modifier.weight(1f, fill = false))
                        IconButton({ controller.notice = null }) { Icon(Icons.Default.Close, "Dismiss", tint = palette.muted) }
                    }
                }
            }
        }
        if (!pair.shown && dock) TerminalKeys(
            modifier = Modifier.onGloballyPositioned { regions.keys = it },
            onBytes = ::input, onFind = { if (selecting) done(); find = !find }, onSelect = ::select,
            onChat = if (pair.available) pair::swap else null, onFiles = ::files, onSizing = { sizing = true },
            showCustomize = scene == "terminal-keybar", enabled = acceptsKeys, keyboardRequest = keyboard,
            onStroke = { if (copying) copyKey(it) else display.script(it.asScript()) },
            onPaste = { if (!copying) display.script(terminalPasteScript(it)) },
            onComposer = {
                if (selecting) done()
                find = false
                if (composer && editing) {
                    composer = false
                    keyboard++
                } else {
                    composer = true
                    focusRequest++
                }
            },
            pasteRequest = paste,
            onFocusComposer = if (composer && !display.alternate && !find) ({ focusRequest++; Unit }) else null,
            onHideToolbar = { dock = false; keyboard = 0; paste = 0; find = false },
            onZoom = { display.script("zoomBy(" + it.coerceIn(-2, 2) + ")") },
        )
        if (find && dock && !pair.shown) TerminalFindRow(display, if (scene == "terminal-find") "demo" else "") { find = false }
        TerminalComposer(
            enabled, filesAllowed, ::files,
            visible = composer && dock && !pair.shown && !find,
            alternate = display.alternate,
            focusRequest = focusRequest,
            initialDraft = if (demo && scene == "terminal-select") "ls -la" else "",
            onFocus = { editing = it; if (it && selecting) done() },
            onTyping = ::retryOnInput,
            fieldModifier = Modifier.onGloballyPositioned { regions.field = it },
            notice = { controller.notice = it },
            send = { item ->
                if (selecting) done()
                controller.send(item.copy(acknowledge = { accepted ->
                    scope.launch { item.acknowledge?.invoke(accepted) }
                }), demo)
            },
        )
    }
    if (artifacts && filesAllowed) {
        TerminalFiles(
            empty = scene == "terminal-files-empty",
            browser = browser,
            close = { browser.clear(); artifacts = false },
        )
    }
    if (tabVisible && !pair.shown) link?.let { (destination, tapped) ->
        TerminalLinkMenu(
            link = destination,
            tapped = tapped,
            cwd = if (demo) "/Users/demo/cmux-next" else place?.cwd,
            dismiss = { link = null; if (!tapped) done() },
            notice = { controller.notice = it },
        )
    }
    if (sizing) {
        val state = controller.session?.sizing?.collectAsState()?.value
        AlertDialog(
            onDismissRequest = { sizing = false },
            title = { Text("Terminal Size") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    if (state != null) {
                        Text("Mac grid  " + state.cols + " × " + state.rows + " · " + terminalSizingReasonWire(state.reason))
                        for (row in state.participants) {
                            val view = row.participant
                            Text((view.deviceName ?: view.displayName ?: view.id) +
                                (view.viewport?.let { " · " + it.cols + " × " + it.rows } ?: ""))
                        }
                    }
                    display.viewport?.let { Text("Phone grid  " + it.cols + " × " + it.rows) }
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("Fit to Phone", Modifier.weight(1f))
                        Switch(controller.fit, {
                            controller.fit = it
                            prefs.edit().putBoolean("fitToPhone", it).apply()
                        })
                    }
                    TextButton(onClick = { open("settings-sizing") }) { Text("Terminal Size When Shared") }
                }
            },
            confirmButton = { TextButton(onClick = { sizing = false }) { Text("Done") } },
        )
    }
}

/** Keep the terminal, cursor position and unsent draft mounted under either sheet height. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun TerminalFiles(
    empty: Boolean,
    browser: FeedArtifactBrowserState,
    close: () -> Unit,
) {
    val state = rememberModalBottomSheetState(skipPartiallyExpanded = false)
    val scope = rememberCoroutineScope()
    ModalBottomSheet(
        onDismissRequest = close,
        sheetState = state,
        dragHandle = {
            val expanded = state.currentValue == SheetValue.Expanded
            IconButton(
                onClick = {
                    scope.launch {
                        if (expanded && state.hasPartiallyExpandedState) state.partialExpand() else state.expand()
                    }
                },
                modifier = Modifier.testTag("terminal-files-handle"),
            ) {
                Icon(
                    if (expanded) Icons.Default.ExpandMore else Icons.Default.ExpandLess,
                    if (expanded) "Collapse Files and Links" else "Expand Files and Links",
                )
            }
        },
    ) {
        FeedArtifacts(
            if (empty) "feed-artifacts-empty" else "feed-artifacts",
            close,
            FeedArtifactSurface.Terminal,
            references = browser.references,
        )
    }
}
