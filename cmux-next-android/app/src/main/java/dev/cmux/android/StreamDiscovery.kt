package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.CancellationException
import org.json.JSONObject

/** Workspace and device-hub identifiers differ. Only connect when the name is unambiguous. */
internal fun namedStreamHost(name: String?, macs: List<StreamHubMac>): StreamHubMac? {
    fun normalize(value: String) = value.replace('’', '\'').trim().lowercase()
    val target = normalize(name.orEmpty()).takeIf { it.isNotEmpty() } ?: return null
    return macs.singleOrNull { target == normalize(it.name) }?.takeIf {
        it.online && it.shared && it.access != "none"
    }
}

@Composable
internal fun DesktopDiscovery(
    start: String,
    connectTo: String?,
    quality: String,
    qualities: List<Pair<String, String>>,
    select: (String) -> Unit,
    close: () -> Unit,
) {
    val identity = LocalIdentity.current
    val demo = LocalDemo.current
    val scope = rememberCoroutineScope()
    val session = remember(identity, demo) { if (demo) null else StreamHubSession(identity, scope) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var host by remember(session) { mutableStateOf<StreamHubMac?>(null) }
    var autoSelected by remember(session) { mutableStateOf(false) }
    var requestViewOnly by remember(session) { mutableStateOf(false) }
    var error by remember(session) { mutableStateOf<String?>(null) }
    val prefs = LocalPrefs.current
    var viewOnly by remember { mutableStateOf(prefs.getBoolean("screen.viewOnly", false)) }

    DisposableEffect(session, lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_START) session?.refresh()
        }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            session?.close()
        }
    }
    val macs = if (session != null) session.macs.collectAsState().value else if (start == "screen-sharing-list")
        listOf(StreamHubMac("demo", "Demo desktop", true, true, "full"),
            StreamHubMac("offline", "MacBook Air", false, true, "ask"))
        else emptyList()
    val status = if (session != null) session.status.collectAsState().value else "ready"
    val ticket = if (session != null) session.ticket.collectAsState().value else null
    val failure = if (session != null) session.error.collectAsState().value else null

    fun connect(mac: StreamHubMac, readOnly: Boolean) {
        error = when {
            !mac.online -> "${mac.name} is offline. Open cmux on the Mac and make sure it’s online."
            !mac.shared -> "Turn on Share This Mac in Settings › Devices on ${mac.name}."
            mac.access == "none" -> "Change this phone’s access in Settings › Devices on ${mac.name}."
            !readOnly && mac.access == "view" -> "${mac.name} allows View Only. Long press the Mac to connect View Only."
            else -> null
        }
        if (error != null) return
        requestViewOnly = readOnly
        host = mac
        session?.request(mac, readOnly)
    }
    fun stop() {
        session?.cancel()
        host = null
    }
    BackHandler { if (host != null) stop() else close() }
    LaunchedEffect(connectTo, status, macs) {
        if (!autoSelected && status == "ready" && session != null && host == null) {
            namedStreamHost(connectTo, macs)?.let { mac ->
                autoSelected = true
                connect(mac, viewOnly)
            }
        }
    }
    val selected = host
    val picker = LocalDesktopPickerVisible.current
    DisposableEffect(picker, selected == null) {
        picker?.value = selected == null
        onDispose { picker?.value = false }
    }
    if (selected != null && session == null) {
        DesktopViewer("screen-sharing", { stop() }, initialViewOnly = requestViewOnly)
        return
    }
    if (selected != null && session != null && status != "failed") {
        if (ticket != null) key(ticket) {
            StreamConnection(session.hub, ticket, selected.name, requestViewOnly, quality, qualities, select,
                connected = { session.connected(ticket) },
                failed = { code ->
                    val retry = code in setOf("network", "signal_closed", "connection_closed", "timeout")
                    if (!retry || !session.reattach(ticket)) {
                        stop()
                        error = when (code) {
                            "ended" -> "Sharing ended."
                            "unsupported_transport" -> "This Mac requires a screen transport unavailable on this phone."
                            "rtc_failed", "rtc_video" -> "This phone couldn’t start the screen viewer."
                            else -> "The screen connection ended. Check the Mac and try again."
                        }
                    }
                }, close = ::stop)
        } else StreamPending(selected.name, status, ::stop)
        return
    }
    val unavailable = if (selected != null && status == "failed") failure else error
    if (unavailable != null) {
        fun dismiss() {
            if (selected != null) stop()
            error = null
        }
        AlertDialog(onDismissRequest = ::dismiss,
            title = { Text(selected?.name ?: "Screen Sharing") },
            text = { Text(unavailable) },
            confirmButton = { TextButton(::dismiss) { Text("Close") } },
            dismissButton = {
                TextButton({
                    dismiss()
                    session?.refresh()
                }) { Text("Check Again") }
            })
    }

    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 16.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            IconButton(close) { Icon(Icons.Default.ArrowBack, "Back") }
            Text("Screen Sharing", Modifier.weight(1f), fontWeight = FontWeight.SemiBold)
            IconButton({ session?.refresh() }, enabled = status != "loading") {
                Icon(Icons.Default.Refresh, "Check again")
            }
        }
        Text("Your Macs", Modifier.padding(vertical = 12.dp), fontWeight = FontWeight.SemiBold)
        when {
            status == "failed" && selected == null -> ListItem(
                headlineContent = { Text("Your Macs can’t be reached") },
                supportingContent = { Text(failure ?: "Check your connection and try again.") },
                leadingContent = { Icon(Icons.Default.Warning, null) },
                trailingContent = { TextButton({ session?.refresh() }) { Text("Try Again") } })
            status == "loading" && macs.isEmpty() -> ListItem(
                headlineContent = { Text("Finding your Macs…") },
                leadingContent = { CmuxSpinner(role = "connecting") })
            macs.isEmpty() -> ListItem(headlineContent = { Text("No Macs") },
                supportingContent = { Text("Sign in to cmux on your Mac with this account, then turn on Share This Mac in Settings › Devices.") })
        }
        macs.forEach { mac ->
            key(mac.id) { StreamHostRow(mac, viewOnly) { connect(mac, it) } }
        }
        Text("Change this phone’s access on your Mac in Settings › Devices.",
            style = MaterialTheme.typography.bodySmall, modifier = Modifier.padding(vertical = 8.dp))
        Text("Viewer", Modifier.padding(vertical = 12.dp), fontWeight = FontWeight.SemiBold)
        StreamChoice(Icons.Default.PanTool, "Connect with", if (viewOnly) "view" else "full",
            listOf("full" to "Full Control", "view" to "View Only")) {
            viewOnly = it == "view"
            prefs.edit().putBoolean("screen.viewOnly", viewOnly).apply()
        }
        var indirect by remember { mutableStateOf(prefs.getBoolean("screen.indirect", false)) }
        StreamChoice(Icons.Default.TouchApp, "Touch", if (indirect) "trackpad" else "direct",
            listOf("direct" to "Direct Touch", "trackpad" to "Trackpad")) {
            indirect = it == "trackpad"
            prefs.edit().putBoolean("screen.indirect", indirect).apply()
        }
        StreamChoice(Icons.Default.Tv, "Quality", quality, qualities, select)
        StreamToggle(Icons.Default.TouchApp, "Show Trackpad", "screen.trackpad")
        StreamToggle(Icons.Default.FitScreen, "Fit to Display", "screen.fit")
        StreamToggle(Icons.Default.BarChart, "Show Stats", "screen.stats")
        Text("Direct Touch clicks where you touch. Trackpad moves a pointer. Drag the trackpad’s notch down to hide it.",
            style = MaterialTheme.typography.bodySmall, modifier = Modifier.padding(vertical = 12.dp))
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun StreamHostRow(mac: StreamHubMac, viewOnly: Boolean, connect: (Boolean) -> Unit) {
    var show by remember { mutableStateOf(false) }
    val available = mac.online && mac.shared && mac.access != "none"
    val status = when {
        !mac.online -> "Offline"
        !mac.shared -> "Not shared"
        mac.access == "none" -> "Blocked for this phone"
        mac.access == "view" -> "Sharing · View Only"
        mac.access == "full" -> "Sharing · Full Control"
        else -> "Sharing · Asks first"
    }
    Box {
        ListItem(headlineContent = { Text(mac.name) }, supportingContent = { Text(status) },
            leadingContent = { Icon(Icons.Default.DesktopMac, null) },
            trailingContent = { if (available) Icon(Icons.Default.ChevronRight, null) },
            modifier = Modifier.combinedClickable(onClick = { connect(viewOnly) }, onLongClick = { show = available }))
        DropdownMenu(show, { show = false }) {
            DropdownMenuItem(text = { Text("Connect with Full Control") }, onClick = { show = false; connect(false) })
            DropdownMenuItem(text = { Text("Connect View Only") }, onClick = { show = false; connect(true) })
        }
    }
}

