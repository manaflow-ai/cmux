package dev.cmux.android

import android.content.SharedPreferences
import android.graphics.Bitmap
import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.spring
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.grid.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.*
import androidx.compose.ui.graphics.layer.GraphicsLayer
import androidx.compose.ui.graphics.layer.drawLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import kotlin.math.roundToInt
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.zIndex
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlin.math.abs

/** A still can be reused only at the same appearance and text scale. */
internal data class TabPictureStyle(val background: Color, val accent: Color, val fontScale: Float)

@Composable
private fun pictureStyle() = TabPictureStyle(
    MaterialTheme.colorScheme.background, MaterialTheme.colorScheme.primary, LocalDensity.current.fontScale,
)

/** Each page offers a read of its last *already drawn* frame. Streaming new tokens
 * never schedules a read. Departing the page consumes that offer exactly once.
 * A background page is not composed again to refresh a preview. */
internal class WorkspaceStillSource<T> {
    private var current: Pair<String, T>? = null

    fun publish(id: String, frame: T) {
        // The same layer is recorded into on every draw, including streamed tokens.
        val offered = current
        if (offered != null && offered.first == id && offered.second === frame) return
        current = id to frame
    }
    fun detach(frame: T) {
        if (current?.second === frame) current = null
    }
    fun forget(id: String) {
        if (current?.first == id) current = null
    }

    fun take(): Pair<String, T>? = current.also { current = null }
}

/** Only visible, unlocked workspaces may keep stills. Invalidate the old owner
 * synchronously before cancellation so even a late readback cannot repopulate it. */
internal class WorkspaceStillCache<T> {
    private val values = mutableStateMapOf<String, T>()
    private val order = ArrayDeque<String>()
    private val pending = linkedMapOf<String, Job>()
    var accepting by mutableStateOf(false)
        private set

    fun setVisible(visible: Boolean) {
        accepting = visible
        if (visible) return
        val jobs = pending.values.toList()
        pending.clear()
        values.clear()
        order.clear()
        jobs.forEach { it.cancel() }
    }

    fun forget(id: String) {
        pending.remove(id)?.cancel()
        values.remove(id)
        order.remove(id)
    }

    fun capture(id: String, scope: CoroutineScope, read: suspend () -> T) {
        if (!accepting) return
        pending.remove(id)?.cancel()
        // Keep the current transition and at most one previous readback alive.
        if (pending.size >= 2) pending.remove(pending.keys.first())?.cancel()
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            val job = requireNotNull(coroutineContext[Job])
            pending[id] = job
            try {
                ensureActive()
                val result = read()
                if (!accepting || !job.isActive || pending[id] !== job) return@launch
                values[id] = result
                order.remove(id)
                order.addLast(id)
                if (order.size > 8) values.remove(order.removeFirst())
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: IllegalStateException) {
                // A detached renderer has no snapshot.
            } catch (_: IllegalArgumentException) {
                // The layer may resize to zero before the draw is read.
            } finally {
                if (pending[id] === job) pending.remove(id)
            }
        }
    }

    operator fun get(id: String): T? = if (accepting) values[id] else null
}

internal class WorkspaceTabPreviews {
    companion object {
        // iOS QuickSlidePreviewStore backs off a changing card up to eight seconds.
        // Android has one live page layer rather than a SwiftUI card factory, so the
        // bounded pulse refreshes the latest available layer while the page is visible.
        // It never wakes hidden pages or starts work while the activity is paused.
        const val liveRefreshIntervalMs = 8_000L
    }

    class Page(val layer: GraphicsLayer, val style: TabPictureStyle)

    private val images = WorkspaceStillCache<Pair<TabPictureStyle, ImageBitmap>>()
    private val frames = WorkspaceStillSource<Page>()
    private var refreshJob: Job? = null
    val accepting get() = images.accepting

    fun setVisible(visible: Boolean) {
        images.setVisible(visible)
        if (!visible) frames.take()
    }

    /** Boundedly refreshes the still for the currently composed page while its
     * stream changes before departure. The layer is read only when a frame has
     * published it, and the cache discards late results on pause. */
    fun startLiveRefresh(scope: CoroutineScope) {
        refreshJob?.cancel()
        refreshJob = scope.launch {
            while (isActive) {
                delay(liveRefreshIntervalMs)
                if (accepting) freeze(this)
            }
        }
    }

    fun stopLiveRefresh() {
        refreshJob?.cancel()
        refreshJob = null
    }

    fun publish(id: String, page: Page) {
        if (accepting) frames.publish(id, page)
    }

    fun detach(page: Page) = frames.detach(page)

    fun forget(id: String) {
        frames.forget(id)
        images.forget(id)
    }

