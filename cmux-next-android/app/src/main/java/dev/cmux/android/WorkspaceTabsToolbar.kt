package dev.cmux.android

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.layout
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

internal fun workspaceTabIcon(kind: String): ImageVector = when (kind) {
    "agent" -> Icons.Default.AutoAwesome
    "agent-choice" -> Icons.Default.Tune
    "browser" -> Icons.Default.Language
    "stream-browser" -> Icons.Default.DesktopWindows
    "simulator" -> Icons.Default.PhoneIphone
    "screen-sharing" -> Icons.Default.ScreenShare
    "terminal-chat" -> Icons.Default.Forum
    else -> Icons.Default.Terminal
}

/** CmuxTabsKit StripPaging.chipMaxWidth reserves a 10-point gap and a
 * 36-point peek on each side, with a 200-point upper bound on wide displays. */
internal fun workspaceStripChipMax(viewport: Float) = (viewport - 2f * (10f + 36f)).coerceIn(60f, 200f)

/** Hold the New Tab label outside the rail until its *entire* measured text
 * clears the soft trailing edge. The plus remains independently tappable. */
internal fun newTabTitleOpacity(travel: Float, width: Float, railWidth: Float): Float {
    if (width <= 0f || railWidth < width + 40f) return 0f
    return ((-travel - width - 5f) / 9f).coerceIn(0f, 1f)
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun TabBarButton(
    label: String, icon: ImageVector, onClick: () -> Unit, onHold: (() -> Unit)? = null,
) {
    val colors = MaterialTheme.colorScheme
    Box(
        Modifier.size(48.dp).clip(CircleShape)
            .combinedClickable(
                role = Role.Button,
                onClick = onClick,
                onLongClickLabel = if (onHold == null) null else "Tab history",
                onLongClick = onHold,
            ).padding(2.dp).background(colors.surface, CircleShape)
            .border(1.dp, colors.onBackground.copy(alpha = .09f), CircleShape),
        contentAlignment = Alignment.Center,
    ) {
        when (icon) {
            Icons.Default.FilterNone -> {
                // Overlapping rounded windows, both outlines visible as in the tab button.
                Canvas(Modifier.size(23.dp).semantics { contentDescription = label }) {
                    val side = size.width
                    val stroke = Stroke(width = side * .08f)
                    val radius = CornerRadius(side * .09f)
                    val square = Size(side * .68f, side * .68f)
                    drawRoundRect(colors.onBackground, Offset(side * .04f, side * .04f), square, radius, style = stroke)
                    drawRoundRect(colors.surface, Offset(side * .28f, side * .28f), square, radius)
                    drawRoundRect(colors.onBackground, Offset(side * .28f, side * .28f), square, radius, style = stroke)
                }
            }
            // The visible chevron occupies just over half the Material icon's viewport.
            Icons.Default.ChevronLeft -> Icon(icon, label, Modifier.size(36.dp), tint = colors.onBackground)
            else -> Icon(icon, label, Modifier.size(23.dp), tint = colors.onBackground)
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun WorkspaceTabToolbar(
    workspace: WsItem,
    selected: WsTab,
    index: Int,
    onBack: () -> Unit,
    onSelect: (WsTab) -> Unit,
    onMenu: (WsTab) -> Unit,
    toggleList: WorkspaceListToggle?,
    onHistory: () -> Unit,
    onDock: (WsTab?) -> Unit = {},
    onOverview: () -> Unit,
    onNew: () -> Unit,
    drawerOpen: Boolean,
) {
    val colors = MaterialTheme.colorScheme
    val prefs = LocalPrefs.current
    val horizontal = prefs.getBoolean("horizontalTabs", true)
    val style = prefs.getString("devswitch.tabs.history", "dock")
    val allowNew = prefs.getString("devswitch.tabs.newTabMenu", "on") != "off"
    val tabs = workspace.tabs
    val feedback = LocalHapticFeedback.current
    var travel by remember(selected.id) { mutableFloatStateOf(0f) }
    var hovering by remember(selected.id) { mutableStateOf<Int?>(null) }
    Row(
        // Keep the page and terminal grid at the same size. The open drawer
        // owns navigation, including after resuming the activity. Do not place
        // its underlying controls, so they cannot draw or receive input.
        Modifier.fillMaxWidth().background(colors.background).layout { measurable, constraints ->
            val bar = measurable.measure(constraints)
            layout(bar.width, bar.height) {
                if (!drawerOpen) bar.placeRelative(0, 0)
            }
        }.padding(horizontal = if (horizontal) 14.dp else 10.dp, vertical = 6.dp)
            .testTag("workspace.tabs.toolbar"),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (toggleList != null) {
            TabBarButton(toggleList.label, Icons.Default.ViewSidebar, toggleList.toggle, onHistory)
        } else {
            TabBarButton("Back", Icons.Default.ChevronLeft, onBack, onHistory)
        }
        if (!horizontal && style == "split") {
            IconButton(onClick = onHistory, modifier = Modifier.width(32.dp)) {
                Icon(Icons.Default.History, "Tab history", tint = colors.onBackground)
            }
        }
        WorkspaceSwipeArea(
            selected, index, tabs, horizontal, onSelect, onBack,
            modifier = Modifier.weight(1f).height(50.dp).padding(horizontal = if (horizontal) 8.dp else 0.dp),
            onNew = if (horizontal && allowNew) onNew else null,
            rail = true,
            onTravel = { travel = it },
            onHover = { target ->
                if (target != hovering && target != null && prefs.getBoolean("haptics", true)) {
                    feedback.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                }
                if (prefs.getString("devswitch.tabs.quickSlide", "dock") == "dock") {
                    onDock(target?.let { tabs.getOrNull(it) })
                }
                hovering = target
            },
            onDrop = onOverview,
        ) {
            BoxWithConstraints(Modifier.fillMaxSize()) {
                val hoverIndex = hovering
                if (hoverIndex != null) {
                    val hover = tabs.getOrNull(hoverIndex)
                    Column(
                        modifier = Modifier.fillMaxSize().background(colors.surface, CircleShape)
                            .padding(horizontal = 15.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.Center,
                    ) {
                        Text(hover?.title ?: "New Tab", fontSize = 14.sp, maxLines = 1,
                            fontWeight = FontWeight.SemiBold, overflow = TextOverflow.Ellipsis)
                        Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                            val range = maxOf(0, hoverIndex - 4)..minOf(tabs.size, hoverIndex + 4)
                            range.forEach { i ->
                                val current = i == hoverIndex
                                val icon = tabs.getOrNull(i)?.let { workspaceTabIcon(it.kind) } ?: Icons.Default.Add
                                Icon(icon, null, Modifier.size(if (current) 16.dp else 12.dp),
                                    tint = if (current) colors.primary else colors.onSurfaceVariant)
                            }
                        }
                    }
                    return@BoxWithConstraints
                }
                val compact = maxWidth < 164.dp
                val chipMax = when {
                    compact -> (maxWidth - 54.dp).coerceAtLeast(44.dp)
                    horizontal -> workspaceStripChipMax(maxWidth.value).dp
                    else -> (maxWidth - 86.dp).coerceIn(44.dp, 280.dp)
                }
                val measurer = rememberTextMeasurer()
                val density = LocalDensity.current
                val chipStyle = LocalTextStyle.current.copy(fontSize = 15.sp, fontWeight = FontWeight.Medium)
                val title = selected.title.ifEmpty { "Untitled" }
                // Standard 16-point inset plus half of ChipMetrics.slack per side.
                val chipInset = if (compact || chipMax < 112.dp) 9.dp else 18.dp
                val iconWidth = when {
                    chipMax <= 78.dp -> 0.dp
                    selected.kind == "terminal" && !selected.pinned -> 20.dp
                    else -> 17.dp
                }
                val chipWidth = remember(measurer, density, title, chipStyle, chipInset, iconWidth, chipMax) {
                    val textWidth = with(density) { measurer.measure(title, chipStyle, maxLines = 1).size.width.toDp() }
                    val iconSpace = if (iconWidth > 0.dp) iconWidth + 7.dp else 0.dp
                    minOf(chipMax, chipInset * 2 + iconSpace + textWidth)
                }
                val sideRoom = (maxWidth - chipWidth) / 2
                if (horizontal && !compact) {
                    tabs.getOrNull(index - 1)?.let { prior ->
                        // Measure and tail-truncate the whole neighbor first. Then clip its
                        // trailing portion at the edge of the strip, never split a grapheme.
                        val peek = (sideRoom - 10.dp).coerceAtLeast(36.dp)
                        Box(
                            Modifier.align(Alignment.CenterStart).width(peek).fillMaxHeight()
                                .clipToBounds().clickable(role = Role.Button) { onSelect(prior) }
                                .semantics { contentDescription = "Previous tab, ${prior.title}" }
                                .drawWithContent {
                                    drawContent()
                                    val fade = minOf(30.dp.toPx(), size.width / 2)
                                    val leading = layoutDirection == LayoutDirection.Ltr
                                    val brush = if (leading) {
                                        Brush.horizontalGradient(listOf(colors.background, Color.Transparent), endX = fade)
                                    } else {
                                        Brush.horizontalGradient(listOf(Color.Transparent, colors.background),
                                            startX = size.width - fade)
                                    }
                                    drawRect(brush)
                                },
                            contentAlignment = Alignment.CenterEnd,
                        ) {
                            Text(prior.title.ifEmpty { "Untitled" }, style = chipStyle, maxLines = 1,
                                overflow = TextOverflow.Ellipsis, color = colors.onSurfaceVariant.copy(alpha = .55f),
                                modifier = Modifier.padding(end = minOf(16.dp, peek / 4))
                                    .wrapContentWidth(Alignment.End, unbounded = true)
                                    .widthIn(max = (chipMax - 60.dp).coerceAtLeast(24.dp))
                                    .clearAndSetSemantics {})
                            if (prior.pane != selected.pane) {
                                VerticalDivider(Modifier.height(20.dp).padding(end = 4.dp))
                            }
                        }
                    }
                }
                Row(
                    Modifier.align(Alignment.Center).widthIn(max = chipMax).heightIn(min = 42.dp)
                        .clip(CircleShape).background(colors.surface)
                        .border(1.dp, colors.onBackground.copy(.1f), CircleShape)
                        .combinedClickable(
                            onClick = { onMenu(selected) },
                            onLongClick = if (style == "address") onHistory else ({ onMenu(selected) }),
                            onLongClickLabel = if (style == "address") "Tab history" else "Tab actions",
                        ).semantics {
                            this.selected = true
                            stateDescription = "Tab ${index + 1} of ${tabs.size}"
                        }.testTag("workspace.tabs.active")
                        .padding(horizontal = chipInset),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(7.dp),
                ) {
                    if (iconWidth > 0.dp) Icon(
                        if (selected.pinned) Icons.Default.PushPin else workspaceTabIcon(selected.kind),
                        null, Modifier.size(iconWidth), tint = colors.onBackground.copy(alpha = .75f),
                    )
                    Text(title, color = colors.onBackground, style = chipStyle,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                if (horizontal && !compact && sideRoom >= 80.dp) {
                    tabs.getOrNull(index + 1)?.let { next ->
                        IconButton(onClick = { onSelect(next) },
                            modifier = Modifier.align(Alignment.CenterEnd).padding(end = 39.dp).width(30.dp)) {
                            Icon(workspaceTabIcon(next.kind), "Next tab, " + next.title,
                                Modifier.size(15.dp), tint = colors.onSurfaceVariant)
                        }
                    }
                }
                val last = index == tabs.lastIndex && horizontal && allowNew
                val titleStyle = MaterialTheme.typography.labelLarge
                val titleWidth = remember(measurer, density, titleStyle) {
                    with(density) { measurer.measure("New Tab", titleStyle).size.width.toDp().value }
                }
                val opacity = if (last) newTabTitleOpacity(travel, titleWidth, maxWidth.value) else 0f
                // The rail itself translates. Hold the plus when another tab moves into
                // view, and bring the label in with the last chip on a forward drag.
                Row(
                    Modifier.align(Alignment.CenterStart)
                        .offset(x = maxWidth - 40.dp - (if (last && travel < 0) 0.dp else travel.dp))
                        .wrapContentWidth(Alignment.Start, unbounded = true)
                        .height(44.dp).clip(CircleShape).background(colors.background)
                        .clickable(role = Role.Button, onClick = onNew).testTag("workspace.tabs.plus"),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Box(Modifier.width(40.dp), contentAlignment = Alignment.Center) {
                        Icon(Icons.Default.Add, "New tab", Modifier.size(23.dp), tint = colors.onBackground)
                    }
                    if (opacity > 0f) Text("New Tab", Modifier.alpha(opacity), style = titleStyle,
                        color = colors.onBackground, softWrap = false, maxLines = 1)
                }
            }
        }
        Box {
            TabBarButton("Tab overview", Icons.Default.FilterNone, onOverview, onHistory)
            if (tabs.any { it.unread && it.id != selected.id }) {
                Box(Modifier.align(Alignment.TopEnd).padding(4.dp)
                    .size(8.dp).background(colors.primary, CircleShape))
            }
        }
    }
}
