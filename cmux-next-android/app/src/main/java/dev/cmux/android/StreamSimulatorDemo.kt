package dev.cmux.android

import android.content.res.AssetManager
import android.os.SystemClock
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Keyboard
import androidx.compose.material.icons.filled.KeyboardHide
import androidx.compose.material.icons.filled.RadioButtonUnchecked
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.DataInputStream
import java.io.InputStream
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

internal fun simulatorDemoEnabled(debug: Boolean, demo: Boolean, scene: String) =
    debug && demo && scene == "simulator"

// Six seconds of BrowserEventsDemoTransport's synthetic "video" scene. Each
// big-endian length precedes one Annex-B access unit. Only debug APKs ship it.
internal fun readSimulatorDemo(input: InputStream): List<ByteArray> =
    DataInputStream(input.buffered()).use { source ->
        var remaining = 1024 * 1024
        List(180) { index ->
            val size = source.readInt()
            require(size in 1..minOf(remaining, 64 * 1024))
            remaining -= size
            ByteArray(size).also { bytes ->
                source.readFully(bytes)
                if (index % 60 == 0) {
                    val key = requireNotNull(StreamVideoConfig.parse(bytes))
                    require(key.idr && key.pps != null &&
                        key.sps?.let(StreamVideoConfig::dimensions) == (390 to 760))
                }
            }
        }.also { require(source.read() == -1) }
    }

private class SimulatorClip(assets: AssetManager, onError: () -> Unit) {
    val requestKeyframe = AtomicBoolean()
    private val bytes = AtomicLong()
    private var since = SystemClock.elapsedRealtime()
    private var pictures = 0
    var meter by mutableStateOf("")
        private set

    // StreamVideo collects on its codec thread. Resume from an IDR after a
    // surface recreation or a dropped frame, without queuing obsolete frames.
    val frames = flow {
        val units = readSimulatorDemo(assets.open("simulator-demo.avc"))
        var index = 0
        var deadline = SystemClock.elapsedRealtimeNanos()
        while (true) {
            if (requestKeyframe.getAndSet(false)) index = 0
            val unit = units[index]
            bytes.addAndGet(unit.size.toLong())
            emit(unit)
            index = (index + 1) % units.size
            val now = SystemClock.elapsedRealtimeNanos()
            deadline = maxOf(now, deadline + 1_000_000_000L / 30)
            delay((deadline - now + 999_999) / 1_000_000)
        }
    }.catch { withContext(Dispatchers.Main) { onError() } }

    // The decoder calls this on the UI thread after releasing each picture.
    // A local loop has no host capture timestamp, so latency stays unknown.
    fun decoded(picture: StreamRect, micros: Int) {
        pictures++
        val now = SystemClock.elapsedRealtime()
        val elapsed = now - since
        if (elapsed < 250) return
        val ms = System.currentTimeMillis()
        meter = String.format(Locale.ROOT,
            "phone %02d:%02d.%03d\n%d fps · %d kbps · %d×%d · demo\nlatency – ms · decode %.1f ms",
            ms / 60_000 % 60, ms / 1000 % 60, ms % 1000, pictures * 1000L / elapsed,
            bytes.getAndSet(0) * 8 / elapsed, picture.width, picture.height, micros / 1000.0)
        pictures = 0
        since = now
    }
}

/** Like the iOS video fixture, the offline sink accepts events without a Mac.
 * Use the actual AVC decoder, aspect fit, touch ownership and input packets. */
@Composable
internal fun StreamSimulatorDemo(onInput: (JSONObject, Boolean) -> Unit = { _, _ -> }) {
    val lifecycle by LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    val visible = StreamWire.visible(LocalWorkspaceTabVisible.current, lifecycle.isAtLeast(Lifecycle.State.STARTED))
    val assets = LocalContext.current.assets
    var generation by remember { mutableIntStateOf(0) }
    Column(Modifier.fillMaxSize().background(Color.Black)) {
        if (!visible) return@Column
        key(generation) {
            var failed by remember { mutableStateOf(false) }
            val clip = remember { SimulatorClip(assets) { failed = true } }
            var viewport by remember { mutableStateOf(StreamRect(0, 0)) }
            var picture by remember { mutableStateOf<StreamRect?>(null) }
            var keyboard by remember { mutableStateOf(false) }
            Box(Modifier.fillMaxWidth().weight(1f).onSizeChanged { viewport = StreamRect(it.width, it.height) }) {
                if (failed) {
                    Column(Modifier.align(Alignment.Center), horizontalAlignment = Alignment.CenterHorizontally) {
                        Text("This phone couldn’t decode the video.", color = Color.LightGray)
                        TextButton({ generation++ }) { Text(stringResource(R.string.ios_design_recovery_retry)) }
                    }
                    return@Box
                }
                StreamVideo(clip.frames, Modifier.fillMaxSize(),
                    onFrame = { w, h -> picture = StreamRect(w, h) }, onError = { failed = true },
                    onDrop = { clip.requestKeyframe.set(true) },
                    onDecode = { us -> picture?.let { clip.decoded(it, us) } })
                picture?.let { size ->
                    Box(Modifier.fillMaxSize().testTag("simulator.screen")
                        .semantics { contentDescription = "Simulator screen" }
                        .streamSimulatorInput(clip, viewport, size, onInput))
                }
                if (clip.meter.isNotEmpty()) {
                    Text(clip.meter, Modifier.padding(6.dp).testTag("browser.meter")
                        .background(Color.Black.copy(alpha = .6f), RoundedCornerShape(6.dp)).padding(6.dp),
                        color = Color.White, fontFamily = FontFamily.Monospace,
                        fontWeight = FontWeight.SemiBold, fontSize = 11.sp, lineHeight = 14.sp)
                }
                Row(Modifier.align(Alignment.BottomCenter).padding(horizontal = 16.dp, vertical = 4.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    SimulatorButton("home", "Home", Icons.Default.RadioButtonUnchecked) {
                        onInput(StreamWire.button("home"), true)
                    }
                    SimulatorButton("lock", "Lock", Icons.Outlined.Lock) {
                        onInput(StreamWire.button("lock"), true)
                    }
                    SimulatorButton("keyboard",
                        if (keyboard) "Hide Keyboard" else stringResource(R.string.ios_voice_chieflive_button_keyboard),
                        if (keyboard) Icons.Default.KeyboardHide else Icons.Default.Keyboard) { keyboard = !keyboard }
                }
            }
            if (keyboard && !failed) {
                StreamKeyboard(onText = { onInput(StreamWire.text(it), true) }, onKey = { name ->
                    onInput(StreamWire.key(name, true), true)
                    onInput(StreamWire.key(name, false), true)
                }, dismiss = { keyboard = false })
            }
        }
    }
}

@Composable
private fun SimulatorButton(id: String, label: String, icon: ImageVector, action: () -> Unit) {
    // 44 dp visible circle, 48 dp Android target, 56 dp between centers.
    IconButton(action, Modifier.size(48.dp).testTag("simulator.$id")) {
        Box(Modifier.size(44.dp).background(Color.White.copy(alpha = .54f), CircleShape)
            .border(1.dp, Color.White.copy(alpha = .42f), CircleShape), contentAlignment = Alignment.Center) {
            Icon(icon, label, Modifier.size(20.dp), tint = Color.Black)
        }
    }
}