    fun freeze(scope: CoroutineScope) {
        val (id, page) = frames.take() ?: return
        // Read before detaching. No second layout of the transcript or WebView is
        // required, so text wraps at exactly the width used on the page.
        images.capture(id, scope) {
            val source = page.layer.toImageBitmap().asAndroidBitmap()
            val scale = minOf(1f, 720f / source.width, 1440f / source.height)
            val width = maxOf(1, (scale * source.width).toInt())
            val height = maxOf(1, (scale * source.height).toInt())
            page.style to Bitmap.createScaledBitmap(source, width, height, true).asImageBitmap()
        }
    }

    fun image(id: String, style: TabPictureStyle): ImageBitmap? =
        images[id]?.takeIf { it.first == style }?.second
}

@Composable
internal fun rememberWorkspaceTabPreviews(workspaceId: String): WorkspaceTabPreviews {
    val lifecycle = LocalView.current.findViewTreeLifecycleOwner()?.lifecycle
    val prefs = LocalLaunchPrefs.current
    val source = workspaceSource()
    val mac = LocalWorkspaceMac.current
    val pulseScope = rememberCoroutineScope()
    val previews = remember(source, mac, workspaceId) { WorkspaceTabPreviews() }
    DisposableEffect(previews, lifecycle, prefs) {
        fun refresh() {
            previews.setVisible(lifecycle?.currentState == Lifecycle.State.RESUMED &&
                !prefs.getBoolean("lock", false))
        }
        val privacy = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == null || key == "lock") refresh()
        }
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) refresh() else previews.setVisible(false)
        }
        prefs.registerOnSharedPreferenceChangeListener(privacy)
        lifecycle?.addObserver(observer)
        previews.startLiveRefresh(pulseScope)
        refresh()
        onDispose {
            lifecycle?.removeObserver(observer)
            prefs.unregisterOnSharedPreferenceChangeListener(privacy)
            previews.stopLiveRefresh()
            previews.setVisible(false)
        }
    }
    return previews
}

/** CmuxTabsKit PagePinch and PinchTracker own closing gestures only. A pinch
 * already owned by the page cannot turn into a grid transition halfway through. */
internal class WorkspaceGridPinch(private val start: Float, canZoomOut: Boolean) {
    private var rejected = canZoomOut || start <= 0 || !start.isFinite()
    var engaged = false
        private set
    var scale = 1f
        private set

    fun move(span: Float) {
        if (rejected || !span.isFinite() || span < 0f) return
        val ratio = span / start
        if (!engaged && ratio > 1.005f) rejected = true
        if (!rejected && ratio <= .96f) engaged = true
        if (engaged) scale = ratio.coerceIn(.35f, 1f)
    }

    /** Velocity is change in page width relative to the original width per second. */
    fun commit(velocity: Float): Boolean = engaged &&
        if (abs(velocity) > 2.5f) velocity < 0 else scale + velocity * .2f < .75f
}

@Composable
internal fun Modifier.workspaceTabPreview(
    previews: WorkspaceTabPreviews?,
    tabId: String,
    onOverview: (() -> Unit)? = null,
): Modifier {
    val canZoomOut = LocalTabCanZoomOut.current
    val overview by rememberUpdatedState(onOverview)
    var zoom by remember(tabId) { mutableFloatStateOf(1f) }
    val shown by animateFloatAsState(zoom,
        animationSpec = if (zoom == 1f) spring(.9f, 390f) else snap(), label = "Zoom to tab grid")
    val host = testTag("workspace.tabs.page")
    val gestures = if (onOverview == null) host else host.pointerInput(tabId) {
        awaitEachGesture {
            awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
            var pinch: WorkspaceGridPinch? = null
            val tracker = VelocityTracker()
            try {
                while (true) {
                    val points = awaitPointerEvent(PointerEventPass.Initial).changes
                    if (points.size > 2 || points.any { it.isConsumed }) break
                    if (points.size == 1 && points[0].pressed && pinch == null) continue
                    if (points.size != 2 || points.any { !it.pressed }) {
                        val gesture = pinch ?: break
                        if (gesture.engaged) {
                            points.forEach { it.consume() }
                            if (gesture.commit(tracker.calculateVelocity().x)) overview?.invoke()
                        }
                        break
                    }
                    val distance = (points[0].position - points[1].position).getDistance()
                    val gesture = pinch ?: WorkspaceGridPinch(distance, canZoomOut?.value == true)
                        .also { pinch = it }
                    gesture.move(distance)
                    tracker.addPosition(points.first().uptimeMillis, Offset(gesture.scale, 0f))
                    if (gesture.engaged) {
                        points.forEach { it.consume() }
                        zoom = gesture.scale
                    }
                }
            } finally {
                // Releasing short of the grid preserves the editor's focus and IME.
                zoom = 1f
            }
        }
    }
    // Track the fingers in page coordinates, outside the scaling layer.
    val scaled = gestures.graphicsLayer { scaleX = shown; scaleY = shown }
    if (previews == null || !previews.accepting) return scaled
    val style = pictureStyle()
    val layer = rememberGraphicsLayer()
    val page = remember(tabId, layer, style) { WorkspaceTabPreviews.Page(layer, style) }
    DisposableEffect(page, previews) {
        onDispose { previews.detach(page) }
    }
    return scaled.drawWithContent {
        if (size.width >= 1 && size.height >= 1) {
            layer.record {
                drawRect(style.background)
                this@drawWithContent.drawContent()
            }
            drawLayer(layer)
            previews.publish(tabId, page)
        } else {
            drawContent()
        }
    }
}

