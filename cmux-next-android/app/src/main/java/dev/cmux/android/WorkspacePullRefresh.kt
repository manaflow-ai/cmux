package dev.cmux.android

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import kotlin.math.ceil
import kotlin.math.exp

internal data class WorkspacePullFrame(
    val gap: Float = 0f,
    val ticks: Int = 0,
    val spin: Int = 0,
) {
    val diameter: Float get() = minOf(gap * .5f, 30f)
    val centerY: Float get() = minOf(30f, gap * .5f)
}

/** Matches the timing and scale of CmuxMobileDesign.ListPullToRefresh.
 * The list and its reader remain mounted as the slot settles and closes.
 * A refresh that outlives the wheel continues in the session. */
internal class WorkspacePull {
    private var distance = 0f
    private var closingAt: Long? = null
    var frame by mutableStateOf(WorkspacePullFrame())
        private set
    var armed by mutableStateOf(false)
        private set
    var released by mutableStateOf(false)
        private set

    fun drag(delta: Float, refresh: () -> Unit): Float {
        if (released || !delta.isFinite()) return 0f
        val old = distance
        distance = (old + delta).coerceIn(if (armed) 60f else 0f, 256f)
        if (!armed && distance >= 186f) {
            armed = true
            refresh()
        }
        val ticks = if (armed) 8 else ceil((distance - 12f) * 8f / 138f).toInt().coerceIn(0, 8)
        frame = WorkspacePullFrame(distance, ticks)
        return distance - old
    }

    fun release(search: () -> Unit) {
        if (released) return
        if (armed) released = true
        else {
            if (distance >= 56f) search()
            reset()
        }
    }

    fun accessibleRefresh(refresh: () -> Unit): Boolean {
        if (armed || released || distance > 0f) return false
        drag(186f, refresh)
        distance = 60f
        frame = WorkspacePullFrame(distance, 8)
        release {}
        return true
    }

    fun advance(elapsedMs: Long, loading: Boolean) {
        if (!released) return
        if (closingAt == null && elapsedMs >= 700L && !loading) closingAt = elapsedMs.coerceAtMost(2000L)
        val close = closingAt ?: 2000L
        val slot = if (elapsedMs >= close) {
            val t = ((elapsedMs - close) / 280f).coerceIn(0f, 1f)
            if (t >= 1f) return reset()
            60f * (1f - t * t * (3f - 2f * t))
        } else {
            // Critically damped spring, 90% of the way to the slot at 260 ms.
            val time = elapsedMs.coerceAtLeast(0) * .015f
            60f + (distance - 60f) * (1f + time) * exp(-time)
        }
        frame = WorkspacePullFrame(slot, 8, ((elapsedMs / 90L) % 8L).toInt())
    }

    private fun reset() {
        armed = false
        released = false
        distance = 0f
        closingAt = null
        frame = WorkspacePullFrame()
    }
}

@Composable
internal fun WorkspacePullRefresh(
    modifier: Modifier,
    state: LazyListState,
    loading: Boolean,
    onRefresh: () -> Unit,
    onRevealSearch: () -> Unit,
    content: @Composable BoxScope.() -> Unit,
) {
    val pull = remember(state) { WorkspacePull() }
    val density = LocalDensity.current.density
    val haptics = LocalHapticFeedback.current
    val prefs = LocalPrefs.current
    val refresh by rememberUpdatedState(onRefresh)
    val search by rememberUpdatedState(onRevealSearch)
    val reading by rememberUpdatedState(loading)
    val connection = remember(state, density, haptics, prefs) {
        object : NestedScrollConnection {
            private fun move(delta: Float): Offset {
                val consumed = pull.drag(delta / density) {
                    if (prefs.getBoolean("haptics", true)) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                    refresh()
                }
                return Offset(0f, consumed * density)
            }
            override fun onPreScroll(available: Offset, source: NestedScrollSource) =
                if (source == NestedScrollSource.UserInput && available.y < 0f && pull.frame.gap > 0)
                    move(available.y) else Offset.Zero
            override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource) =
                if (source == NestedScrollSource.UserInput && available.y > 0f && !state.canScrollBackward)
                    move(available.y) else Offset.Zero
            override suspend fun onPreFling(available: Velocity): Velocity {
                if (pull.frame.gap == 0f || pull.released) return Velocity.Zero
                pull.release(search)
                return Velocity(0f, available.y)
            }
        }
    }
    LaunchedEffect(state) {
        snapshotFlow { state.isScrollInProgress }.collect { scrolling ->
            if (!scrolling && pull.frame.gap > 0f && !pull.released) pull.release(search)
        }
    }
    LaunchedEffect(pull.released) {
        if (!pull.released) return@LaunchedEffect
        val start = withFrameNanos { it }
        while (pull.released) withFrameNanos { now -> pull.advance((now - start) / 1_000_000L, reading) }
    }
    val frame = pull.frame
    Box(modifier.nestedScroll(connection).semantics {
        customActions = listOf(CustomAccessibilityAction("Refresh") { pull.accessibleRefresh(refresh) })
    }) {
        Box(Modifier.fillMaxSize().padding(top = frame.gap.dp), content = content)
        if (frame.gap > 0f) {
            Box(Modifier.fillMaxWidth().height(frame.gap.dp).clipToBounds().testTag("workspaces.refresh.slot")) {
                if (frame.ticks > 0) {
                    val ink = MaterialTheme.colorScheme.onSurfaceVariant
                    Canvas(Modifier.align(Alignment.TopCenter).offset(y = (frame.centerY - frame.diameter / 2).dp)
                        .size(frame.diameter.dp).testTag("workspaces.refresh.wheel")
                        .semantics { if (pull.armed) contentDescription = "Refreshing workspaces" }) {
                        // No backing surface. Only the eight rounded ticks are painted.
                        for (index in 0 until frame.ticks) {
                            val age = (frame.spin - index + 8) % 8
                            rotate(45f * index) {
                                drawLine(ink.copy(alpha = if (pull.armed) 1f - age * .1f else .7f),
                                    Offset(center.x, size.height * .08f), Offset(center.x, size.height * .25f),
                                    strokeWidth = size.width * .115f, cap = StrokeCap.Round)
                            }
                        }
                    }
                }
            }
        }
    }
}
