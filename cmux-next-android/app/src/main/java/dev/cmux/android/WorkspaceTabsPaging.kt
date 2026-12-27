package dev.cmux.android

import androidx.activity.compose.LocalOnBackPressedDispatcherOwner
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.spring
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import kotlin.math.abs
import kotlin.math.sign
import kotlin.math.roundToInt

// The Mac picker participates in workspace paging. A remote desktop owns the same drag.
internal val LocalDesktopPickerVisible = compositionLocalOf<MutableState<Boolean>?> { null }

// Read this at the start of the drag, before the pager consumes a move.
// An AndroidView can receive DOWN and then CANCEL when the pager wins.
internal class WorkspacePanOwner {
    var area: LayoutCoordinates? = null
    var keepsDrag: ((origin: Offset, dx: Float, leadingEdge: Boolean) -> Boolean)? = null
}
internal val LocalWorkspacePanOwner = compositionLocalOf<WorkspacePanOwner?> { null }

/** Touch ownership, page travel and release match CmuxTabsKit ContentPaging, in dp. */
internal object WorkspaceSwipe {
    fun keepsDrag(kind: String, fromBottom: Float, desktopPickerVisible: Boolean = false): Boolean {
        val accessory = when (kind) {
            "browser", "stream-browser" -> fromBottom <= 62f
            else -> false
        }
        // The terminal hit-tests its actual key row and editor. Its composer
        // can grow to several lines or be hidden entirely.
        if (kind == "simulator") return true
        if (kind == "screen-sharing" && !desktopPickerVisible) return true
        return !WorkspaceContentPaging.allows(kind, accessory, inKeptRegion = false)
    }

    fun offset(dx: Float, index: Int, count: Int, width: Float): Float {
        if (width <= 0 || dx == 0f) return 0f
        if (index - dx.sign.toInt() in 0 until count) return dx.coerceIn(-width, width)
        return dx.sign * (1f - 1f / (abs(dx) * .55f / width + 1f)) * width
    }

    fun scrubIndex(x: Float, width: Float, count: Int): Int {
        if (width <= 0f || count <= 0) return 0
        return (x / width * count).toInt().coerceIn(0, count - 1)
    }

    fun target(dx: Float, velocity: Float, index: Int, count: Int, width: Float, rail: Boolean): Int {
        if (index !in 0 until count || width <= 0 || dx == 0f) return index
        val turn = when {
            rail && abs(velocity) > 220f -> velocity.sign.toInt()
            !rail && abs(velocity) >= 300f -> if (velocity.sign == dx.sign) dx.sign.toInt() else 0
            abs(dx) >= width * .5f -> dx.sign.toInt()
            else -> 0
        }
        return (index - turn).coerceIn(0, count - 1)
    }
}

