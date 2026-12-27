package dev.cmux.android

import androidx.compose.ui.res.stringResource

import androidx.activity.compose.BackHandler
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInParent
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.roundToInt
import kotlinx.coroutines.launch

private fun folderTitle(path: String): String = when (path) {
    "~" -> "Home"
    "/" -> path
    else -> path.trimEnd('/').substringAfterLast('/')
}

internal fun workspaceOpenFolders(rows: List<WsItem>): Sequence<String> =
    rows.asSequence().filterNot { it.offline || it.isHome || it.folder.isBlank() }
        .sortedByDescending { it.lastActivityAt }.map { it.folder }.distinct()

internal fun workspaceRecentFolders(rows: List<WsItem>, used: List<String> = emptyList()): List<String> =
    (used.asSequence().filter(::workspaceHistoryPath) + workspaceOpenFolders(rows))
        .distinct().take(RECENT_FOLDERS).toList()

// SwiftUI spring response 0.32 s / 0.30 s with unit mass, k = (2π / response)².
private const val OPEN_STIFFNESS = 386f
private const val CLOSE_STIFFNESS = 439f

/** The panel stays in the list's coordinate space, including the sidebar on
 * wide windows. Only the options scroll. The separate action retains a single
 * independent target even while the panel is growing. */
@Composable
internal fun WorkspaceComposePanel(
    mac: WsMac,
    members: List<WsItem>,
    macs: List<WsMac>,
    browse: Boolean,
    dismiss: () -> Unit,
    go: (String) -> Unit,
    act: (String, String) -> Unit,
    createAgentOn: ((String, String) -> Unit)?,
) {
    val source = workspaceSource()
    val prefs = LocalPrefs.current
    val trioProviders = rememberAgentTrioProviders(mac.id, LocalDemo.current, LocalLive.current)
    val history = source.history.state.folders
    val used = history[mac.id].orEmpty()
    val recents = remember(members, used) { workspaceRecentFolders(members, used) }
    val destinations = remember(mac, macs, source.rows, recents, history, createAgentOn != null) {
        val byMac = source.rows.groupBy { it.macId }
        macs.sortedByDescending { it.id == mac.id }.mapNotNull { target ->
            val folders = when {
                target.id == mac.id -> recents
                createAgentOn != null -> workspaceRecentFolders(byMac[target.id].orEmpty(), history[target.id].orEmpty())
                else -> emptyList()
            }
            if (folders.isEmpty()) null else target to folders
        }
    }
    val picker = macs.size > 1 && prefs.getString("workspaceMac.${source.team}", null) == null
    val haptics = LocalHapticFeedback.current
    val expansion = remember { Animatable(0f, visibilityThreshold = .01f) }
    var opened by remember { mutableStateOf(false) }
    var closing by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    var section by remember(mac.id) { mutableStateOf<String?>(null) }
    val positions = remember(mac.id) { mutableMapOf<String, Int>() }
    val scroll = rememberScrollState()
    val palette = MaterialTheme.colorScheme
    val newWorkspaceTitle = stringResource(R.string.ios_workspaces_mobile_workspaces_new)
    val rtl = LocalLayoutDirection.current == LayoutDirection.Rtl
    val window = LocalConfiguration.current
    val workspaceLayout = WorkspaceLayout(window.screenWidthDp, window.screenHeightDp, null, true)
    LaunchedEffect(Unit) {
        opened = true
        if (prefs.getBoolean("haptics", true)) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
        expansion.animateTo(1f, spring(.8f, OPEN_STIFFNESS))
    }
    fun closeThen(action: () -> Unit) {
        if (closing) return
        closing = true
        opened = false
        scope.launch {
            expansion.animateTo(0f, spring(1f, CLOSE_STIFFNESS))
            action()
        }
    }
    fun choose(action: String, value: String = "") = closeThen { act(action, value) }
    fun toggle(next: String) {
        if (!closing) section = if (section == next) null else next
    }
    fun anchor(name: String) = Modifier.onGloballyPositioned {
        positions[name] = it.positionInParent().y.roundToInt()
    }
    LaunchedEffect(section, scroll.maxValue) {
        val target = section ?: return@LaunchedEffect
        withFrameNanos { }
        positions[target]?.let {
            scroll.animateScrollTo(it.coerceIn(0, scroll.maxValue), spring(.9f, OPEN_STIFFNESS))
        }
    }
    BackHandler { closeThen(dismiss) }
    // The transparent backdrop consumes taps above and beside the panel.
    BoxWithConstraints(Modifier.fillMaxSize().statusBarsPadding()) {
        Box(Modifier.matchParentSize().testTag("workspaces.compose.dismiss")
            .clickable(remember { MutableInteractionSource() }, indication = null,
                onClickLabel = "Dismiss New Workspace") { closeThen(dismiss) })
        val room = if (workspaceLayout.wide) minOf(workspaceLayout.listWidth.dp, maxWidth) else maxWidth
        val fullWidth = (room - 36.dp).coerceIn(56.dp, 400.dp)
        val heightLimit = (maxHeight - 4.dp - maxOf(120.dp, maxHeight * .25f)).coerceAtLeast(112.dp)
        val shape = RoundedCornerShape(32.dp)
        Box(Modifier.width(room).fillMaxHeight().align(Alignment.BottomStart)
            .padding(end = 18.dp, bottom = 4.dp), contentAlignment = Alignment.BottomEnd) {
            // Lay out the children at their final width once. Animate the clip,
            // keeping the lower trailing edge on top of the original 56 dp plus.
            Column(
                Modifier.testTag("workspaces.compose.panel")
                    .semantics { paneTitle = newWorkspaceTitle; isTraversalGroup = true }
                    .shadow(16.dp, shape).clip(shape).background(palette.surface)
                    .border(1.dp, palette.onSurface.copy(alpha = .1f), shape)
                    .pointerInput(Unit) {}
                    .layout { measurable, constraints ->
                        val panel = measurable.measure(constraints)
                        val from = 56.dp.roundToPx()
                        val progress = expansion.value.coerceIn(0f, 1f)
                        val width = (from + (panel.width - from) * progress).roundToInt()
                        val height = (from + (panel.height - from) * progress).roundToInt()
                        layout(width, height) { panel.placeRelative(width - panel.width, height - panel.height) }
                    }
                    .width(fullWidth).heightIn(max = heightLimit),
            ) {
                Column(
                    Modifier.weight(1f, fill = false).fillMaxWidth()
                        .graphicsLayer {
                            transformOrigin = TransformOrigin(if (rtl) 0f else 1f, 1f)
                            scaleX = .4f + .6f * expansion.value
                            scaleY = scaleX
                            alpha = expansion.value.coerceIn(0f, 1f)
                        }
                        .animateContentSize(spring(.8f, OPEN_STIFFNESS))
                        .verticalScroll(scroll).padding(top = 8.dp),
                ) {
                    if (destinations.isNotEmpty()) {
                        ComposeChoice("workspaces.newAgentChatOn", Icons.Outlined.ChatBubbleOutline,
                            stringResource(R.string.ios_workspaces_mobile_folders_newagentchat), if (destinations.size == 1) "In a folder on ${destinations.first().first.name}"
                            else "In a folder on one of your Macs", anchor("chat"), section == "chat") { toggle("chat") }
                        if (section == "chat") Choices {
                            for ((target, paths) in destinations) {
                                val prefix = if (destinations.size == 1) "workspaces.newAgentChat"
                                    else "workspaces.newAgentChatOn.${target.id}"
                                if (destinations.size > 1) Text(target.name,
                                    Modifier.testTag(prefix).padding(start = 56.dp, top = 10.dp, bottom = 4.dp),
                                    style = MaterialTheme.typography.labelLarge, color = palette.onSurfaceVariant)
                                for (path in paths) {
                                    val name = folderTitle(path)
                                    WorkspaceComposeChild("$prefix.$name", Icons.Outlined.Folder, name, path) {
                                        if (target.id == mac.id) choose("agent-directory", path)
                                        else if (createAgentOn != null) closeThen { createAgentOn(target.id, path) }
                                    }
                                }
                            }
                        }
                    }
                    ComposeChoice("workspaces.newTerminal", Icons.Outlined.Terminal, "New Terminal Workspace",
                        "A shell on ${mac.name}") { choose("create", "terminal") }
                    ComposeChoice("workspaces.newAgentWorkspace", Icons.Outlined.Code, "New Agent Workspace",
                        "In a terminal", anchor("agents"), section == "agents",
                        click = { toggle("agents") },
                        mark = trioProviders.takeIf { it.isNotEmpty() }?.let { providers ->
                            { AgentTrioMark(providers, size = 16.dp) }
                        })
                    if (section == "agents") Choices { WorkspaceLaunchers(mac, ::choose) }
                    ComposeChoice("workspaces.newBrowser", Icons.Outlined.Language, "New Browser Workspace",
                        "A web page on ${mac.name}") { choose("create", "browser") }
                    HorizontalDivider(Modifier.padding(horizontal = 14.dp, vertical = 4.dp))
                    if (recents.isNotEmpty()) {
                        ComposeChoice("workspaces.openRecent", Icons.Outlined.History, "Open Recent",
                            recents.take(3).joinToString(", ", transform = ::folderTitle),
                            anchor("recent"), section == "recent") { toggle("recent") }
                        if (section == "recent") Choices {
                            for (path in recents) {
                                val name = folderTitle(path)
                                WorkspaceComposeChild("workspaces.recent.$name", Icons.Outlined.Folder, name, path) {
                                    choose("directory", path)
                                }
                            }
                        }
                    }
                    if (browse) {
                        ComposeChoice("workspaces.browseFolders", Icons.Outlined.Folder, "Browse Folders…",
                            "Any folder on ${mac.name}") { closeThen { go("browse") } }
                    } else {
                        ComposeChoice("workspaces.openFolder", Icons.Outlined.CreateNewFolder,
                            "Open Folder…", "Type a path") { closeThen { go("path") } }
                    }
                    HorizontalDivider(Modifier.padding(horizontal = 14.dp, vertical = 4.dp))
                    ComposeChoice("workspaces.newGroup", Icons.Outlined.Layers, "New Workspace Group…",
                        "Keep workspaces together") { closeThen { go("group-create") } }
                    if (picker) {
                        ComposeChoice("workspaces.compose.mac", Icons.Outlined.Computer, "Mac", mac.name,
                            anchor("macs"), section == "macs") { toggle("macs") }
                        if (section == "macs") Choices {
                            for (target in macs) {
                                WorkspaceComposeChild("workspaces.compose.mac.${target.id}", Icons.Outlined.Computer,
                                    target.name, "", selected = target.id == mac.id) {
                                    if (!closing) {
                                        section = null
                                        act("create-mac", target.id)
                                    }
                                }
                            }
                        }
                    }
                }
                val folder = remember(members, used) { workspacePillFolder(members, used) }
                ComposePill(fullWidth, expansion.value.coerceIn(0f, 1f), opened, mac.name, folder) {
                    if (folder != null) choose("agent-directory", folder) else choose("create", "terminal")
                }
            }
        }
    }
}