@Composable
private fun StreamChoice(
    icon: ImageVector, title: String, selected: String,
    options: List<Pair<String, String>>, apply: (String) -> Unit,
) {
    var show by remember { mutableStateOf(false) }
    Box {
        ListItem(headlineContent = { Text(title) }, leadingContent = { Icon(icon, null) },
            trailingContent = { Text(options.firstOrNull { it.first == selected }?.second.orEmpty()) },
            modifier = Modifier.clickable { show = true })
        DropdownMenu(show, { show = false }) {
            options.forEach { (id, label) ->
                DropdownMenuItem(text = { Text(if (id == selected) "✓ $label" else label) },
                    onClick = { show = false; apply(id) })
            }
        }
    }
}

@Composable
private fun StreamToggle(icon: ImageVector, label: String, key: String) {
    val prefs = LocalPrefs.current
    var checked by remember { mutableStateOf(prefs.getBoolean(key, true)) }
    ListItem(headlineContent = { Text(label) }, leadingContent = { Icon(icon, null) },
        trailingContent = { Switch(checked, {
            checked = it
            prefs.edit().putBoolean(key, it).apply()
        }) })
}

@Composable
private fun StreamPending(name: String, phase: String, close: () -> Unit) {
    Column(Modifier.fillMaxSize().padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center) {
        CmuxSpinner(role = "connecting")
        Spacer(Modifier.height(12.dp))
        Text(when (phase) {
            "waiting" -> "Waiting for $name"
            "reconnecting" -> "Reconnecting to $name…"
            else -> "Connecting to $name…"
        }, style = MaterialTheme.typography.titleMedium)
        if (phase == "waiting") Text("Allow this phone on the Mac to start sharing.")
        TextButton(close) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) }
    }
}