/** CmuxTabsKit CardSwipe, in density-independent points and points per second. */
internal fun closeGridCard(dx: Float, speed: Float, width: Float) =
    width > 0 && dx < 0 && speed < 225 &&
        (dx + minOf(0f, speed) * .2f <= -.72f * width || speed <= -225)

internal fun overviewRows(tabs: List<WsTab>, query: String, group: String?, pane: String?): List<WsTab> {
    val term = query.trim()
    return tabs.filter { tab ->
        (group == null || group == tab.group) && (pane == null || pane == tab.pane) &&
            (term.isEmpty() || tab.title.contains(term, true) || tab.kind.contains(term, true) ||
                tab.group?.contains(term, true) == true || tab.screenLabel?.contains(term, true) == true)
    }.sortedByDescending { it.pinned }
}

@Composable
internal fun WorkspaceTabGrid(
    workspace: WsItem,
    initialGroup: String?,
    onSelect: (WsTab) -> Unit,
    onClose: (WsTab) -> Unit,
    onMove: (fromId: String, toId: String) -> Unit,
    onMenu: (WsTab) -> Unit,
    onNew: () -> Unit,
    onBack: () -> Unit,
    onCloseMany: ((List<WsTab>) -> Unit)? = null,
    previews: WorkspaceTabPreviews? = null,
    toggleList: WorkspaceListToggle? = null,
    renderPage: (@Composable (kind: String, tabId: String) -> Unit)? = null,
) {
    val prefs = LocalPrefs.current
    val canClose = settingsMenuShown(prefs, "tab.Close")
    val canMove = settingsMenuShown(prefs, "tab.Move")
    var group by rememberSaveable(workspace.id, initialGroup) { mutableStateOf(initialGroup) }
    var pane by rememberSaveable(workspace.id) { mutableStateOf<String?>(null) }
    var query by rememberSaveable(workspace.id) { mutableStateOf("") }
    var searching by rememberSaveable { mutableStateOf(false) }
    var options by remember { mutableStateOf(false) }
    var menuSnapshot by remember { mutableStateOf<MenuSnapshot<WorkspaceRowAction>?>(null) }
    var menuOwner by remember { mutableStateOf<WsItem?>(null) }
    var filters by remember { mutableStateOf(false) }
    var selecting by rememberSaveable { mutableStateOf(false) }
    var selection by rememberSaveable { mutableStateOf(arrayListOf<String>()) }
    val tabs = remember(workspace.tabs, query, group, pane) {
        overviewRows(workspace.tabs, query, group, pane)
    }
    val chosen = tabs.filter { it.id in selection }
    val single = tabs.count { !it.pinned } == 1
    val grid = rememberLazyGridState()
    val colors = MaterialTheme.colorScheme
    val style = pictureStyle()
    val dark = colors.background.luminance() < .5f
    val tint = if (dark) Color.White.copy(alpha = .12f) else Color.White.copy(alpha = .84f)
    val accent = if (dark) Color(0xFF636366) else Color(0xFF1C1C1E)
    val control = Modifier.size(48.dp).background(tint, CircleShape)
        .border(1.dp, colors.onBackground.copy(alpha = .07f), CircleShape)
    val background = if (dark) listOf(Color(0xFF1C1C1E), Color.Black)
        else listOf(Color(0xFFF2F2F7), Color(0xFFE5E5EA))
    val runWorkspaceAction = LocalWorkspaceAction.current
    val liveWorkspaceActions = if (runWorkspaceAction != null && !workspace.offline && !workspace.isHome) {
        workspaceRowActions(workspace, grid = true)
    } else emptyList()

    fun dismiss() {
        when {
            searching -> { searching = false; query = "" }
            selecting -> { selecting = false; selection = arrayListOf() }
            else -> onBack()
        }
    }
    BackHandler(selecting || searching) { dismiss() }
    LaunchedEffect(query, group, pane) {
        val activeIndex = tabs.indexOfFirst { it.id == workspace.active }
        if (tabs.isNotEmpty()) grid.requestScrollToItem(if (query.isBlank()) activeIndex.coerceAtLeast(0) else 0)
    }
    Column(
        Modifier.fillMaxSize().background(Brush.verticalGradient(background))
            .testTag("workspace.tabs.grid")
    ) {
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 14.dp).heightIn(min = 54.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (searching) {
                val focus = remember { FocusRequester() }
                OutlinedTextField(
                    value = query, onValueChange = { query = it }, singleLine = true,
                    modifier = Modifier.weight(1f).focusRequester(focus),
                    placeholder = { Text("Search Tabs") }, shape = CircleShape,
                    leadingIcon = { Icon(Icons.Default.Search, null) },
                    trailingIcon = {
                        if (query.isNotEmpty()) {
                            IconButton(onClick = { query = "" }) { Icon(Icons.Default.Close, "Clear search") }
                        }
                    },
                )
                LaunchedEffect(Unit) { focus.requestFocus() }
                TextButton(onClick = ::dismiss) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) }
            } else if (selecting) {
                IconButton(
                    onClick = { onCloseMany?.invoke(chosen); dismiss() },
                    enabled = chosen.isNotEmpty() && canClose,
                ) { Icon(Icons.Default.Delete, "Close selected tabs") }
                Text("${chosen.size} Selected", Modifier.weight(1f), fontWeight = FontWeight.SemiBold)
                TextButton(onClick = {
                    selection = if (chosen.size == tabs.size) arrayListOf() else tabs.mapTo(arrayListOf()) { it.id }
                }) { Text(if (chosen.size == tabs.size) "Deselect All" else "Select All") }
            } else {
                IconButton(onClick = toggleList?.toggle ?: onBack, modifier = control) {
                    if (toggleList == null) Icon(Icons.Default.ChevronLeft, "Back", Modifier.size(30.dp))
                    else Icon(Icons.Default.ViewSidebar, toggleList.label, Modifier.size(23.dp))
                }
                // Balance the trailing Search Tabs action so both lines center on the grid.
                Spacer(Modifier.width(48.dp))
                Column(
                    Modifier.weight(1f).testTag("workspace.grid.title"),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(1.dp),
                ) {
                    Text(
                        workspace.name, maxLines = 1, overflow = TextOverflow.Ellipsis,
                        fontWeight = FontWeight.SemiBold, fontSize = 17.sp, lineHeight = 21.sp,
                    )
                    Text(
                        workspaceGridMacLine(workspace), maxLines = 1, overflow = TextOverflow.Ellipsis,
                        fontSize = 13.sp, lineHeight = 16.sp,
                        color = colors.onSurfaceVariant,
                        modifier = Modifier.testTag("workspace.grid.subtitle"),
                    )
                }
                IconButton(onClick = { searching = true }) { Icon(Icons.Default.Search, "Search Tabs") }
                Box {
                    IconButton(onClick = {
                        menuSnapshot = MenuSnapshot.capture(workspace.id, liveWorkspaceActions)
                        menuOwner = workspace
                        options = true
                    }, modifier = control) {
                        Icon(Icons.Default.MoreHoriz, stringResource(R.string.ios_chief_mobile_chief_menu_more), Modifier.testTag("workspace.grid.more"))
                    }
                    DropdownMenu(expanded = options, onDismissRequest = {
                        options = false
                        menuSnapshot = null
                        menuOwner = null
                    }) {
                        if (onCloseMany != null && canClose && tabs.isNotEmpty()) {
                            DropdownMenuItem(text = { Text("Select Tabs") }, onClick = {
                                options = false
                                selection = arrayListOf()
                                selecting = true
                            })
                            val closable = tabs.filterNot { it.pinned }
                            if (closable.isNotEmpty()) DropdownMenuItem(
                                text = { Text("Close All Tabs", color = colors.error) },
                                onClick = { options = false; onCloseMany(closable) },
                            )
                        }
                        if (runWorkspaceAction != null && menuSnapshot != null) {
                            HorizontalDivider()
                            for (action in menuSnapshot!!.items) {
                                DropdownMenuItem(
                                    text = { Text(action.title) },
                                    leadingIcon = { Icon(action.icon, null) },
                                    modifier = Modifier.testTag("workspace.grid.menu.${action.command}")
                                        .semantics { contentDescription = action.spoken },
                                    onClick = {
                                        options = false
                                        runWorkspaceAction(action.command, menuOwner ?: workspace)
                                        menuSnapshot = null
                                        menuOwner = null
                                    },
                                )
                            }
                        }
                    }
                }
            }
        }
        BoxWithConstraints(Modifier.weight(1f).fillMaxWidth()) {
            val columns = maxOf(2, ((maxWidth - 16.dp) / 240.dp).toInt())
            val loneWidth = maxWidth * (2f / 3)
            val columnWidth = ((maxWidth - 16.dp * (columns + 1)) / columns).coerceAtLeast(1.dp)
            // A tablet detail can be narrower than 600 dp beside the sidebar.
            // Model the whole page, including the bars outside the scrolling grid.
            val wholePage = toggleList != null || maxWidth >= 600.dp && maxHeight >= 480.dp
            val pageHeight = LocalConfiguration.current.screenHeightDp.dp
            val aspect = if (wholePage && pageHeight > 0.dp) maxWidth / pageHeight else 177f / 249.3f
            if (tabs.isEmpty()) {
                Column(
                    Modifier.align(Alignment.Center).padding(16.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    Text(
                        if (workspace.tabs.isEmpty()) "No tabs open" else "No matching tabs",
                        fontWeight = FontWeight.SemiBold,
                    )
                    if (workspace.tabs.isEmpty()) {
                        TextButton(onClick = onNew) { Text("New Tab") }
                    } else {
                        TextButton(onClick = { query = ""; group = null; pane = null }) { Text("Show All Tabs") }
                    }
                }
            } else {
                LazyVerticalGrid(
                    columns = GridCells.Fixed(columns), state = grid, modifier = Modifier.fillMaxSize(),
                    horizontalArrangement = Arrangement.spacedBy(16.dp),
                    // The caption includes the 2 dp gap above its 23 dp line.
                    verticalArrangement = Arrangement.spacedBy(14.dp),
                    contentPadding = PaddingValues(horizontal = 16.dp, vertical = 6.dp),
                ) {
                    itemsIndexed(tabs, key = { _, tab -> tab.id }, span = { index, tab ->
                        // A pinned capsule ends its row before the first full-height card.
                        GridItemSpan(when {
                            single && !tab.pinned -> maxLineSpan
                            tab.pinned && index % columns != columns - 1 &&
                                tabs.getOrNull(index + 1)?.pinned != true -> maxCurrentLineSpan
                            else -> 1
                        })
                    }) { index, tab ->
                        val cardWidth = if (single && !tab.pinned) loneWidth else columnWidth
                        val checked = if (selecting) tab.id in selection else workspace.active == tab.id
                        fun target(dx: Float, dy: Float): WsTab? {
                            val visible = grid.layoutInfo.visibleItemsInfo
                            val src = visible.firstOrNull { it.key == tab.id } ?: return null
                            val x = src.offset.x + src.size.width / 2 + dx
                            val y = src.offset.y + src.size.height / 2 + dy
                            val dst = visible.firstOrNull {
                                x >= it.offset.x && x < it.offset.x + it.size.width &&
                                    y >= it.offset.y && y < it.offset.y + it.size.height
                            } ?: return null
                            return tabs.getOrNull(dst.index)?.takeIf { !it.pinned && it.id != tab.id }
                        }
                        Box(
                            modifier = Modifier.animateItem(),
                            contentAlignment = if (tab.pinned) Alignment.CenterStart else Alignment.Center,
                        ) {
                            GridCard(
                                tab = tab, selected = checked, selecting = selecting, aspect = aspect,
                                preview = previews?.image(tab.id, style), renderPage = renderPage,
                                modifier = Modifier.width(cardWidth), accent = accent,
                                radius = if (wholePage) 15.dp else cardWidth * (13.7f / 177f),
                                onTap = {
                                    if (selecting) {
                                        selection = ArrayList(if (checked) selection - tab.id else selection + tab.id)
                                    } else onSelect(tab)
                                },
                                onMenu = { onMenu(tab) },
                                onClose = if (canClose && !tab.pinned && !selecting) ({ onClose(tab) }) else null,
                                onDrop = if (canMove && !tab.pinned && !selecting) ({ delta ->
                                    target(delta.x, delta.y)?.let { onMove(tab.id, it.id) }
                                }) else null,
                                onMove = if (canMove && !tab.pinned && !selecting) ({ direction ->
                                    tabs.getOrNull(index + direction)?.takeUnless { it.pinned }
                                        ?.let { onMove(tab.id, it.id); true } ?: false
                                }) else null,
                            )
                        }
                    }
                }
            }
        }
        Row(
            Modifier.fillMaxWidth().testTag("workspace.grid.bottom")
                .padding(start = 38.dp, end = 38.dp, top = 6.dp, bottom = 16.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            IconButton(onClick = onNew, modifier = control, enabled = !selecting) {
                Icon(Icons.Default.Add, "New Tab", Modifier.testTag("workspace.grid.new").size(28.dp))
            }
            Box(Modifier.weight(1f).padding(horizontal = 4.dp), contentAlignment = Alignment.Center) {
                val groups = workspace.tabs.mapNotNull { it.group }.distinct()
                val panes = workspace.tabs.mapNotNull { it.pane }.distinct()
                val filtersAvailable = !selecting && (groups.isNotEmpty() || panes.size > 1 || pane != null || group != null)
                Row(
                    Modifier.clip(CircleShape).background(tint).clickable(enabled = filtersAvailable) { filters = true }
                        .heightIn(min = 48.dp).testTag("workspace.grid.count")
                        .padding(horizontal = if (filtersAvailable) 12.dp else 22.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        group ?: pane?.let { "Pane ${panes.indexOf(it) + 1}" } ?:
                            if (tabs.size == 1) "1 Tab" else "${tabs.size} Tabs",
                        fontSize = 17.sp, fontWeight = FontWeight.SemiBold, maxLines = 1,
                        overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false),
                    )
                    if (filtersAvailable) Icon(Icons.Default.ExpandMore, "Filter tabs", Modifier.size(18.dp))
                }
                DropdownMenu(expanded = filters, onDismissRequest = { filters = false }) {
                    DropdownMenuItem(text = { Text("All Tabs") }, onClick = {
                        filters = false; group = null; pane = null
                    })
                    groups.forEach { name ->
                        DropdownMenuItem(text = { Text(name) }, onClick = {
                            filters = false; group = name; pane = null
                        })
                    }
                    if (panes.size > 1) panes.forEachIndexed { index, id ->
                        DropdownMenuItem(text = { Text("Pane ${index + 1}") }, onClick = {
                            filters = false; pane = id; group = null
                        })
                    }
                }
            }
            IconButton(onClick = ::dismiss, modifier = Modifier.size(48.dp).background(accent, CircleShape)) {
                Icon(Icons.Default.Check, "Done", Modifier.testTag("workspace.grid.done").size(26.dp), tint = Color.White)
            }
        }
    }
}