@Composable
private fun ComposeChoice(
    tag: String,
    icon: ImageVector,
    title: String,
    detail: String,
    modifier: Modifier = Modifier,
    expanded: Boolean? = null,
    mark: (@Composable () -> Unit)? = null,
    click: () -> Unit,
) {
    val large = LocalDensity.current.fontScale >= 1.3f
    val palette = MaterialTheme.colorScheme
    val row = modifier.fillMaxWidth().testTag(tag)
        .semantics {
            if (expanded != null) stateDescription = if (expanded) "Expanded" else "Collapsed"
        }
        .clickable(role = Role.Button, onClick = click)
        .heightIn(min = 56.dp).padding(horizontal = 14.dp, vertical = 8.dp)
    val chevron: @Composable () -> Unit = {
        if (expanded != null) {
            val angle by animateFloatAsState(if (expanded) 180f else 0f, tween(160), label = "Disclosure")
            Icon(Icons.Outlined.ExpandMore, null, Modifier.size(20.dp).graphicsLayer { rotationZ = angle },
                tint = palette.onSurfaceVariant)
        }
    }
    val words: @Composable (Modifier) -> Unit = { contentModifier ->
        Column(contentModifier) {
            Text(title, fontSize = 16.sp, fontWeight = FontWeight.SemiBold, lineHeight = 20.sp,
                maxLines = if (large) 4 else 2, overflow = TextOverflow.Ellipsis, color = palette.onSurface)
            Text(detail, fontSize = 13.sp, lineHeight = 17.sp, maxLines = if (large) 4 else 2,
                overflow = TextOverflow.Ellipsis, color = palette.onSurfaceVariant)
        }
    }
    if (large) {
        Column(row, verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                mark?.invoke() ?: WorkspaceComposeMark(tag, icon)
                Spacer(Modifier.weight(1f))
                chevron()
            }
            words(Modifier.fillMaxWidth())
        }
    } else {
        Row(row, verticalAlignment = Alignment.CenterVertically) {
            mark?.invoke() ?: WorkspaceComposeMark(tag, icon)
            Spacer(Modifier.width(14.dp))
            words(Modifier.weight(1f))
            chevron()
        }
    }
}

