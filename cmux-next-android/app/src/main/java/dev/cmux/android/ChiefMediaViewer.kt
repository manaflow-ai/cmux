package dev.cmux.android

import android.animation.ValueAnimator
import android.content.Intent
import android.graphics.Bitmap
import android.view.WindowManager
import androidx.compose.animation.core.*
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Share
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.center
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionOnScreen
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.toSize
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlin.math.*

@Composable
internal fun ChiefPlayButton() {
    Box(Modifier.size(34.dp).background(Color.White.copy(alpha = .72f), CircleShape),
        contentAlignment = Alignment.Center) {
        Icon(Icons.Filled.PlayArrow, "Play", Modifier.size(26.dp), tint = Color.Black.copy(alpha = .94f))
    }
}

@Composable
internal fun ChiefLoadingTile() {
    val dark = MaterialTheme.colorScheme.background.luminance() < .5f
    val enabled = ValueAnimator.areAnimatorsEnabled()
    val progress = if (enabled) {
        rememberInfiniteTransition(label = "Loading attachment").animateFloat(
            initialValue = 0f, targetValue = 2f,
            animationSpec = infiniteRepeatable(tween(1400, easing = LinearEasing)), label = "Highlight"
        )
    } else null
    Canvas(Modifier.fillMaxSize().testTag("chief.media.loading")) {
        drawRect(if (dark) Color(0xff28282a) else Color(0xffe8e8ed))
        val radius = size.width * .55f
        val reach = radius + size.height * .289f
        val x = (size.width + 2 * reach) * min(1f, progress?.value ?: .5f) - reach
        val center = Offset(x, size.height / 2)
        val edge = Offset(radius * .866f, radius * .5f)
        val shine = Color.White.copy(alpha = if (dark) .08f else .55f)
        drawRect(Brush.linearGradient(listOf(Color.Transparent, shine, Color.Transparent),
            center - edge, center + edge))
    }
}