internal fun workspaceGridMacLine(workspace: WsItem): String {
    val mac = workspace.mac.ifBlank { "Mac" }
    return "$mac · ${workspace.tabs.size} ${if (workspace.tabs.size == 1) "tab" else "tabs"}"
}

/** WorkspaceTabCard's top-leading labels. A single-screen Mac supplies no
 * screen label. Keep the group first, regardless of screen order or theme. */
internal data class TabCardChip(val title: String, val color: Long, val icon: String?, val screen: Boolean) {
    val accessibility: String get() = if (screen) "On $title" else "In tab group $title"
}

private val groupRGB = Regex("#[0-9a-fA-F]{6}")

internal fun tabGroupColor(token: String): Long {
    val hex = wsSwatches[token] ?: token.takeIf(groupRGB::matches) ?: wsSwatches.getValue("grey")
    return 0xff000000L or hex.drop(1).toLong(16)
}

internal fun WsTab.cardChips(): List<TabCardChip> = buildList {
    if (pinned) return@buildList
    group?.trim()?.takeIf { it.isNotEmpty() }?.let { name ->
        val color = tabGroupColor(groupColor.orEmpty())
        val icon = groupIcon?.trim()?.takeIf { it.isNotBlank() }?.let {
            if (it.startsWith("image:") || it.startsWith("svg:")) "photo" else it
        }
        add(TabCardChip(name, color, icon, false))
    }
    screenLabel?.trim()?.takeIf { it.isNotEmpty() }?.let { name ->
        add(TabCardChip(name, 0x8c000000L, "square.stack", true))
    }
}

