package dev.cmux.android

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
            ).padding(3.dp).background(colors.surface, CircleShape)
            .border(1.dp, colors.onBackground.copy(alpha = .09f), CircleShape),
        contentAlignment = Alignment.Center,
    ) {
        Icon(icon, label, Modifier.size(23.dp), tint = colors.onBackground)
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
        }.padding(horizontal = 10.dp, vertical = 6.dp)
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
            modifier = Modifier.weight(1f).height(50.dp),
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
                val chipMax = (maxWidth - if (compact) 54.dp else 86.dp).coerceIn(44.dp, 280.dp)
                if (horizontal && !compact) {
                    tabs.getOrNull(index - 1)?.let { prior ->
                        Row(
                            Modifier.align(Alignment.CenterStart).width(41.dp).fillMaxHeight()
                                .clip(CircleShape).clickable { onSelect(prior) },
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            if (prior.pane != selected.pane) {
                                VerticalDivider(Modifier.height(20.dp).padding(end = 4.dp))
                            }
                            Text(prior.title.takeLast(6), fontSize = 14.sp, maxLines = 1,
                                color = colors.onSurfaceVariant.copy(.55f),
                                modifier = Modifier.semantics { contentDescription = "Previous tab, ${prior.title}" })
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
                        .padding(horizontal = if (compact) 9.dp else 15.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(7.dp),
                ) {
                    if (!compact || chipMax > 78.dp) Icon(
                        if (selected.pinned) Icons.Default.PushPin else workspaceTabIcon(selected.kind),
                        null, Modifier.size(15.dp), tint = colors.onBackground,
                    )
                    Text(selected.title, color = colors.onBackground, fontWeight = FontWeight.Medium,
                        fontSize = 15.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                if (horizontal && maxWidth >= 245.dp && selected.title.length <= 8) {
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
                val measurer = rememberTextMeasurer()
                val density = LocalDensity.current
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
                        Icon(Icons.Default.Add, "New tab", Modifier.size(21.dp), tint = colors.onBackground)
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
