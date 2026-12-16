package dev.cmux.android

import android.graphics.Typeface
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.*
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import org.json.JSONObject

private val chrome = Color(0xFF202020)
private val muted = Color(0xFFAAAAAF)
private val blue = Color(0xFF149DFF)

@Composable
internal fun DesktopViewer(start: String, open: (String) -> Unit, connectTo: String? = null, initialViewOnly: Boolean? = null) {
    val demo = LocalDemo.current
    val prefs = LocalPrefs.current
    var quality by remember { mutableStateOf(prefs.getString("screen.quality", "auto") ?: "auto") }
    val qualities = remember {
        val array = screenRule("qualities").getJSONArray("qualities")
        List(array.length()) { index ->
            val choice = array.getJSONObject(index)
            choice.getString("id") to choice.getString("title")
        }
    }
    val selectQuality: (String) -> Unit = {
        quality = it
        prefs.edit().putString("screen.quality", it).apply()
    }
    val close = { open("workspaces") }
    if (!demo || start in setOf("screen-sharing-list", "screen-sharing-empty")) {
        DesktopDiscovery(start, connectTo, quality, qualities, selectQuality, close)
        return
    }
    var notice by rememberSaveable(start) { mutableStateOf(start.substringAfter("screen-sharing-", "")) }
    var keyboard by remember { mutableStateOf(false) }
    var menu by remember { mutableStateOf(false) }
    var trackpad by remember { mutableStateOf(prefs.getBoolean("screen.trackpad", true)) }
    var viewOnly by remember { mutableStateOf(initialViewOnly ?: prefs.getBoolean("screen.viewOnly", false)) }
    var indirect by remember { mutableStateOf(prefs.getBoolean("screen.indirect", false)) }
    var stats by remember { mutableStateOf(prefs.getBoolean("screen.stats", true)) }
    val desktop = remember { DemoDesktop() }
    val frameRate = remember(quality) {
        screenRule("frame_rate", JSONObject().put("quality", quality)).getInt("frameRate")
    }

    Column(Modifier.fillMaxSize().background(Color.Black)) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 4.dp)
            .clip(RoundedCornerShape(15.dp)).background(chrome), verticalAlignment = Alignment.CenterVertically) {
            IconButton(close) { Icon(Icons.Default.Close, "Close screen sharing", tint = blue) }
            Column(Modifier.weight(1f)) {
                Text("Demo desktop", color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
                if (stats) Text("Local demo · 1440 × 900 · $frameRate fps limit", fontSize = 11.sp,
                    maxLines = 1, overflow = TextOverflow.Ellipsis, color = muted)
            }
            Box {
                IconButton({ menu = true }) { Icon(Icons.Default.MoreHoriz, "Viewer settings", tint = blue) }
                DropdownMenu(menu, { menu = false }) {
                    DropdownMenuItem(text = { Text(if (indirect) "Direct Touch" else "Trackpad") }, onClick = {
                        indirect = !indirect
                        prefs.edit().putBoolean("screen.indirect", indirect).apply()
                        menu = false
                    })
                    DropdownMenuItem(text = { Text(if (trackpad) "Hide Trackpad" else "Show Trackpad") }, onClick = {
                        trackpad = !trackpad
                        prefs.edit().putBoolean("screen.trackpad", trackpad).apply()
                        menu = false
                    })
                    DropdownMenuItem(text = { Text(if (viewOnly) "Full Control" else "View Only") }, onClick = {
                        viewOnly = !viewOnly
                        prefs.edit().putBoolean("screen.viewOnly", viewOnly).apply()
                        keyboard = false
                        menu = false
                    })
                    DropdownMenuItem(text = { Text(if (stats) "Hide statistics" else "Show statistics") }, onClick = {
                        stats = !stats
                        prefs.edit().putBoolean("screen.stats", stats).apply()
                        menu = false
                    })
                    DropdownMenuItem(text = { Text("Fit to screen") }, onClick = {
                        desktop.camera.fit()
                        menu = false
                    })
                    HorizontalDivider()
                    qualities.forEach { (id, label) ->
                        DropdownMenuItem(text = { Text(if (quality == id) "✓ $label" else label) }, onClick = {
                            selectQuality(id)
                            menu = false
                        })
                    }
                }
            }
            IconButton({ keyboard = !keyboard }, enabled = !viewOnly) {
                Icon(Icons.Default.Keyboard, stringResource(R.string.ios_voice_chieflive_button_keyboard), tint = if (viewOnly) muted else blue)
            }
        }
        if (!viewOnly) StreamShortcutRow { command -> desktop.echo(command.name, false) }
        when (notice) {
            "offline", "loading", "error" -> {
                Column(Modifier.fillMaxWidth().weight(1f), horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.Center) {
                    Text(when (notice) {
                        "offline" -> "This Mac is offline."
                        "loading" -> "Finding your Macs…"
                        else -> "Couldn’t connect to this Mac."
                    }, color = Color.White)
                    if (notice == "loading") CmuxSpinner(role = "connecting")
                    else TextButton({ notice = "" }) { Text(stringResource(R.string.ios_design_recovery_retry)) }
                }
            }
            else -> {
                if (notice == "locked" || notice == "asleep") {
                    Text(if (notice == "locked") "Mac is locked" else "Display is asleep",
                        color = Color.White, modifier = Modifier.padding(12.dp))
                }
                BoxWithConstraints(Modifier.fillMaxWidth().weight(1f)) {
                    val withPad = trackpad && !viewOnly && !keyboard && maxHeight > 240.dp
                    val pictureHeight = if (withPad) maxHeight * 0.69f else maxHeight
                    Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = if (withPad) Arrangement.Top else Arrangement.Center) {
                        Box(Modifier.heightIn(max = pictureHeight)
                            .aspectRatio(1.6f).clip(RectangleShape)) {
                            DesktopCanvas(desktop, viewOnly, indirect, interactive = true)
                        }
                        if (withPad) DesktopTrackpad(desktop, Modifier.weight(1f)) {
                            trackpad = false
                            prefs.edit().putBoolean("screen.trackpad", false).apply()
                        }
                    }
                }
                if (keyboard && !viewOnly) StreamKeyboard(onText = { desktop.echo(it, viewOnly) },
                    onKey = { desktop.echo(it, viewOnly) }, dismiss = { keyboard = false })
            }
        }
    }
}

