package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts.PickVisualMedia
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import org.webrtc.EglBase
import org.webrtc.RendererCommon
import org.webrtc.SurfaceViewRenderer
import org.webrtc.VideoTrack

@Composable
internal fun RemoteDesktop(
    name: String,
    viewOnly: Boolean,
    input: StreamInput,
    track: VideoTrack,
    context: EglBase.Context,
    quality: String,
    qualities: List<Pair<String, String>>,
    choose: (String) -> Unit,
    close: () -> Unit,
) {
    val prefs = LocalPrefs.current
    val app = LocalContext.current.applicationContext
    val scope = rememberCoroutineScope()
    val picker = rememberLauncherForActivityResult(PickVisualMedia()) { uri ->
        if (uri != null && input.supportsImage && !viewOnly) {
            scope.launch { input.paste(StreamPaste.image(app, uri)) }
        }
    }
    var keyboard by remember { mutableStateOf(false) }
    var menu by remember { mutableStateOf(false) }
    val camera = remember(track, input.selected) { StreamCamera() }
    val density = androidx.compose.ui.platform.LocalDensity.current.density
    var indirect by remember { mutableStateOf(prefs.getBoolean("screen.indirect", false)) }
    var trackpad by remember { mutableStateOf(prefs.getBoolean("screen.trackpad", true)) }
    var fit by remember { mutableStateOf(prefs.getBoolean("screen.fit", true)) }
    var stats by remember { mutableStateOf(prefs.getBoolean("screen.stats", true)) }
    var size by remember { mutableStateOf(StreamRect(0, 0)) }
    var frame by remember { mutableStateOf(StreamRect(0, 0)) }
    val primary = Color(0xFF149DFF)
    val bar = Color(0xFF202020)
    BackHandler(onBack = close)
    LaunchedEffect(input, quality) { input.quality(quality) }
    val lifecycle by androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    val visible = LocalWorkspaceTabVisible.current && lifecycle.isAtLeast(androidx.lifecycle.Lifecycle.State.STARTED)
    Column(Modifier.fillMaxSize().background(Color.Black)) {
        Row(Modifier.padding(horizontal = 10.dp, vertical = 4.dp).fillMaxWidth().clip(RoundedCornerShape(15.dp))
            .background(bar), verticalAlignment = Alignment.CenterVertically) {
            IconButton(close) { Icon(Icons.Default.Close, "Stop screen sharing", tint = primary) }
            Column(Modifier.weight(1f)) {
                Text(name, color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.SemiBold,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (stats || viewOnly) Text(listOfNotNull(
                    if (viewOnly) "View Only" else "Full Control",
                    if (frame.width > 0 && stats) "${frame.width} × ${frame.height}" else null
                ).joinToString(" · "), color = Color.LightGray, fontSize = 11.sp)
            }
            Box {
                IconButton({ menu = true }) { Icon(Icons.Default.MoreHoriz, "Viewer settings", tint = primary) }
                DropdownMenu(menu, { menu = false }) {
                    DropdownMenuItem(text = { Text("Refresh") }, onClick = { input.refresh(); menu = false })
                    if (!viewOnly) DropdownMenuItem(text = { Text("Paste from phone") }, onClick = {
                        menu = false
                        scope.launch { input.paste(StreamPaste.read(app, input.supportsImage)) }
                    })
                    if (input.supportsImage && !viewOnly) DropdownMenuItem(text = { Text("Paste Image") },
                        enabled = input.pasteStatus != "Sending image…", onClick = {
                            menu = false
                            picker.launch(PickVisualMediaRequest(PickVisualMedia.ImageOnly))
                        })
                    if (!viewOnly) DropdownMenuItem(text = { Text(if (indirect) "Direct Touch" else "Trackpad") },
                        onClick = {
                            indirect = !indirect
                            prefs.edit().putBoolean("screen.indirect", indirect).apply()
                            menu = false
                        })
                    if (!viewOnly) DropdownMenuItem(text = { Text(if (trackpad) "Hide Trackpad" else "Show Trackpad") },
                        onClick = {
                            trackpad = !trackpad
                            prefs.edit().putBoolean("screen.trackpad", trackpad).apply()
                            menu = false
                        })
                    DropdownMenuItem(text = { Text(if (fit) "Fill display" else "Fit to display") }, onClick = {
                        fit = !fit
                        camera.fit()
                        prefs.edit().putBoolean("screen.fit", fit).apply()
                        menu = false
                    })
                    DropdownMenuItem(text = { Text(if (stats) "Hide statistics" else "Show statistics") }, onClick = {
                        stats = !stats
                        prefs.edit().putBoolean("screen.stats", stats).apply()
                        menu = false
                    })
                    if (input.displays.size > 1) {
                        HorizontalDivider()
                        input.displays.forEachIndexed { index, title ->
                            DropdownMenuItem(text = { Text(if (index == input.selected) "✓ $title" else title) },
                                onClick = { input.display(index); menu = false })
                        }
                    }
                    HorizontalDivider()
                    qualities.forEach { (id, label) ->
                        DropdownMenuItem(text = { Text(if (quality == id) "✓ $label" else label) },
                            onClick = { choose(id); menu = false })
                    }
                }
            }
            if (!viewOnly) IconButton({ keyboard = !keyboard }) {
                Icon(Icons.Default.Keyboard, stringResource(R.string.ios_voice_chieflive_button_keyboard), tint = primary)
            }
        }
        if (!viewOnly) StreamShortcutRow(input::shortcut)
        if (input.pasteStatus.isNotEmpty()) TextButton(input::dismissPaste) {
            Text(input.pasteStatus, color = Color.White)
        }
        if (input.state == "locked" || input.state == "asleep") {
            Text(if (input.state == "locked") "Mac is locked" else "Display is asleep",
                color = Color.White, modifier = Modifier.padding(12.dp))
        }
        BoxWithConstraints(Modifier.fillMaxWidth().weight(1f)) {
            val withPad = trackpad && !viewOnly && !keyboard && maxHeight > 240.dp
            val maxPicture = if (withPad) maxHeight * 0.69f else maxHeight
            val reportDemand by rememberUpdatedState<(Boolean) -> Unit> { pinch ->
                if (visible) streamDemand(frame, size, fit || withPad, camera.zoom)?.let { input.viewport(it, pinch) }
            }
            // ScreenViewController refreshes demand every two seconds and immediately
            // after a pinch. Read the current zoom each time without restarting the timer.
            LaunchedEffect(input, camera, size, frame, fit, withPad, visible) {
                if (!visible || frame.width <= 0 || size.width <= 0) return@LaunchedEffect
                while (isActive) {
                    reportDemand(false)
                    delay(2_000L)
                }
            }
            val ratio = if (frame.width > 0 && frame.height > 0) frame.width.toFloat() / frame.height else 1.6f
            Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = if (withPad) Arrangement.Top else Arrangement.Center) {
                val imageSize = if (fit || withPad) Modifier.heightIn(max = maxPicture).aspectRatio(ratio)
                    else Modifier.fillMaxSize()
                Box(imageSize.clip(RectangleShape).onSizeChanged { size = StreamRect(it.width, it.height) }) {
                    Box(Modifier.fillMaxSize().streamScale(camera)) {
                        RemoteTrack(track, context, fit || withPad, onFrame = { frame = it })
                        if (frame.width > 0 && frame.height > 0 && size.width > 0 && size.height > 0) {
                            StreamPointerOverlay(input, size, frame, fit || withPad, showLocal = indirect || trackpad)
                        }
                    }
                    if (frame.width > 0 && size.width > 0 && size.height > 0) {
                        val ratioX = size.width.toFloat() / frame.width
                        val ratioY = size.height.toFloat() / frame.height
                        val scale = if (fit || withPad) minOf(ratioX, ratioY) else maxOf(ratioX, ratioY)
                        fun normalized(p: Offset) = Offset(
                            (p.x - size.width / 2f) / (frame.width * scale) + 0.5f,
                            (p.y - size.height / 2f) / (frame.height * scale) + 0.5f,
                        )
                        val touch = Modifier.fillMaxSize()
                        val gestures = if (indirect && !viewOnly) {
                            touch.streamTrackpad(camera, move = { delta, held ->
                                input.move(input.pointer + Offset(delta.x / size.width, delta.y / size.height) *
                                    (density / camera.zoom), if (held) 1 else 0)
                            }, transform = { pan, factor ->
                                if (factor == 1f) input.scroll(pan, density / (scale * camera.zoom))
                                else camera.adjust(androidx.compose.ui.unit.IntSize(size.width, size.height), Offset.Zero, factor)
                            }, secondary = { input.move(input.pointer, 4); input.move(input.pointer, 0) },
                                zoomEnded = { reportDemand(true) })
                        } else {
                            touch.streamTouch(camera, viewOnly, move = { point, held -> input.move(normalized(point), held) },
                                scroll = { input.scroll(it, density / (scale * camera.zoom)) },
                                resize = { reportDemand(true) },
                                page = { motion ->
                                    if (input.displays.size > 1) {
                                        val target = motion.target(input.selected, input.displays.size, size.width)
                                        if (target != input.selected) input.display(target)
                                    }
                                })
                        }
                        key(size, frame, fit, withPad) {
                            Box(if (viewOnly) gestures else gestures.streamMouse(camera,
                                move = { input.move(normalized(it), 0) }, wheel = { input.scroll(it) }))
                        }
                    }
                    if (frame.width <= 0) Text("Waiting for the first frame…", modifier = Modifier.align(Alignment.Center),
                        color = Color.LightGray)
                }
                if (withPad) Box(Modifier.weight(1f).fillMaxWidth()
                    .clip(RoundedCornerShape(topStart = 20.dp, topEnd = 20.dp)).background(bar).padding(10.dp)) {
                    Box(Modifier.align(Alignment.TopCenter).fillMaxWidth().height(18.dp).streamNotch {
                        trackpad = false
                        prefs.edit().putBoolean("screen.trackpad", false).apply()
                    }, contentAlignment = Alignment.TopCenter) {
                        Box(Modifier.size(40.dp, 5.dp).background(Color.Gray, RoundedCornerShape(3.dp)))
                    }
                    Box(Modifier.fillMaxSize().padding(top = 18.dp, bottom = 8.dp)
                        .clip(RoundedCornerShape(15.dp)).background(Color(0xFF303030))
                        .border(1.dp, Color(0xFF484848), RoundedCornerShape(15.dp))
                        .semantics { contentDescription = "Trackpad" }
                        .streamTrackpad(camera, move = { delta, held ->
                            if (size.width > 0 && size.height > 0) input.move(
                                input.pointer + Offset(delta.x / size.width, delta.y / size.height) *
                                    (density / camera.zoom),
                                if (held) 1 else 0)
                        }, transform = { pan, zoom ->
                            if (zoom == 1f) input.scroll(pan)
                            else camera.adjust(androidx.compose.ui.unit.IntSize(size.width, size.height), Offset.Zero, zoom)
                        }, secondary = { input.move(input.pointer, 4); input.move(input.pointer, 0) },
                            zoomEnded = { reportDemand(true) })) {
                        Icon(Icons.Default.TouchApp, null, tint = Color(0xFFD6D6D6),
                            modifier = Modifier.align(Alignment.Center).size(30.dp))
                    }
                }
            }
        }
        if (keyboard && !viewOnly) StreamKeyboard(input::type, input::key, { keyboard = false })
    }
}

