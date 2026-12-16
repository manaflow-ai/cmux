package dev.cmux.android

import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.BrowserFrame
import uniffi.cmux_mobile_link_ffi.BrowserObserver
import uniffi.cmux_mobile_link_ffi.BrowserStream

internal val LocalOpenStreamTab = staticCompositionLocalOf<(suspend (String, Boolean) -> String?)?> { null }

@Composable
fun StreamRoute(start: String, tabId: String, open: (String) -> Unit) {
    when {
        start.startsWith("screen") -> {
            val macId = LocalWorkspaceMac.current
            val host = if (macId != null) workspaceSource().macs.firstOrNull { it.id == macId }?.name else null
            DesktopViewer(start, open, host)
        }
        else -> key(tabId, start) { VideoViewer(start, tabId) }
    }
}

/** The Rust viewer reassembles media and handles keyframe recovery and reliable input.
 * Deliver callbacks without blocking its worker or holding a Compose view after disposal.
 */
internal class StreamReceiver : BrowserObserver {
    @Volatile var closedCode: String? = null
        private set
    val messages = Channel<String>(128)
    private val packets = Channel<ByteArray>(8)
    val video = packets.receiveAsFlow()
    @Volatile var requestFrame: (() -> Unit)? = null
    private var needKeyframe = true
    @Volatile private var shown: Boolean? = null

    @Synchronized
    fun visibility(source: BrowserStream, visible: Boolean) {
        if (shown == visible) return
        shown = visible
        if (!visible) needKeyframe = true
        source.setVisible(visible)
        source.sendMessage(StreamWire.message("visibility").put("visible", visible).toString())
        if (visible) source.requestKeyframe()
    }

    fun keyframe() {
        if (shown != false) requestFrame?.invoke()
    }

    @Synchronized
    override fun onFrame(frame: BrowserFrame) {
        if (shown == false || frame.stream.toInt() != 0 || (needKeyframe && !frame.keyframe)) return
        needKeyframe = !packets.trySend(frame.accessUnit).isSuccess
        if (needKeyframe) keyframe()
    }

    override fun onMessage(json: String) {
        if (!messages.trySend(json).isSuccess) messages.close()
    }

    override fun onClosed(code: String, reason: String) {
        closedCode = code
        messages.close()
    }

    fun dispose() {
        requestFrame = null
        packets.cancel()
        messages.cancel()
    }
}