/** The local, interactive paint and echo surface from CmuxVNCDemoServer/DemoScene.swift. */
private class DemoDesktop {
    var pointer by mutableStateOf(Offset(0.5f, 0.5f))
    val camera = StreamCamera()
    var size by mutableStateOf(IntSize.Zero)
    var typed by mutableStateOf("")
    val strokes = mutableStateListOf<Pair<Offset, Offset>>()
    private var last: Offset? = null

    fun echo(value: String, viewOnly: Boolean) {
        if (viewOnly) return
        typed = when (value) {
            "Backspace" -> typed.dropLast(1)
            "Enter" -> typed + "\n"
            "Tab" -> typed + "\t"
            else -> typed + value
        }.takeLast(400)
    }

    fun move(at: Offset, paint: Boolean, viewOnly: Boolean = false) {
        val input = JSONObject().put("t", "move").put("x", at.x.toDouble().coerceIn(0.0, 1.0))
            .put("y", at.y.toDouble().coerceIn(0.0, 1.0)).put("b", if (paint) 1 else 0)
        val decision = screenRule("input_read", JSONObject().put("text", input.toString()).put("viewOnly", viewOnly))
        if (decision.optString("delivery") != "handle") return
        pointer = Offset(input.getDouble("x").toFloat(), input.getDouble("y").toFloat())
        if (paint) {
            if (strokes.size >= 4096) strokes.removeAt(0)
            strokes.add((last ?: pointer) to pointer)
        }
        last = if (paint) pointer else null
    }
}

@Composable
private fun DesktopTrackpad(desktop: DemoDesktop, modifier: Modifier, hide: () -> Unit) {
    Box(modifier.fillMaxWidth().clip(RoundedCornerShape(topStart = 20.dp, topEnd = 20.dp))
        .background(chrome).padding(10.dp)) {
        Box(Modifier.align(Alignment.TopCenter).fillMaxWidth().height(18.dp).streamNotch(hide),
            contentAlignment = Alignment.TopCenter) {
            Box(Modifier.size(40.dp, 5.dp).background(Color.Gray, RoundedCornerShape(3.dp)))
        }
        Box(Modifier.fillMaxSize().padding(top = 18.dp, bottom = 8.dp)
            .clip(RoundedCornerShape(15.dp)).background(Color(0xFF303030))
            .border(1.dp, Color(0xFF484848), RoundedCornerShape(15.dp))
            .semantics { contentDescription = "Trackpad" }
            .streamTrackpad(desktop, move = { delta, held ->
                desktop.move(desktop.pointer + Offset(delta.x / 400, delta.y / 250) / desktop.camera.zoom, held)
            }, transform = { _, zoom ->
                desktop.camera.adjust(desktop.size, Offset.Zero, zoom)
            })) {
            Icon(Icons.Default.TouchApp, null, tint = Color(0xFFD6D6D6),
                modifier = Modifier.align(Alignment.Center).offset(46.dp, (-22).dp).size(30.dp))
        }
    }
}