@Composable
internal fun WorkspaceComposeChild(
    tag: String,
    icon: ImageVector,
    title: String,
    detail: String,
    selected: Boolean = false,
    enabled: Boolean = true,
    click: () -> Unit,
) {
    val large = LocalDensity.current.fontScale >= 1.3f
    val palette = MaterialTheme.colorScheme
    val tint = if (enabled) palette.onSurface else palette.onSurfaceVariant.copy(alpha = .6f)
    Row(Modifier.fillMaxWidth().testTag(tag).clickable(enabled = enabled, role = Role.Button, onClick = click)
        .heightIn(min = 48.dp).padding(start = if (large) 14.dp else 56.dp, end = 14.dp, top = 6.dp, bottom = 6.dp),
        horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(icon, null, Modifier.size(20.dp), tint = tint)
        Column(Modifier.weight(1f)) {
            Text(title, color = tint, style = MaterialTheme.typography.bodyMedium,
                fontWeight = FontWeight.Medium, maxLines = if (large) 4 else 2, overflow = TextOverflow.Ellipsis)
            if (detail.isNotBlank()) Text(detail, color = palette.onSurfaceVariant,
                style = MaterialTheme.typography.bodySmall, maxLines = if (large) 4 else 2,
                overflow = TextOverflow.Ellipsis)
        }
        if (selected) Icon(Icons.Outlined.Check, "Selected", Modifier.size(18.dp), tint = palette.primary)
    }
}