@Composable
private fun VideoViewer(start: String, tabId: String) {
    val demo = LocalDemo.current
    val simulator = start.startsWith("simulator")
    val activeTab = LocalWorkspaceTab.current
    val initial = activeTab?.url
    val visible by rememberUpdatedState(LocalWorkspaceTabVisible.current)
    val openNext by rememberUpdatedState(LocalOpenStreamTab.current)
    var canBack by remember { mutableStateOf(false) }
    var canForward by remember { mutableStateOf(false) }
    var loadingPage by remember { mutableStateOf(false) }
    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    var background by remember { mutableStateOf(Color.Black) }
    val live = LocalLive.current
    val activeMac by live.macId.collectAsState()
    val macId = LocalWorkspaceMac.current ?: activeMac
    val density = LocalDensity.current.density
    var generation by remember { mutableIntStateOf(0) }
    var viewport by remember { mutableStateOf(StreamRect(0, 0)) }
    var picture by remember { mutableStateOf<StreamRect?>(null) }
    var applied by remember { mutableStateOf(false) }
    var stream by remember { mutableStateOf<BrowserStream?>(null) }
    var problem by remember { mutableStateOf<String?>(null) }
    var url by remember { mutableStateOf("") }
    var address by remember { mutableStateOf(false) }
    var prompt by remember(generation, macId) { mutableStateOf<JSONObject?>(null) }
    var password by remember { mutableStateOf(false) }
    var find by remember { mutableStateOf(false) }
    var query by remember { mutableStateOf("") }
    var results by remember { mutableStateOf("") }
    var keyboard by remember { mutableStateOf(false) }
    val receiver = remember(macId, generation) { StreamReceiver() }
    val tab = StreamWire.surface(activeTab?.surface ?: tabId)
    val ready = viewport.width > 0 && viewport.height > 0
    val available = if (simulator) "Simulators aren’t available from this Mac." else "The browser on your Mac isn’t available."
    fun message(body: JSONObject) {
        try { stream?.sendMessage(body.toString()) } catch (_: Exception) { problem = available }
    }
    fun input(body: JSONObject, reliable: Boolean = true) {
        try { stream?.sendInput(body.toString(), reliable) } catch (_: Exception) { problem = available }
    }
    LaunchedEffect(receiver, ready, demo) {
        if (!ready) return@LaunchedEffect
        picture = null
        applied = false
        problem = null
        if (demo) {
            // The simulator needs a running Mac. Do not show a fabricated frame in its absence.
            if (!start.endsWith("-loading")) problem = available
            return@LaunchedEffect
        }
        var connection: BrowserStream? = null
        try {
            val link = live.link(macId)
            val args = JSONObject().put("tab", tab).apply {
                if (!simulator && !initial.isNullOrBlank()) put("url", initial)
            }.toString()
            val source = if (simulator) link.openSurface(args, receiver) else link.openBrowser(args, receiver)
            connection = source
            receiver.requestFrame = { runCatching { source.requestKeyframe() } }
            val welcomed = withTimeoutOrNull(15_000) {
                while (true) {
                    val event = receiver.messages.receiveCatching().getOrNull() ?: return@withTimeoutOrNull false
                    when (JSONObject(event).optString("t")) {
                        "welcome" -> break
                        "refused", "ended" -> return@withTimeoutOrNull false
                    }
                }
                true
            }
            if (welcomed != true) {
                problem = available
                return@LaunchedEffect
            }
            stream = source
            source.sendMessage(StreamWire.open(tab, viewport.screen(density)).toString())
            receiver.visibility(source, StreamWire.visible(visible,
                lifecycle.currentState.isAtLeast(androidx.lifecycle.Lifecycle.State.STARTED)))
            for (event in receiver.messages) {
                val json = JSONObject(event)
                if (StreamWire.closesPage(json)) break
                when (json.optString("t")) {
                    "rb.screen_applied" -> applied = true
                    "rb.page" -> {
                        url = json.optString("url")
                        canBack = json.optBoolean("can_go_back")
                        canForward = json.optBoolean("can_go_forward")
                        loadingPage = json.optBoolean("loading")
                        browserBackground(json.optString("background"))?.let { background = it }
                    }
                    "rb.text_input" -> {
                        val type = json.optString("input_type", "none")
                        keyboard = type != "none"
                        password = type == "password"
                    }
                    "rb.menu.show", "rb.dialog.show", "rb.menu.cancel", "rb.dialog.cancel" ->
                        prompt = StreamWire.prompt(prompt, json)
                    "rb.find.result" -> StreamWire.findResult(json, find, query)?.let { results = it }
                    "rb.open_tab" -> launch {
                        val request = (json.opt("request") as? Number)?.toLong() ?: return@launch
                        val target = StreamWire.newTabUrl(json)
                        val result = if (!simulator && target != null) {
                            try {
                                openNext?.invoke(target, json.optString("disposition") == "background_tab")
                            } catch (e: CancellationException) {
                                throw e
                            } catch (_: Exception) { null }
                        } else null
                        if (stream === source) message(StreamWire.message("open_tab.result")
                            .put("request", request)
                            .put("refused", if (result == null) "refused" else JSONObject.NULL)
                            .put("tab", result?.let(StreamWire::surface) ?: JSONObject.NULL))
                    }
                    "rb.navigate.refused" -> problem = "This address can’t be opened."
                    "host.heard" -> if (!json.optBoolean("live")) {
                        problem = "The Mac stopped responding."
                    } else {
                        problem = null
                        receiver.keyframe()
                    }
                }
            }
            problem = available
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            problem = available
        } finally {
            if (stream === connection) {
                stream = null
                prompt = null
                keyboard = false
                password = false
                find = false
                query = ""
                results = ""
                address = false
                applied = false
            }
            receiver.dispose()
            connection?.let { current ->
                runCatching { current.setVisible(false) }
                runCatching { current.disconnect() }
                current.close()
            }
        }
    }
    DisposableEffect(lifecycle, stream, visible) {
        val current = stream
        val observer = androidx.lifecycle.LifecycleEventObserver { _, event ->
            if (current != null && (event == androidx.lifecycle.Lifecycle.Event.ON_START ||
                event == androidx.lifecycle.Lifecycle.Event.ON_STOP)) {
                val shown = StreamWire.visible(visible, event == androidx.lifecycle.Lifecycle.Event.ON_START)
                runCatching { receiver.visibility(current, shown) }
                if (!shown) keyboard = false
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    var sequence by remember(receiver) { mutableIntStateOf(0) }
    LaunchedEffect(viewport, density, stream) {
        if (ready && stream != null) message(StreamWire.message("screen")
            .put("seq", ++sequence).put("screen", viewport.screen(density)))
    }

    Column(Modifier.fillMaxSize().background(Color.Black), horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.fillMaxWidth().weight(1f).background(background).onSizeChanged { viewport = StreamRect(it.width, it.height) },
            contentAlignment = Alignment.Center) {
            if (stream != null) {
                key(receiver) {
                    val frame = if (simulator) Modifier.fillMaxSize() else Modifier.browserPageFrame(picture)
                    StreamVideo(receiver.video, frame, { width, height ->
                        picture = StreamRect(width, height)
                    }, onError = { problem = "This phone couldn’t decode the video." },
                        onDrop = receiver::keyframe,
                        onDecode = { us -> runCatching { stream?.noteDecode(us.coerceAtLeast(0).toUInt()) } })
                }
            }
            val current = picture
            if (current != null && problem == null && stream != null) {
                Box(Modifier.fillMaxSize().semantics {
                    contentDescription = if (simulator) "Simulator screen" else "Mac browser"
                }.pointerInput(current, viewport, density, receiver) {
                    awaitEachGesture {
                        val down = awaitFirstDown()
                        val initial = down.position
                        fun touch(kind: String, x: Float, y: Float) {
                            val (fx, fy) = viewport.fraction(x, y, current)
                            input(StreamWire.pointer(kind, fx, fy), kind != "move")
                        }
                        if (simulator) touch("down", initial.x, initial.y)
                        var position = initial
                        var scrolling = false
                        var zooming = false
                        var finish = false
                        var longPress = false
                        try {
                            do {
                                val event = awaitPointerEvent()
                                val point = event.changes.firstOrNull { it.id == down.id } ?: break
                                val delta = point.position - position
                                position = point.position
                                if (point.isConsumed) break
                                if (!point.pressed) {
                                    finish = true
                                    longPress = point.uptimeMillis - down.uptimeMillis >= viewConfiguration.longPressTimeoutMillis
                                    break
                                }
                                val x = position.x / density
                                val y = position.y / density
                                when {
                                    simulator -> touch("move", position.x, position.y)
                                    event.changes.size > 1 -> {
                                        input(StreamWire.pinch(if (zooming) "changed" else "began",
                                            event.calculateZoom(), x, y), !zooming)
                                        zooming = true
                                    }
                                    !zooming && (scrolling || (position - initial).getDistance() > viewConfiguration.touchSlop) -> {
                                        input(StreamWire.wheel(x, y, delta.x / density, delta.y / density,
                                            if (scrolling) "changed" else "began"), !scrolling)
                                        scrolling = true
                                    }
                                }
                                point.consume()
                            } while (true)
                        } finally {
                            val x = position.x / density
                            val y = position.y / density
                            if (simulator) touch("up", position.x, position.y)
                            if (zooming) input(StreamWire.pinch("ended", 1f, x, y))
                            if (scrolling) input(StreamWire.wheel(x, y, 0f, 0f, "ended"))
                        }
                        if (finish && !simulator && !scrolling && !zooming) {
                            fun click(kind: String): JSONObject {
                                val packet = StreamWire.pointer(kind, initial.x / density, initial.y / density)
                                if (longPress) packet.put("button", 2).put("buttons", if (kind == "down") 2 else 0)
                                return packet
                            }
                            input(click("down"))
                            input(click("up"))
                        }
                    }
                })
            } else {
                Column(Modifier.padding(16.dp).background(Color(0xFF1C1C1E), RoundedCornerShape(18.dp))
                    .padding(14.dp, 10.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(problem ?: when {
                        applied -> "Waiting for the first frame…"
                        simulator -> "Opening the simulator on your Mac…"
                        else -> "Opening the browser on your Mac…"
                    },
                        color = Color.LightGray, fontSize = 14.sp)
                    if (problem != null) TextButton(onClick = { generation++ }) { Text(stringResource(R.string.ios_design_recovery_retry)) }
                }
            }
        }
        if (find && !simulator && stream != null) {
            fun search(forward: Boolean, next: Boolean) {
                message(StreamWire.message("find").put("query", query).put("forward", forward)
                    .put("match_case", false).put("next", next))
            }
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                TextField(query, {
                    query = it
                    results = ""
                    if (it.isEmpty()) message(StreamWire.message("find.stop").put("keep_selection", false))
                    else search(true, false)
                }, Modifier.weight(1f),
                    singleLine = true, supportingText = { Text(results) })
                IconButton({ search(false, true) }) { Icon(Icons.Default.ArrowUpward, "Previous", tint = Color.White) }
                IconButton({ search(true, true) }) { Icon(Icons.Default.ArrowDownward, "Next", tint = Color.White) }
                IconButton({
                    message(StreamWire.message("find.stop").put("keep_selection", true))
                    find = false
                    query = ""
                    results = ""
                }) { Icon(Icons.Default.Close, "Close find", tint = Color.White) }
            }
        }
        val showKeyboard = if (simulator) keyboard && stream != null
            else browserKeyboardShown(tabId, activeTab?.id, keyboard, stream != null)
        if (showKeyboard && visible) {
            if (!simulator) StreamKeyBar({ key ->
                input(StreamWire.key(key, true))
                input(StreamWire.key(key, false))
            }, { input(StreamWire.text(it)) })
            StreamKeyboard(onText = { input(StreamWire.text(it)) }, onKey = { name ->
                input(StreamWire.key(name, true))
                input(StreamWire.key(name, false))
            }, dismiss = { keyboard = false }, password = password)
        }
        Row(Modifier.padding(6.dp), horizontalArrangement = Arrangement.spacedBy(12.dp),
            verticalAlignment = Alignment.CenterVertically) {
            if (simulator) {
                IconButton({ input(StreamWire.button("home")) }, Modifier.background(Color(0xFF212121), CircleShape),
                    enabled = stream != null) { Icon(Icons.Default.RadioButtonUnchecked, "Home", tint = Color.White) }
                IconButton({ input(StreamWire.button("lock")) }, Modifier.background(Color(0xFF212121), CircleShape),
                    enabled = stream != null) { Icon(Icons.Default.Lock, "Lock", tint = Color.White) }
            } else {
                listOf("back" to Icons.Default.ArrowBack, "forward" to Icons.Default.ArrowForward,
                    if (loadingPage) "stop" to Icons.Default.Close else "reload" to Icons.Default.Refresh
                ).forEach { (action, icon) ->
                    val enabled = stream != null && when (action) {
                        "back" -> canBack
                        "forward" -> canForward
                        else -> true
                    }
                    IconButton({ message(StreamWire.message("history").put("op", action)) },
                        enabled = enabled) { Icon(icon, action, tint = if (enabled) Color.White else Color.Gray) }
                }
                IconButton({ find = true }, enabled = stream != null) {
                    Icon(Icons.Default.Search, "Find in page", tint = Color.White)
                }
                TextButton({ address = true }, Modifier.weight(1f), enabled = stream != null) {
                    Text(url.ifBlank { "Address" }, maxLines = 1, color = Color.White)
                }
            }
            IconButton({ keyboard = !keyboard }, Modifier.background(Color(0xFF212121), CircleShape),
                enabled = stream != null) { Icon(Icons.Default.Keyboard, stringResource(R.string.ios_voice_chieflive_button_keyboard), tint = Color.White) }
        }
    }
    if (visible) prompt?.let { event ->
        StreamDialog(event) { reply ->
            message(reply)
            prompt = null
        }
    }
    if (address) {
        var draft by remember { mutableStateOf(url) }
        AlertDialog(onDismissRequest = { address = false },
            title = { Text("Open on Mac") },
            text = { OutlinedTextField(draft, { draft = it }, singleLine = true) },
            confirmButton = {
                TextButton({
                    message(StreamWire.message("navigate").put("url", draft.trim()))
                    address = false
                }, enabled = draft.isNotBlank()) { Text("Go") }
            },
            dismissButton = { TextButton({ address = false }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } })
    }
}