@Composable
private fun BoxScope.TabCardLabels(tab: WsTab) {
    val chips = remember(tab) { tab.cardChips() }
    if (chips.isEmpty()) return
    Column(
        Modifier.align(Alignment.TopStart).padding(start = 8.dp, top = 7.dp, end = 34.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        for (chip in chips) {
            val size = if (chip.screen) 11 else 13
            val tag = if (chip.screen) "screen" else "group"
            Row(
                Modifier.testTag("workspace.grid.$tag.${tab.id}")
                    .semantics { contentDescription = chip.accessibility }
                    .background(Color(chip.color), CircleShape)
                    .padding(horizontal = if (chip.screen) 7.dp else 8.dp, vertical = 3.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                chip.icon?.let { name ->
                    val symbol = wsIcon(name)
                    if (symbol != null) {
                        Icon(symbol, null, Modifier.size(size.dp), tint = Color.White)
                    } else if (name.length <= 16) {
                        Text(name, fontSize = size.sp, color = Color.White, maxLines = 1)
                    }
                }
                Text(chip.title, fontSize = size.sp, fontWeight = FontWeight.SemiBold,
                    color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

@Composable
private fun WorkspaceCardPageHost(
    modifier: Modifier,
    content: @Composable () -> Unit,
) {
    val window = LocalConfiguration.current
    val pageWidth = window.screenWidthDp.dp
    val pageHeight = window.screenHeightDp.dp
    Layout(
        content = { Box(Modifier.fillMaxSize()) { content() } },
        modifier = modifier.clearAndSetSemantics { },
    ) { measurables, constraints ->
        val width = pageWidth.roundToPx().coerceAtLeast(constraints.maxWidth).coerceAtLeast(1)
        val scale = (constraints.maxWidth.toFloat() / width).coerceAtLeast(.01f)
        // TabsKit lays out a full page and clips its bottom. A card-height page
        // pulls the terminal keyboard and chat composer up into the thumbnail.
        val height = maxOf(pageHeight.roundToPx(), (constraints.maxHeight / scale).roundToInt())
        val page = measurables.single().measure(Constraints.fixed(width, height))
        layout(constraints.maxWidth, constraints.maxHeight) {
            page.placeWithLayer(0, 0) {
                scaleX = scale
                scaleY = scale
                transformOrigin = TransformOrigin(0f, 0f)
            }
        }
    }
}

@Composable
private fun GridCard(
    tab: WsTab,
    selected: Boolean,
    selecting: Boolean,
    aspect: Float,
    radius: Dp,
    accent: Color,
    preview: ImageBitmap?,
    renderPage: (@Composable (kind: String, tabId: String) -> Unit)?,
    modifier: Modifier,
    onTap: () -> Unit,
    onMenu: () -> Unit,
    onClose: (() -> Unit)?,
    onDrop: ((Offset) -> Unit)?,
    onMove: ((Int) -> Boolean)?,
) {
    val colors = MaterialTheme.colorScheme
    val dark = colors.background.luminance() < .5f
    val haptics = LocalHapticFeedback.current
    val vibrate = LocalPrefs.current.getBoolean("haptics", true)
    val currentMenu by rememberUpdatedState(onMenu)
    val close by rememberUpdatedState(onClose)
    val drop by rememberUpdatedState(onDrop)
    var travel by remember(tab.id) { mutableStateOf(Offset.Zero) }
    var lifted by remember(tab.id) { mutableStateOf(false) }
    val lift by animateFloatAsState(
        targetValue = if (lifted) 1.093f else 1f,
        animationSpec = spring(if (lifted) 1f else .82f, if (lifted) 2600f else 245f),
        label = "Tab card lift",
    )
    val dx by animateFloatAsState(
        travel.x, animationSpec = if (lifted) snap() else spring(.92f, 250f), label = "Tab x",
    )
    val dy by animateFloatAsState(
        travel.y, animationSpec = if (lifted) snap() else spring(.92f, 250f), label = "Tab y",
    )
    val interactions = Modifier.pointerInput(tab.id, selecting) {
        if (selecting) return@pointerInput
        awaitEachGesture {
            val start = awaitFirstDown(requireUnconsumed = false)
            val velocity = VelocityTracker()
            velocity.addPosition(start.uptimeMillis, start.position)
            val slop = viewConfiguration.touchSlop
            var longPress = false
            var swiping = false
            try {
                // Let vertical scrolling win before the hold. After a hold, release in
                // place opens the menu and dragging onto another slot moves the tab.
                val moved = withTimeoutOrNull(viewConfiguration.longPressTimeoutMillis) {
                    while (true) {
                        val event = awaitPointerEvent(PointerEventPass.Main)
                        val point = event.changes.singleOrNull() ?: return@withTimeoutOrNull false
                        if (point.id != start.id || !point.pressed || point.isConsumed) return@withTimeoutOrNull false
                        val delta = point.position - start.position
                        if (delta.getDistance() <= slop) continue
                        if (close == null || abs(delta.y) >= abs(delta.x)) return@withTimeoutOrNull false
                        point.consume()
                        velocity.addPosition(point.uptimeMillis, point.position)
                        swiping = true
                        break
                    }
                    true
                }
                if (moved == false) return@awaitEachGesture
                longPress = moved == null
                lifted = true
                if (longPress && vibrate) haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                while (true) {
                    val point = awaitPointerEvent(PointerEventPass.Initial).changes.singleOrNull() ?: break
                    if (point.id != start.id || point.isConsumed) break
                    point.consume()
                    val delta = point.position - start.position
                    velocity.addPosition(point.uptimeMillis, point.position)
                    if (!point.pressed) {
                        when {
                            longPress && delta.getDistance() <= slop -> currentMenu()
                            longPress -> drop?.invoke(delta)
                            swiping && closeGridCard(delta.x / density, velocity.calculateVelocity().x / density,
                                size.width / density) -> close?.invoke()
                        }
                        break
                    }
                    travel = when {
                        swiping && delta.x > 0 -> {
                            val rubber = 120.dp.toPx()
                            Offset(rubber * (1 - 1 / (1 + delta.x * .695f / rubber)), 0f)
                        }
                        swiping -> Offset(delta.x, 0f)
                        drop != null -> delta
                        else -> Offset.Zero
                    }
                }
            } finally {
                travel = Offset.Zero
                lifted = false
            }
        }
    }
    val accessibility = Modifier.semantics {
        this.selected = selected
        if (tab.unread) stateDescription = "Unread"
        customActions = buildList {
            add(CustomAccessibilityAction("Tab actions") { onMenu(); true })
            if (onClose != null) add(CustomAccessibilityAction("Close tab") { onClose(); true })
            if (onMove != null) {
                add(CustomAccessibilityAction("Move earlier") { onMove(-1) })
                add(CustomAccessibilityAction("Move later") { onMove(1) })
            }
        }
    }
    Column(
        modifier.testTag("workspace.grid.card.${tab.id}").zIndex(if (lifted) 2f else 0f).then(interactions).then(accessibility)
            .graphicsLayer { translationX = dx; translationY = dy; scaleX = lift; scaleY = lift }
            .clickable(role = Role.Button, onClick = onTap),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        if (tab.pinned) {
            Row(
                Modifier.fillMaxWidth().heightIn(min = 30.dp)
                    .background(Color.Black, CircleShape)
                    .then(if (selecting && selected) Modifier.border(3.dp, accent, CircleShape) else Modifier)
                    .padding(start = 9.dp, end = 4.dp),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(workspaceTabIcon(tab.kind), null, Modifier.size(15.dp), tint = Color.White.copy(alpha = .6f))
                Text(tab.title, Modifier.weight(1f), fontSize = 15.sp, color = Color.White, fontWeight = FontWeight.SemiBold,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                Icon(
                    if (selecting && selected) Icons.Default.Check else Icons.Default.PushPin, "Pinned",
                    Modifier.size(22.dp).background(Color.White.copy(alpha = .12f), CircleShape).padding(4.dp),
                    tint = Color.White.copy(alpha = .7f),
                )
            }
        } else {
            val shape = RoundedCornerShape(radius)
            Box(
                Modifier.fillMaxWidth().aspectRatio(aspect).shadow(4.dp, shape).clip(shape)
                    .background(colors.background)
                    .then(if (selecting && selected) Modifier.border(3.dp, accent, shape) else Modifier),
                contentAlignment = Alignment.Center,
            ) {
                if (preview == null && renderPage != null && tab.kind in setOf("agent", "terminal")) {
                    // Only local demo transcripts and terminals can be composed for a
                    // preview. Never load a URL or connect a hidden live session here.
                    Box(Modifier.fillMaxSize().clip(shape)) {
                        WorkspaceCardPageHost(Modifier.fillMaxSize().focusProperties { canFocus = false }) {
                            renderPage(tab.kind, tab.id)
                        }
                        // Keep the card's own tap target while making the embedded page a
                        // true preview. This layer observes hit testing without consuming
                        // the event, and therefore nested buttons/WebView controls cannot
                        // act or take focus while the outer card still receives its click.
                        Spacer(Modifier.matchParentSize().pointerInput(Unit) {
                            awaitEachGesture {
                                awaitFirstDown(requireUnconsumed = false)
                                do { awaitPointerEvent(PointerEventPass.Initial) }
                                while (currentEvent.changes.any { it.pressed })
                            }
                        })
                    }
                } else if (preview == null) {
                    // The native browser only has an image after visiting its page.
                    // A cold card shows its globe on the system background.
                    Icon(workspaceTabIcon(tab.kind), null, Modifier.size(36.dp),
                        tint = if (tab.kind == "browser") colors.onBackground.copy(alpha = .29f)
                            else colors.onSurfaceVariant)
                } else {
                    Image(
                        preview, contentDescription = null, modifier = Modifier.fillMaxSize().clip(shape)
                            .testTag("workspace.grid.image.${tab.id}"),
                        alignment = Alignment.TopCenter, contentScale = ContentScale.FillWidth,
                    )
                }
                TabCardLabels(tab)
                if (selecting || onClose != null) {
                    // A selection circle replaces the close glyph without moving its center.
                    val action = if (selecting) Modifier else Modifier.clickable(
                        role = Role.Button, onClick = requireNotNull(onClose),
                    )
                    Box(
                        Modifier.align(Alignment.TopEnd).size(48.dp).then(action)
                            .padding(top = 4.dp, end = 4.dp),
                        contentAlignment = Alignment.TopEnd,
                    ) {
                        val badge = Modifier.size(22.dp).testTag("workspace.grid.badge.${tab.id}")
                            .background(if (dark) Color(0xFF3E3E3F) else Color(0xF0F2F2F7), CircleShape)
                        if (selecting) {
                            Icon(if (selected) Icons.Default.CheckCircle else Icons.Default.RadioButtonUnchecked,
                                null, badge, tint = if (selected) accent else colors.onSurfaceVariant)
                        } else {
                            Icon(Icons.Default.Close, "Close ${tab.title}", badge.padding(3.dp),
                                tint = if (dark) Color(0xFFA7A7A9) else Color(0xFF7E7E83))
                        }
                    }
                }
            }
            Row(
                Modifier.padding(top = 2.dp).heightIn(min = 23.dp), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Icon(workspaceTabIcon(tab.kind), null, Modifier.size(14.dp), tint = colors.onSurfaceVariant)
                Text(tab.title, fontWeight = FontWeight.SemiBold, fontSize = 15.sp, maxLines = 1,
                    overflow = TextOverflow.Ellipsis)
            }
        }
    }
}