@Composable
private fun Choices(content: @Composable () -> Unit) {
    val progress = remember { Animatable(0f) }
    LaunchedEffect(Unit) { progress.animateTo(1f, tween(160)) }
    Column(Modifier.graphicsLayer {
        alpha = progress.value
        translationY = -8.dp.toPx() * (1f - progress.value)
    }) { content() }
}

@Composable
private fun ComposePill(
    width: androidx.compose.ui.unit.Dp,
    progress: Float,
    opened: Boolean,
    mac: String,
    folder: String?,
    click: () -> Unit,
) {
    val palette = MaterialTheme.colorScheme
    val interactions = remember { MutableInteractionSource() }
    val pressed by interactions.collectIsPressedAsState()
    val scale by animateFloatAsState(if (pressed) .94f else 1f, tween(90), label = "Press")
    val target = if (opened) 1f else 0f
    val fill by animateFloatAsState(target, if (opened) tween(50) else tween(80, 100), label = "Accent")
    val words by animateFloatAsState(target, if (opened) tween(100) else tween(70), label = "Words")
    val swap by animateFloatAsState(target, tween(50, if (opened) 50 else 60), label = "Compose icon")
    val foreground = lerp(palette.onSurface, palette.onPrimary, fill)
    val title = stringResource(R.string.ios_workspaces_mobile_workspaces_new)
    val style = MaterialTheme.typography.titleMedium.copy(fontWeight = FontWeight.SemiBold)
    val measurer = rememberTextMeasurer()
    val density = LocalDensity.current
    val fontSize = remember(width, density, style, measurer) {
        val natural = measurer.measure(title, style = style, maxLines = 1).size
        with(density) {
            val horizontal = (width - 76.dp).toPx() / natural.width.coerceAtLeast(1)
            val vertical = 42.dp.toPx() / natural.height.coerceAtLeast(1)
            style.fontSize * minOf(1f, horizontal, vertical).coerceAtLeast(.4f)
        }
    }
    val hint = if (folder == null) "Creates a workspace with a terminal on $mac"
        else "Creates a workspace with an agent chat in ${folderTitle(folder)} on $mac"
    Box(Modifier.height(64.dp).fillMaxWidth(), contentAlignment = Alignment.BottomEnd) {
        Box(Modifier.padding(end = 8.dp * progress, bottom = 8.dp * progress)
            .width(56.dp + (width - 72.dp) * progress).height(56.dp - 8.dp * progress)
            .testTag("workspaces.new.primary").graphicsLayer { scaleX = scale; scaleY = scale }
            .clip(CircleShape).background(lerp(palette.surface, palette.primary, fill))
            .clickable(interactionSource = interactions, indication = null, onClickLabel = hint,
                role = Role.Button, onClick = click), contentAlignment = Alignment.Center) {
            Row(Modifier.wrapContentWidth(unbounded = true), verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.size(22.dp)) {
                    Icon(Icons.Outlined.Add, null, Modifier.fillMaxSize().graphicsLayer { alpha = 1f - swap }, tint = foreground)
                    Icon(Icons.Outlined.Edit, null, Modifier.fillMaxSize().graphicsLayer { alpha = swap }, tint = foreground)
                }
                // Reveal the full-size words as the pill stretches. A changing
                // text constraint would otherwise truncate or wrap them mid-morph.
                Text(title, Modifier.graphicsLayer { alpha = words }.layout { measurable, constraints ->
                    val label = measurable.measure(constraints)
                    layout(((label.width + 8.dp.roundToPx()) * progress).roundToInt(), label.height) {
                        label.placeRelative(8.dp.roundToPx(), 0)
                    }
                }, style = style, fontSize = fontSize, lineHeight = fontSize * 1.25f,
                    color = foreground, maxLines = 1, softWrap = false)
            }
        }
    }
}