@Composable
internal fun ReadOnlyDemoDesktop() {
    DesktopCanvas(remember { DemoDesktop() }, true)
}

@Composable
private fun DesktopCanvas(
    desktop: DemoDesktop, viewOnly: Boolean, indirect: Boolean = false, interactive: Boolean = false,
) {
    val cycle = rememberInfiniteTransition(label = "Demo desktop")
    val tileX by cycle.animateFloat(0.09f, 0.93f,
        infiniteRepeatable(tween(14700, easing = LinearEasing), RepeatMode.Reverse), label = "x")
    val tileY by cycle.animateFloat(0.18f, 0.89f,
        infiniteRepeatable(tween(10500, easing = LinearEasing), RepeatMode.Reverse), label = "y")
    val pen = remember { android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG).apply { color = android.graphics.Color.WHITE } }
    val gestures = when {
        !interactive -> Modifier
        indirect && !viewOnly -> Modifier.streamTrackpad(desktop, move = { delta, held ->
            desktop.move(desktop.pointer + Offset(delta.x / 400, delta.y / 250) / desktop.camera.zoom, held)
        }, transform = { _, zoom -> desktop.camera.adjust(desktop.size, Offset.Zero, zoom) })
        else -> Modifier.streamTouch(desktop.camera, viewOnly, move = { point, buttons ->
            if (desktop.size.width > 0 && desktop.size.height > 0) {
                desktop.move(Offset(point.x / desktop.size.width, point.y / desktop.size.height), buttons == 1, viewOnly)
            }
        }, scroll = {}, resize = {}, page = {})
    }
    Canvas(Modifier.fillMaxSize().semantics { contentDescription = "Demo desktop" }
        .onSizeChanged { desktop.size = it }.then(gestures)) {
        translate(desktop.camera.offset.x, desktop.camera.offset.y) {
            scale(desktop.camera.zoom) {
                drawRect(Brush.linearGradient(listOf(Color(0xFF222952), Color(0xFF823D89)),
                    start = Offset(0f, size.height), end = Offset(size.width, 0f)))
                val u = size.width / 1440f
                fun at(x: Float, y: Float) = Offset(x * u, y * u)
                fun scaled(p: Offset) = Offset(p.x * size.width, p.y * size.height)
                for (x in 0..1440 step 32) drawLine(Color.White.copy(alpha = 0.055f),
                    at(x.toFloat(), 0f), at(x.toFloat(), 900f), u)
                for (y in 0..900 step 32) drawLine(Color.White.copy(alpha = 0.055f),
                    at(0f, y.toFloat()), at(1440f, y.toFloat()), u)
                desktop.strokes.forEach { line ->
                    drawLine(Color(0xFFFFC733), scaled(line.first), scaled(line.second), 6f * u, StrokeCap.Round)
                }
                val tile = Offset(tileX * size.width, tileY * size.height)
                drawRect(Color(0xFF70A8FF), tile, Size(96f * u, 96f * u))
                drawRect(Color.White, tile + at(30f, 30f), Size(36f * u, 36f * u))
                drawRoundRect(Color(0xEE171924), at(40f, 40f), Size(1360f * u, 220f * u),
                    androidx.compose.ui.geometry.CornerRadius(10f * u))
                val canvas = drawContext.canvas.nativeCanvas
                pen.textSize = 20f * u
                pen.typeface = Typeface.DEFAULT_BOLD
                canvas.drawText("cmux VNC demo desktop", 58f * u, 78f * u, pen)
                pen.textSize = 13f * u
                pen.typeface = Typeface.MONOSPACE
                canvas.drawText("1440 × 900 · viewers 1", 58f * u, 102f * u, pen)
                canvas.drawText("Drag to paint. Type to echo below.", 58f * u, 125f * u, pen)
                desktop.typed.lines().takeLast(4).forEachIndexed { index, line ->
                    canvas.drawText("> " + line.takeLast(132), 58f * u, (150f + index * 24f) * u, pen)
                }
                val position = scaled(desktop.pointer)
                drawLine(Color.White, position, position + at(6f, 12f), 4f * u)
            }
        }
    }
}