@Composable
private fun StreamConnection(
    hub: StreamHubIdentity, ticket: JSONObject, name: String, requestViewOnly: Boolean,
    quality: String, qualities: List<Pair<String, String>>, select: (String) -> Unit,
    connected: () -> Unit, failed: (String) -> Unit, close: () -> Unit,
) {
    val context = LocalContext.current
    val view = androidx.compose.ui.platform.LocalView.current
    val rtc = remember(hub, ticket) {
        try {
            StreamRtc(context.applicationContext, hub, ticket)
        } catch (_: Exception) { null } catch (_: LinkageError) { null }
    }
    if (rtc == null) {
        LaunchedEffect(ticket) { failed("rtc_failed") }
        return
    }
    val viewOnly = requestViewOnly || ticket.optString("scope") != "full"
    val input = remember(rtc, viewOnly) { StreamInput(viewOnly, rtc::sendImageChunk) { rtc.send(it) } }
    val track by rtc.video.collectAsState()
    val ready by rtc.ready.collectAsState()
    DisposableEffect(rtc) {
        onDispose {
            input.close()
            rtc.close()
        }
    }
    LaunchedEffect(rtc) {
        try {
            rtc.run()
            failed("ended")
        } catch (e: CancellationException) {
            throw e
        } catch (e: StreamHubError) {
            failed(e.code)
        } catch (_: Exception) {
            failed("rtc_failed")
        } catch (_: LinkageError) {
            failed("rtc_failed")
        }
    }
    LaunchedEffect(input) { rtc.messages.collect { input.receive(it) } }
    val video = track
    if (ready && video != null) {
        LaunchedEffect(rtc) {
            connected()
            input.frameRate(view.display?.refreshRate?.toInt() ?: 60)
            input.drawPointers()
            input.refresh()
        }
        RemoteDesktop(name, viewOnly, input, video, rtc.eglContext, quality, qualities, select) {
            rtc.disconnect()
            close()
        }
    } else StreamPending(name, "connecting", close)
}
