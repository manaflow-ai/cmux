package dev.cmux.android

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

/** Keep the card from the lift mounted while its page replaces the previous one. */
internal class WorkspaceQuickDock {
    var hovering by mutableStateOf<String?>(null)
        private set
    var landing by mutableStateOf<String?>(null)
        private set

    fun hover(id: String?) {
        if (id != null) landing = null
        hovering = id
    }

    fun select(id: String) {
        landing = id.takeIf { hovering == id }
    }

    fun clear() {
        hovering = null
        landing = null
    }
}

@Composable
internal fun WorkspaceQuickSlideDeck(
    dock: WorkspaceQuickDock,
    tabs: List<WsTab>,
    previews: WorkspaceTabPreviews?,
    bottom: Boolean,
) {
    val id = dock.hovering ?: dock.landing ?: return
    val index = tabs.indexOfFirst { it.id == id }
    val item = tabs.getOrNull(index) ?: return
    val ink = MaterialTheme.colorScheme
    val style = TabPictureStyle(ink.background, ink.primary, LocalDensity.current.fontScale)
    val image = remember(id) { previews?.image(id, style) }
    val progress = remember(id) { Animatable(0f) }
    val landed = dock.landing == id
    LaunchedEffect(landed, id) {
        if (!landed) return@LaunchedEffect
        progress.animateTo(1f, tween((WorkspaceQuickSlideLanding.durationSeconds * 1000).toInt(), easing = LinearEasing))
        if (dock.landing == id) dock.clear()
    }
    BoxWithConstraints(Modifier.fillMaxSize().testTag("workspace.tabs.quickDock")) {
        val width = maxWidth.value
        val height = maxHeight.value
        if (width < 64f || height < 96f) return@BoxWithConstraints
        val p = WorkspaceQuickSlideLanding.timing(progress.value)
        val size = WorkspaceQuickSlideLanding.cardSize(width, height)
        val lens = WorkspaceQuickSlideFisheye.make(tabs.size, 12f, width - 24f)
        val focus = lens.track.center(index)
        val top = if (bottom) maxOf(8f, height - size.height - 76f) else 76f
        val end = if (bottom) height - 76f else height - 8f
        val from = WorkspaceQuickSlideLanding.dockedCard(focus, top, size, width, end, 1f)
        val frame = WorkspaceQuickSlideLanding.rect(from, WorkspaceQuickSlideRect(0f, 0f, width, height), p)
        val shape = RoundedCornerShape(WorkspaceQuickSlideLanding.radius(18f, 0f, p).dp)
        val opacity = 1f - WorkspaceQuickSlideLanding.smoothstep(if (image == null) .34f else .88f, 1f, p)
        Box(Modifier.fillMaxSize().background(ink.scrim.copy(alpha = .25f * (1f - p))))
        Box(Modifier.offset(x = frame.left.dp, y = frame.top.dp)
            .size(frame.width.dp, frame.height.dp).alpha(opacity)
            .shadow(10.dp, shape).clip(shape).background(ink.surface)) {
            if (image != null) {
                Image(image, null, Modifier.fillMaxSize(), contentScale = ContentScale.FillBounds)
            } else Column(Modifier.align(Alignment.Center).padding(12.dp),
                horizontalAlignment = Alignment.CenterHorizontally) {
                Icon(workspaceTabIcon(item.kind), null, Modifier.size(32.dp), tint = ink.primary)
                Text(item.title, maxLines = 2, overflow = TextOverflow.Ellipsis, color = ink.onSurface)
            }
        }
        if (!landed) {
            for ((i, tab) in tabs.withIndex()) {
                val (center, tile) = lens.item(i, focus)
                if (center < 0f || center > width) continue
                val middle = if (bottom) height - 38f else 38f
                Box(Modifier.offset(x = (center - tile / 2).dp, y = (middle - tile / 2).dp)
                    .size(tile.dp).clip(CircleShape).background(if (i == index) ink.primary else ink.surface),
                    contentAlignment = Alignment.Center) {
                    Icon(workspaceTabIcon(tab.kind), null, Modifier.size((tile * .58f).dp),
                        tint = if (i == index) ink.onPrimary else ink.onSurface)
                }
            }
        }
    }
}