@Composable
internal fun WorkspaceSwipeArea(
    tab: WsTab,
    index: Int,
    tabs: List<WsTab>,
    enabled: Boolean,
    onSelect: (WsTab) -> Unit,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
    onNew: (() -> Unit)? = null,
    rail: Boolean = false,
    onHover: ((Int?) -> Unit)? = null,
    onTravel: ((Float) -> Unit)? = null,
    onDrop: (() -> Unit)? = null,
    body: @Composable () -> Unit,
) {
    val rtl = LocalLayoutDirection.current == LayoutDirection.Rtl
    val prefs = LocalPrefs.current
    val quick = if (rail) prefs.getString("devswitch.tabs.quickSlide", "dock") else "off"
    val bottom = prefs.getString("devswitch.shell.toolbarPlacement", "top") == "bottom"
    val hover by rememberUpdatedState(onHover)
    val railTravel by rememberUpdatedState(onTravel)
    val drop by rememberUpdatedState(onDrop)
    val select by rememberUpdatedState(onSelect)
    val back by rememberUpdatedState(onBack)
    val dispatcher by rememberUpdatedState(LocalOnBackPressedDispatcherOwner.current?.onBackPressedDispatcher)
    val newTab by rememberUpdatedState(onNew)
    val pages by rememberUpdatedState(tabs)
    var travel by remember(tab.id, index) { mutableFloatStateOf(0f) }
    val shift by animateFloatAsState(
        travel, animationSpec = if (travel != 0f) snap() else spring(stiffness = 620f), label = "Tab swipe"
    )
    val picker = remember(tab.id) { mutableStateOf(false) }
    val panOwner = remember(tab.id) { WorkspacePanOwner() }
    val gesture = Modifier.pointerInput(index, tab.id, tabs.size, rtl, enabled, rail, quick, bottom, onNew != null, picker.value) {
        val count = tabs.size + if (onNew != null) 1 else 0
        val sign = if (rtl) -1f else 1f
        val width = if (rail) minOf(size.width.toFloat(), 145.dp.toPx()) else size.width.toFloat()
        try {
            awaitEachGesture {
                val down = awaitFirstDown(requireUnconsumed = false)
                val origin = panOwner.area?.takeIf { it.isAttached }?.localToRoot(down.position)
                val keepsDrag = panOwner.keepsDrag
                val fromBottom = (size.height - down.position.y) / density
                val leading = if (rtl) size.width - down.position.x else down.position.x
                val edge = !rail && leading <= 20.dp.toPx()
                if ((!edge && !enabled) || (!edge && !rail && WorkspaceSwipe.keepsDrag(tab.kind, fromBottom, picker.value))) {
                    return@awaitEachGesture
                }
                val velocity = VelocityTracker()
                velocity.addPosition(down.uptimeMillis, down.position)
                var started = false
                var dx = 0f
                var scrubbing = false
                var pick = index
                try {
                    while (true) {
                        // Let a nested scroller (code, tables, terminal keys) claim a
                        // non-edge drag before the workspace pager starts moving.
                        val pass = if (edge || rail || keepsDrag != null) PointerEventPass.Initial else PointerEventPass.Main
                        val changes = awaitPointerEvent(pass).changes
                        val point = changes.singleOrNull { it.id == down.id } ?: break
                        if (changes.size > 1 || point.isConsumed) break
                        val delta = point.position - down.position
                        velocity.addPosition(point.uptimeMillis, point.position)
                        if (!point.pressed) {
                            if (!started) break
                            val speed = sign * velocity.calculateVelocity().x / density
                            if (scrubbing) {
                                if (quick == "drop") drop?.invoke()
                                else if (pick == pages.size) newTab?.invoke()
                                else if (pick != index) pages.getOrNull(pick)?.let(select)
                            } else if (edge) {
                                val downX = down.position.x / density
                                val downY = down.position.y / density
                                val pointX = point.position.x / density
                                val pointY = point.position.y / density
                                if (WorkspaceEdgeBackSwipe.shouldBegin(
                                        downX, downY, pointX, pointY, size.width / density,
                                        rightToLeft = rtl, canPop = true,
                                    ) && (dx >= width * .35f || speed >= 300f)
                                ) {
                                    // Honor page handlers such as web history before exiting.
                                    dispatcher?.onBackPressed() ?: back()
                                }
                            } else {
                                val target = if (quick == "fling" && rail && abs(speed) > 850f) {
                                    (index - (speed / 580f).roundToInt()).coerceIn(0, count - 1)
                                } else WorkspaceSwipe.target(dx, speed, index, count, width, rail)
                                if (target == pages.size) newTab?.invoke()
                                else if (target != index) pages.getOrNull(target)?.let(select)
                            }
                            break
                        }
                        if (!started) {
                            if (point.uptimeMillis - down.uptimeMillis > 350L) break
                            if (delta.getDistance() < viewConfiguration.touchSlop) continue
                            if (abs(delta.x) <= abs(delta.y)) {
                                val away = if (bottom) -delta.y else delta.y
                                if (!rail || away <= 0 || quick == "off" || quick == "fling") break
                                scrubbing = true
                            }
                            if (edge && delta.x * sign <= 0) break
                            if (!rail && origin != null && keepsDrag?.invoke(origin, delta.x, edge) == true) break
                            started = true
                        }
                        point.consume()
                        dx = delta.x * sign
                        if (scrubbing) {
                            val x = if (rtl) size.width - point.position.x else point.position.x
                            pick = WorkspaceSwipe.scrubIndex(x, size.width.toFloat(), count)
                            hover?.invoke(pick)
                            continue
                        }
                        travel = sign * when {
                            edge -> dx.coerceIn(0f, width)
                            rail -> dx.coerceIn(if (index == count - 1) 0f else -width, if (index == 0) 0f else width)
                            else -> WorkspaceSwipe.offset(dx, index, count, width)
                        }
                        railTravel?.invoke(travel * sign / density)
                    }
                } finally {
                    if (scrubbing) hover?.invoke(null)
                    travel = 0f
                    railTravel?.invoke(0f)
                }
            }
        } finally {
            travel = 0f
        }
    }
    val accessible = Modifier.semantics {
        customActions = buildList {
            tabs.getOrNull(index - 1)?.let { add(CustomAccessibilityAction("Previous tab") { select(it); true }) }
            tabs.getOrNull(index + 1)?.let { add(CustomAccessibilityAction("Next tab") { select(it); true }) }
        }
    }
    Box(modifier.clipToBounds().onGloballyPositioned { panOwner.area = it }.then(gesture).then(accessible)) {
        Box(Modifier.fillMaxSize().graphicsLayer { translationX = shift }) {
            CompositionLocalProvider(
                LocalDesktopPickerVisible provides picker,
                LocalWorkspacePanOwner provides panOwner,
            ) { body() }
        }
    }
}

/** Workspace-specific ownership rules shared by page and edge gestures. */
internal object WorkspaceContentPaging {
    fun allows(kind: String?, onAccessory: Boolean, inKeptRegion: Boolean): Boolean {
        if (inKeptRegion) return false
        return when (kind) {
            "browser", "stream-browser", "simulator" -> onAccessory
            "agent", "terminal", "terminal-chat", null -> true
            else -> true
        }
    }
    fun isSideways(dx: Float, dy: Float) = dx != 0f && abs(dx) > abs(dy)
    fun inLeadingEdge(x: Float, width: Float, rightToLeft: Boolean, reserve: Float = 20f) =
        (if (rightToLeft) width - x else x) <= reserve
    fun onBar(y: Float, height: Float, barInset: Float, barAtTop: Boolean) =
        if (barAtTop) y < barInset else y > height - barInset
    fun wasPress(heldSeconds: Float) = heldSeconds > .35f
    fun scrollerKeeps(offset: Float, minOffset: Float, maxOffset: Float, translation: Float): Boolean {
        if (maxOffset <= minOffset + .5f || translation == 0f) return false
        return if (translation < 0f) offset < maxOffset - .5f else offset > minOffset + .5f
    }
    fun accessibilityTarget(trailing: Boolean?, index: Int, count: Int): Int? {
        if (trailing == null || index !in 0 until count) return null
        val target = if (trailing) index + 1 else index - 1
        return target.takeIf { it in 0 until count }
    }
}
