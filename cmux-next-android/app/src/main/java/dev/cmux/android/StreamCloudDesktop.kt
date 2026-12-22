package dev.cmux.android

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import java.io.ByteArrayOutputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.BrowserStream
import uniffi.cmux_mobile_link_ffi.retryDelayMs

/** Like the iOS CloudGate, no release build, developer switch or deep link enables live Cloud.
 * The local gallery has no account, link, or URL. Its picture is inert, including on a long press.
 */
internal object StreamCloudDesktop {
    const val enabled = false
    const val directory = "cloud-directory-v1"
    const val desktop = "cloud-desktop-v1"
    private val identifier = Regex("[a-zA-Z0-9_.-]{1,160}")
    private val permanent = setOf("forbidden", "no_surface_host", "unknown_service", "bad_request", "unavailable")

    fun key(machine: String, team: String): String? =
        if (identifier.matches(machine) && identifier.matches(team)) "c~$machine~$team" else null

    fun state(status: String?, supported: Boolean): ChiefComputerPreview = when (status) {
        "running" -> if (supported) ChiefComputerPreview.AWAKE else ChiefComputerPreview.UNAVAILABLE
        "paused", "pausing" -> ChiefComputerPreview.ASLEEP
        "starting", "provisioning" -> ChiefComputerPreview.WAKING
        else -> ChiefComputerPreview.UNAVAILABLE
    }

    fun refused(current: ChiefComputerPreview, code: String?): ChiefComputerPreview = when {
        current != ChiefComputerPreview.AWAKE -> current
        code == "asleep" -> ChiefComputerPreview.ASLEEP
        code in permanent -> ChiefComputerPreview.UNAVAILABLE
        else -> current
    }

    data class Machine(val key: String, val name: String, val state: ChiefComputerPreview)

    fun select(payload: JSONObject, capabilities: Set<String>): Machine? {
        if (directory !in capabilities || payload.opt("paid") != true || payload.opt("desktops") != true) return null
        val machines = payload.optJSONArray("machines") ?: return null
        val rows = List(machines.length()) { machines.optJSONObject(it) ?: return null }
        val previous = rows.firstOrNull { it.opt("ran") == true } ?: return null
        val chosen = rows.firstOrNull { it.opt("status") == "running" } ?: previous
        val tab = key(chosen.optString("machine_id"), chosen.optString("team_id")) ?: return null
        val name = chosen.text("name") ?: return null
        return Machine(tab, name, state(chosen.text("status"), desktop in capabilities))
    }

    /** Read once per active Mac, as in LiveCloudChats.CloudChatDirectory.readDirectory. */
    suspend fun read(link: MacLink, capabilities: Set<String>): Machine? {
        if (!enabled || directory !in capabilities || link.isClosed) return null
        return withTimeoutOrNull(20_000) {
            val channel = link.openChannel("cloud-directory")
            try {
                val output = ByteArrayOutputStream()
                while (true) {
                    val bytes = channel.recv() ?: break
                    if (output.size() + bytes.size > 4 * 1024 * 1024) return@withTimeoutOrNull null
                    output.write(bytes)
                }
                if (link.isClosed) null else select(JSONObject(output.toString("UTF-8")), capabilities)
            } finally {
                channel.close()
            }
        }
    }
}

@Composable
internal fun StreamCloudDesktopPreview(name: String) {
    if (BuildConfig.DEBUG && LocalDemo.current) StreamCloudPicture(name) { ReadOnlyDemoDesktop() }
}

@Composable
private fun StreamCloudPicture(name: String, content: @Composable () -> Unit) {
    Box(Modifier.fillMaxSize().background(Color.Black).clearAndSetSemantics {
        role = Role.Image
        contentDescription = "$name desktop, view only"
    }, contentAlignment = Alignment.Center) { content() }
}

/** The caller owns this view for the Computer card's lifetime, independent of workspace tabs.
 * This is the same view-only surface protocol as StreamedCloudDesktop.swift. The surface is
 * opened only on the link that supplied its directory, with no input, keyboard or dialogs.
 */