@Composable
internal fun StreamShortcutRow(select: (StreamShortcut) -> Unit) {
    Row(Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 10.dp, vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        streamShortcuts.forEach { command ->
            val icon = when (command.name) {
                "Escape" -> Icons.Default.KeyboardReturn
                "Control-Option-Delete" -> Icons.Default.Keyboard
                "Spotlight" -> Icons.Default.Search
                "Mission Control" -> Icons.Default.GridView
                "App Windows" -> Icons.Default.FilterNone
                "Switch App" -> Icons.Default.Layers
                "Copy" -> Icons.Default.ContentCopy
                "Paste" -> Icons.Default.ContentPaste
                "Undo" -> Icons.Default.Undo
                "Select All" -> Icons.Default.SelectAll
                "New Tab" -> Icons.Default.Add
                "Close Window" -> Icons.Default.Close
                "Quit App" -> Icons.Default.PowerSettingsNew
                "Screenshot" -> Icons.Default.CameraAlt
                "Lock Screen" -> Icons.Default.Lock
                else -> Icons.Default.Warning
            }
            Row(Modifier.clip(RoundedCornerShape(8.dp)).background(Color(0xFF202020))
                .clickable { select(command) }.padding(9.dp, 6.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(icon, null, tint = Color.White, modifier = Modifier.size(15.dp))
                Spacer(Modifier.width(6.dp))
                Text(command.name, color = Color.White, fontSize = 13.sp)
            }
        }
    }
}

@Composable
private fun RemoteTrack(track: VideoTrack, context: EglBase.Context, fit: Boolean, onFrame: (StreamRect) -> Unit) {
    val callback by rememberUpdatedState(onFrame)
    val local = androidx.compose.ui.platform.LocalContext.current
    val renderer = remember(track, context) { SurfaceViewRenderer(local) }
    DisposableEffect(renderer) {
        renderer.init(context, object : RendererCommon.RendererEvents {
            override fun onFirstFrameRendered() = Unit
            override fun onFrameResolutionChanged(width: Int, height: Int, rotation: Int) {
                renderer.post { callback(if (rotation % 180 == 0) StreamRect(width, height) else StreamRect(height, width)) }
            }
        })
        track.addSink(renderer)
        onDispose {
            runCatching { track.removeSink(renderer) }
            renderer.release()
        }
    }
    key(renderer) {
        AndroidView(factory = { renderer }, modifier = Modifier.fillMaxSize(), update = {
            it.setScalingType(if (fit) RendererCommon.ScalingType.SCALE_ASPECT_FIT
                else RendererCommon.ScalingType.SCALE_ASPECT_FILL)
        })
    }
}
