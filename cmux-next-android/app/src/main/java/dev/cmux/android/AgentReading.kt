package dev.cmux.android

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.launch

internal data class AgentReading(
    val foreground: Boolean,
    val visible: Boolean,
    val newest: Boolean,
    val online: Boolean,
    val sequence: Long,
) {
    fun through() = sequence.takeIf { foreground && visible && newest && online && sequence > 0 }
}

/** One in-flight call. Repeats of a refused sequence never keep requesting it. */
internal class AgentSeen {
    private var sent = 0L
    private var refused = 0
    suspend fun accept(reading: AgentReading, send: suspend (Long) -> Unit) {
        val seq = reading.through() ?: return
        if (seq <= sent || refused >= 3) return
        try {
            send(seq)
            sent = seq
            refused = 0
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: AgentRefusal) {
            sent = seq
            refused++
        } catch (_: Exception) {
            // A dropped link owes the read through this seq on a later visible attachment.
        }
    }
}

@Composable
internal fun AgentReadingEffect(remote: AgentSession?, list: LazyListState, obscured: Boolean) {
    if (remote == null) return
    val lifecycle = LocalView.current.findViewTreeLifecycleOwner()?.lifecycle ?: return
    var resumed by remember(lifecycle) { mutableStateOf(lifecycle.currentState == Lifecycle.State.RESUMED) }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, _ -> resumed = lifecycle.currentState == Lifecycle.State.RESUMED }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    val window = LocalWindowInfo.current
    val visible by rememberUpdatedState(LocalWorkspaceTabVisible.current && !obscured)
    LaunchedEffect(remote, remote.sessionId) {
        val seen = AgentSeen()
        snapshotFlow {
            val newest = !list.canScrollBackward && list.layoutInfo.visibleItemsInfo.any { it.index == 0 }
            AgentReading(resumed && window.isWindowFocused, visible, newest, remote.online, remote.through)
        }.conflate().collect { reading -> seen.accept(reading, remote::markSeen) }
    }
}

internal data class AgentScrollGuide(val fraction: Float, val extent: Float) {
    companion object {
        /** The first visible position counts up from the newest row in a reversed transcript. */
        fun forRows(total: Int, showing: Int, newest: Int, clipped: Float): AgentScrollGuide {
            if (total <= 0 || showing >= total) return AgentScrollGuide(1f, 1f)
            val range = (total - showing).coerceAtLeast(1)
            val progress = ((newest + clipped.coerceIn(0f, 1f)) / range).coerceIn(0f, 1f)
            return AgentScrollGuide(1f - progress, showing.coerceAtLeast(1).toFloat() / total)
        }
    }
}

internal fun agentSeekIndex(count: Int, fraction: Float) =
    ((1f - fraction.coerceIn(0f, 1f)) * (count - 1).coerceAtLeast(0)).toInt()

/** The guide lives inside the transcript viewport. The composer and inset changes resize it together. */
@Composable
internal fun AgentScrollIndicator(list: LazyListState, count: Int, modifier: Modifier) {
    val scope = rememberCoroutineScope()
    val color = MaterialTheme.colorScheme.onSurfaceVariant
    var dragging by remember { mutableStateOf(false) }
    Canvas(
        modifier.testTag("agent.indicator").pointerInput(list, count) {
            detectVerticalDragGestures(
                onDragStart = { dragging = true },
                onDragCancel = { dragging = false },
                onDragEnd = { dragging = false },
            ) { change, _ ->
                val fraction = change.position.y / size.height.coerceAtLeast(1)
                scope.launch { list.scrollToItem(agentSeekIndex(count, fraction)) }
            }
        },
    ) {
        if (!list.canScrollForward && !list.canScrollBackward) return@Canvas
        val items = list.layoutInfo.visibleItemsInfo
        val first = items.firstOrNull { it.index == list.firstVisibleItemIndex } ?: return@Canvas
        val visible = items.count { it.index < count }.coerceAtLeast(1)
        val guide = AgentScrollGuide.forRows(count, visible, first.index,
            list.firstVisibleItemScrollOffset.toFloat() / first.size.coerceAtLeast(1))
        val thumb = (size.height * guide.extent).coerceAtLeast(24.dp.toPx()).coerceAtMost(size.height)
        val fraction = when {
            !list.canScrollForward -> 0f
            !list.canScrollBackward -> 1f
            else -> guide.fraction
        }
        val width = if (dragging) 6.dp.toPx() else 3.dp.toPx()
        drawRoundRect(
            color = color.copy(alpha = if (dragging || list.isScrollInProgress) .64f else .28f),
            topLeft = Offset(size.width - width - 2.dp.toPx(), (size.height - thumb) * fraction),
            size = Size(width, thumb), cornerRadius = CornerRadius(width / 2),
        )
    }
}