/** A transparent dialog keeps the rest of the conversation still beneath the moving media. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun ChiefMediaViewer(file: FeedArtifact, anchor: Rect, thumb: Bitmap?, close: () -> Unit) {
    var closing by remember { mutableStateOf(false) }
    Dialog(onDismissRequest = { closing = true }, properties = DialogProperties(
        usePlatformDefaultWidth = false, decorFitsSystemWindows = false,
    )) {
        val window = (LocalView.current.parent as? DialogWindowProvider)?.window
        SideEffect {
            window?.clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND)
            window?.setWindowAnimations(0)
        }
        val context = LocalContext.current
        val uri = requireNotNull(file.uri)
        val video = file.kind == FeedArtifactKind.Video
        val density = LocalDensity.current
        var page by remember { mutableStateOf(Rect.Zero) }
        val opening = remember { Animatable(0f) }
        var seconds by remember { mutableFloatStateOf(0f) }
        var drag by remember { mutableStateOf(Offset.Zero) }
        var speed by remember { mutableStateOf(Offset.Zero) }
        var restoring by remember { mutableStateOf(false) }
        var chrome by remember { mutableStateOf(true) }
        var zoom by remember { mutableFloatStateOf(1f) }
        var pan by remember { mutableStateOf(Offset.Zero) }
        var failed by remember { mutableStateOf(false) }
        var attempt by remember { mutableIntStateOf(0) }
        val onClosed by rememberUpdatedState(close)
        val full by produceState<Bitmap?>(null, uri, attempt) {
            if (video) return@produceState
            value = withContext(Dispatchers.IO) {
                runCatching { chiefDecodeImage(context.contentResolver, uri, 2560) }.getOrNull()
            }
            failed = value == null
        }
        LaunchedEffect(closing) {
            if (closing) {
                animate(0f, .53f, animationSpec = tween(530, easing = LinearEasing)) { t, _ -> seconds = t }
                onClosed()
            } else opening.animateTo(1f, spring(dampingRatio = 1f, stiffness = 702f, visibilityThreshold = .00125f))
        }
        LaunchedEffect(restoring, closing) {
            if (!restoring || closing) return@LaunchedEffect
            val offset = Animatable(drag, Offset.VectorConverter)
            offset.animateTo(Offset.Zero, spring(dampingRatio = 1f, stiffness = 376f), initialVelocity = speed) {
                drag = value
            }
            speed = Offset.Zero
            restoring = false
        }
        val picture = full ?: thumb
        val aspect = if (picture != null) picture.width.toFloat() / picture.height else anchor.width / anchor.height
        val fitWidth = min(page.width, page.height * aspect).coerceAtLeast(1f)
        val fitHeight = fitWidth / aspect
        fun clamp(offset: Offset): Offset {
            val x = max(0f, fitWidth * zoom - page.width) / 2f
            val y = max(0f, fitHeight * zoom - page.height) / 2f
            return Offset(offset.x.coerceIn(-x, x), offset.y.coerceIn(-y, y))
        }
        fun toggleZoom(point: Offset) {
            zoom = if (zoom > 1f) 1f else 2.5f
            pan = clamp((page.size.center - point) * zoom)
        }
        val pinch = rememberTransformableState { scale, delta, _ ->
            zoom = (zoom * scale).coerceIn(1f, 8f)
            pan = clamp(pan * scale + delta)
        }
        val zoomed = zoom > 1.01f
        val gestures = if (closing || opening.value < .99f) Modifier else Modifier
            .pointerInput(video, page) {
                detectTapGestures(
                    onDoubleTap = if (video) null else { point -> toggleZoom(point) },
                    onTap = { chrome = !chrome },
                )
            }.then(if (video) Modifier else Modifier.transformable(state = pinch, canPan = { zoomed })
                .semantics {
                    customActions = listOf(CustomAccessibilityAction("Zoom in or fit") {
                        toggleZoom(page.size.center)
                        true
                    })
                })
            .then(if (zoomed || restoring) Modifier else Modifier.pointerInput(density) {
                val tracker = VelocityTracker()
                detectVerticalDragGestures(
                    onDragStart = {
                        tracker.resetTracking()
                        speed = Offset.Zero
                    },
                    onDragCancel = { restoring = true },
                    onDragEnd = {
                        val v = tracker.calculateVelocity()
                        val limit = 3000.dp.toPx()
                        speed = Offset(v.x.coerceIn(-limit, limit), v.y.coerceIn(-limit, limit))
                        if (chiefDismissMedia(drag.y / this.density, speed.y / this.density)) closing = true
                        else restoring = true
                    },
                ) { change, dy ->
                    tracker.addPosition(change.uptimeMillis, change.position)
                    drag = Offset(drag.x + change.position.x - change.previousPosition.x, max(0f, drag.y + dy))
                }
            })
        val displacement = max(0f, drag.y / density.density)
        val veil = opening.value * chiefCloseDistance(seconds) * max(0f, 1f - displacement / 500f)
        val controls = chrome && !closing && opening.value >= .99f && drag == Offset.Zero
        Box(Modifier.fillMaxSize().testTag("chief.media.viewer")
            .onGloballyPositioned { page = Rect(it.positionOnScreen(), it.size.toSize()) }
            .background(Color.Black.copy(alpha = veil.coerceIn(0f, 1f))).then(gestures),
            contentAlignment = Alignment.Center) {
            if (!page.isEmpty) {
                // Only this inner layer moves. Its texture and poster share the same clip.
                val distance = opening.value * chiefCloseDistance(seconds)
                val sizeShare = opening.value * chiefCloseSize(seconds)
                val shrink = max(.5f, 1f - displacement / 1320f)
                val center = (anchor.center - page.center) * (1f - distance) +
                    (drag + pan) * distance + speed * (seconds * exp(-19.4f * seconds))
                val width = max(1f, anchor.width + (fitWidth * zoom * shrink - anchor.width) * sizeShare)
                val height = max(1f, anchor.height + (fitHeight * zoom * shrink - anchor.height) * sizeShare)
                val radius = (18f * (1f - distance)).dp
                Box(Modifier.requiredSize(with(density) { fitWidth.toDp() }, with(density) { fitHeight.toDp() })
                    .graphicsLayer {
                        translationX = center.x
                        translationY = center.y
                        scaleX = width / fitWidth
                        scaleY = height / fitHeight
                    }.clip(RoundedCornerShape(radius)).testTag("chief.media.flight")) {
                    if (picture != null) Image(picture.asImageBitmap(), file.name, Modifier.fillMaxSize(),
                        contentScale = ContentScale.Crop)
                    if (video && !failed) key(attempt) {
                        ChiefMediaVideo(uri, file.name, Modifier.fillMaxSize(), controls) { failed = true }
                    } else if (!video && picture == null && !failed) ChiefLoadingTile()
                }
            }
            if (failed && !closing) Button(onClick = { failed = false; attempt++ }) {
                Text("Couldn’t open attachment. Retry")
            }
            if (controls) {
                Row(Modifier.fillMaxWidth().align(Alignment.TopCenter).safeDrawingPadding().padding(12.dp),
                    horizontalArrangement = Arrangement.SpaceBetween) {
                    IconButton({ closing = true }, Modifier.testTag("artifact.close")
                        .background(Color.Black.copy(alpha = .55f), CircleShape)) {
                        Icon(Icons.Outlined.Close, "Close", tint = Color.White)
                    }
                    IconButton({
                        val share = Intent(Intent.ACTION_SEND).apply {
                            type = file.mime ?: if (video) "video/*" else "image/*"
                            putExtra(Intent.EXTRA_STREAM, uri)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                        runCatching { context.startActivity(Intent.createChooser(share, null)) }
                    }, Modifier.background(Color.Black.copy(alpha = .55f), CircleShape)) {
                        Icon(Icons.Outlined.Share, "Share", tint = Color.White)
                    }
                }
            }
        }
    }
}

// Same physical parameters as ConversationPhotoFlight. Center settles critically,
// while the media's size passes its destination and settles back onto the tile.
internal fun chiefCloseDistance(seconds: Float): Float {
    val phase = 19.4f * seconds
    return (1f + phase) * exp(-phase)
}

internal fun chiefCloseSize(seconds: Float): Float {
    val phase = 10.259f * seconds
    return exp(-8.775f * seconds) * (cos(phase) + .12428f * sin(phase))
}

internal fun chiefDismissMedia(downDp: Float, velocityDp: Float) =
    downDp > 120f || (downDp > 30f && velocityDp > 900f)