@Composable
internal fun StreamCloudDesktopSurface(
    link: MacLink,
    machine: StreamCloudDesktop.Machine,
    changed: (ChiefComputerPreview) -> Unit,
) {
    if (!StreamCloudDesktop.enabled || LocalDemo.current || machine.state != ChiefComputerPreview.AWAKE) return
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val density = LocalDensity.current.density
    val report by rememberUpdatedState(changed)
    var viewport by remember { mutableStateOf(StreamRect(0, 0)) }
    var receiver by remember(link, machine.key) { mutableStateOf<StreamReceiver?>(null) }
    var connection by remember(link, machine.key) { mutableStateOf<BrowserStream?>(null) }
    var sequence by remember(connection) { mutableIntStateOf(0) }
    var failed by remember(connection) { mutableStateOf(false) }
    val ready = viewport.width > 0 && viewport.height > 0

    LaunchedEffect(link, machine.key, lifecycle, ready) {
        if (!ready) return@LaunchedEffect
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            var attempt = 0u
            while (!link.isClosed) {
                val sink = StreamReceiver()
                var active: BrowserStream? = null
                var reason: String? = null
                try {
                    val stream = link.openSurface(JSONObject().put("tab", machine.key).toString(), sink)
                    active = stream
                    sink.requestFrame = { runCatching { stream.requestKeyframe() } }
                    val welcome = withTimeoutOrNull(15_000) {
                        for (raw in sink.messages) {
                            val event = JSONObject(raw)
                            when (event.optString("t")) {
                                "welcome" -> return@withTimeoutOrNull true
                                "refused", "ended" -> {
                                    reason = event.text("code")
                                    return@withTimeoutOrNull false
                                }
                            }
                        }
                        false
                    }
                    if (welcome == true) {
                        stream.sendMessage(StreamWire.open(machine.key, viewport.screen(density)).toString())
                        stream.sendMessage(StreamWire.message("visibility").put("visible", true).toString())
                        connection = stream
                        receiver = sink
                        for (raw in sink.messages) {
                            val event = JSONObject(raw)
                            when (event.optString("t")) {
                                "refused", "ended", "rb.closed" -> {
                                    reason = event.text("code")
                                    break
                                }
                                "host.heard" -> if (!event.optBoolean("live")) break
                                "rb.screen_applied" -> attempt = 0u
                            }
                        }
                    }
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (error: LinkFailure) {
                    reason = error.cloudDesktopCode
                } catch (_: Exception) {
                    reason = "unavailable"
                } finally {
                    receiver = null
                    connection = null
                    sink.dispose()
                    active?.let { stream ->
                        runCatching { stream.setVisible(false) }
                        runCatching { stream.disconnect() }
                        stream.close()
                    }
                }
                val state = StreamCloudDesktop.refused(machine.state, reason ?: sink.closedCode)
                if (state != machine.state) {
                    report(state)
                    break
                }
                delay(retryDelayMs(++attempt).toLong())
            }
        }
    }
    LaunchedEffect(connection, viewport, density) {
        val current = connection ?: return@LaunchedEffect
        runCatching {
            current.sendMessage(StreamWire.message("screen").put("seq", ++sequence)
                .put("screen", viewport.screen(density)).toString())
        }
    }

    StreamCloudPicture(machine.name) {
        Box(Modifier.fillMaxSize().onSizeChanged { viewport = StreamRect(it.width, it.height) },
            contentAlignment = Alignment.Center) {
            val current = receiver
            if (current == null) CmuxSpinner(role = "connecting")
            else StreamVideo(current.video, Modifier.fillMaxSize(), onFrame = { _, _ -> failed = false },
                onError = {
                    if (!failed) report(ChiefComputerPreview.UNAVAILABLE)
                    failed = true
                }, onDrop = { current.requestFrame?.invoke() },
                onDecode = { time -> runCatching { connection?.noteDecode(time.coerceAtLeast(0).toUInt()) } })
        }
    }
}
