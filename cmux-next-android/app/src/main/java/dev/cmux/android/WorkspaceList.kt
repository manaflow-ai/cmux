package dev.cmux.android

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

@Composable
internal fun WorkspaceList(
    state: LazyListState,
    macs: List<WsMac>,
    selectedMac: WsMac?,
    byFolder: Boolean,
    layout: WorkspaceLayout,
    sections: List<WsSection>,
    offline: Map<WsMac, List<WsItem>>,
    folds: Set<String>,
    searching: Boolean,
    query: String,
    loading: Boolean,
    failed: Boolean,
    notice: String?,
    menu: () -> Unit,
    onFilter: (WsMac?) -> Unit,
    onFolder: (Boolean) -> Unit,
    onSearch: (Boolean) -> Unit,
    onQuery: (String) -> Unit,
    onRefresh: () -> Unit,
    onFold: (String) -> Unit,
    onOpen: (WsItem) -> Unit,
    onDialog: (String, WsItem?) -> Unit,
    onPair: () -> Unit,
    onGroup: (WsSection) -> Unit,
    createTarget: WsMac? = selectedMac ?: macs.firstOrNull { it.online },
    knownEmpty: Boolean = false,
) {
    val palette = MaterialTheme.colorScheme
    val prefs = LocalPrefs.current
    val demo = LocalDemo.current
    val clock = workspaceMinuteClock()
    val page = workspaceInbox(sections.isNotEmpty() || offline.isNotEmpty(), loading, failed,
        query.isNotBlank(), macs.isNotEmpty(), selectedMac?.online == false, knownEmpty)
    val compact = prefs.getBoolean("compactWorkspaceList", false)
    val waiting = sections.sumOf { it.rows.count { row -> row.waiting && !row.offline } }
    val starting = workspaceMacStarting(macs, selectedMac)
    val allOffline = !searching && !loading && !failed && offline.isNotEmpty() &&
        (selectedMac?.online == false || macs.none { it.online })
    val subtitle = when {
        starting != null && sections.isNotEmpty() -> starting
        selectedMac != null -> selectedMac.name + if (selectedMac.online) " · Online"
            else " · " + workspaceMacReason(selectedMac.name, selectedMac.offlineReason).detail
        failed && sections.isNotEmpty() -> "Couldn't refresh · last known"
        waiting == 1 -> "1 needs you"
        waiting > 1 -> "$waiting need you"
        macs.size > 1 -> "${macs.count { it.online }} of ${macs.size} Macs online"
        else -> ""
    }
    var filters by remember { mutableStateOf(false) }
    var swiped by remember { mutableStateOf<String?>(null) }
    var expanded by remember { mutableStateOf(emptySet<String>()) }
    val pull = with(LocalDensity.current) { 56.dp.toPx() }
    val refresh by rememberUpdatedState(onRefresh)
    val revealSearch by rememberUpdatedState(onSearch)
    val pullSearch = remember(pull, state) {
        object : NestedScrollConnection {
            private var distance = 0f
            override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
                if (source == NestedScrollSource.UserInput) {
                    distance = if (state.canScrollBackward) 0f else (distance + available.y).coerceAtLeast(0f)
                }
                return Offset.Zero
            }
            override suspend fun onPreFling(available: Velocity): Velocity {
                when {
                    distance > pull * 2 -> refresh()
                    distance > pull -> revealSearch(true)
                }
                distance = 0f
                return Velocity.Zero
            }
        }
    }
    if (demo) DeveloperStressScroll(state)
    Box(Modifier.fillMaxSize().background(palette.background)) {
        Column(Modifier.fillMaxSize()) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 14.dp).heightIn(min = 62.dp),
                verticalAlignment = Alignment.CenterVertically) {
                WorkspaceCircle(Icons.Default.Menu, "Teams", menu)
                Column(Modifier.weight(1f).padding(horizontal = 6.dp),
                    horizontalAlignment = Alignment.CenterHorizontally) {
                    Text("Workspaces", fontSize = 16.sp, lineHeight = 19.sp, fontWeight = FontWeight.SemiBold,
                        color = palette.onBackground, modifier = Modifier.semantics { heading() })
                    if (subtitle.isNotEmpty()) Text(subtitle, fontSize = 12.sp, lineHeight = 15.sp,
                        color = palette.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                Box {
                    WorkspaceCircle(Icons.Default.FilterList, "Filter", { filters = true }, selectedMac != null)
                    DropdownMenu(expanded = filters, onDismissRequest = { filters = false }) {
                        for (enabled in listOf(false, true)) {
                            DropdownMenuItem(
                                text = { Text(if (enabled) "Group by Folder" else "Group by None") },
                                onClick = { filters = false; onFolder(enabled) },
                                trailingIcon = { if (enabled == byFolder) Icon(Icons.Default.Check, "Selected") },
                            )
                        }
                        if (macs.size > 1) {
                            HorizontalDivider()
                            for (choice in listOf<WsMac?>(null) + macs.sortedByDescending { it.online }) {
                                DropdownMenuItem(
                                    text = { Column {
                                        Text(choice?.name ?: "All Macs")
                                        if (choice != null) Text(if (choice.online) "Online" else workspaceMacPresence(choice.name, choice.offlineReason, choice.lastSeen, clock.now),
                                            color = palette.onSurfaceVariant, fontSize = 12.sp)
                                    } },
                                    onClick = { filters = false; onFilter(choice) },
                                    trailingIcon = { if (selectedMac == choice) Icon(Icons.Default.Check, "Selected") },
                                )
                            }
                        }
                        HorizontalDivider()
                        DropdownMenuItem(text = { Text("Search") }, onClick = { filters = false; onSearch(true) })
                        DropdownMenuItem(text = { Text("Refresh") }, onClick = { filters = false; onRefresh() })
                    }
                }
            }
            if (searching) WorkspaceSearch(query, onQuery) { onSearch(false) }
            if (notice != null && (starting == null || notice != "Updating…")) {
                Text(notice, Modifier.align(Alignment.CenterHorizontally).clip(CircleShape)
                    .background(palette.surface).then(if (notice.contains("Retry")) Modifier.clickable(onClick = onRefresh) else Modifier)
                    .padding(horizontal = 16.dp, vertical = 6.dp).semantics { liveRegion = LiveRegionMode.Polite },
                    color = palette.onBackground, fontSize = 14.sp)
            }
            Box(Modifier.weight(1f).fillMaxWidth()) {
                LazyColumn(Modifier.fillMaxSize().nestedScroll(pullSearch).testTag("workspaces.list"), state = state,
                    contentPadding = PaddingValues(bottom = 92.dp)) {
                    if (page != WorkspaceInbox.Rows) {
                        item(key = "message") {
                            when (page) {
                                WorkspaceInbox.Loading -> ListSkeleton(starting)
                                WorkspaceInbox.Error -> WorkspaceMessage("Couldn't load workspaces",
                                    "cmux couldn't reach the service. It tries again on its own.", "Retry", onRefresh)
                                WorkspaceInbox.NoSearchResults -> WorkspaceMessage("No results", "Try another name or branch.", "Clear Search") { onQuery("") }
                                WorkspaceInbox.NoMacs -> WorkspaceMessage("Connect your Mac", "Sign in to cmux on your Mac with the same account.", "Connect Mac", onPair)
                                WorkspaceInbox.Offline -> WorkspaceMessage("${selectedMac?.name} is offline",
                                    "Open cmux on the Mac to reconnect.", "Retry", onRefresh)
                                WorkspaceInbox.Empty -> WorkspaceMessage("No workspaces", "Use the + button to create one.",
                                    "New Workspace") { onDialog("create", null) }
                                WorkspaceInbox.Rows -> Unit
                            }
                        }
                    }
                    for (section in sections) {
                        if (section.title.isNotEmpty()) item(key = "section/${section.id}") {
                            WorkspaceHeading(section, section.isFolded(folds), { onFold(section.id) },
                                { onGroup(section) })
                        }
                        if (!section.isFolded(folds)) {
                            items(section.rows, key = { it.listKey }) { row ->
                                val key = row.macId + "/" + row.id
                                WorkspaceInboxRow(row, clock.now, compact, layout.highlights(row),
                                    swiped == key, { swiped = if (it) key else null },
                                    { swiped = null; onOpen(row) }, { swiped = null; onDialog(it, row) })
                            }
                        }
                    }
                    if (allOffline) item(key = "offline/summary") {
                        WorkspaceMacOffline(offline.keys.toList(), offline.values.any { it.isNotEmpty() })
                    }
                    for ((mac, rows) in offline) {
                        if (rows.isEmpty()) {
                            if (!allOffline && !loading && !failed && !searching) item(key = "offline/${mac.id}") {
                                WorkspaceMacStartNotice(mac, compact = true)
                            }
                            continue
                        }
                        val visible = mac.id in expanded || searching || selectedMac == mac
                        item(key = "offline/${mac.id}") {
                            Row(Modifier.fillMaxWidth().clickable {
                                if (rows.isEmpty()) onRefresh() else expanded = if (visible) expanded - mac.id else expanded + mac.id
                            }.padding(horizontal = 10.dp, vertical = 15.dp),
                                verticalAlignment = Alignment.CenterVertically) {
                                val reason = workspaceMacReason(mac.name, mac.offlineReason)
                                Icon(reason.icon, null, Modifier.size(15.dp), tint = palette.onSurfaceVariant)
                                Spacer(Modifier.width(8.dp))
                                val detail = if (demo) "Last seen 2h ago"
                                    else workspaceMacPresence(mac.name, mac.offlineReason, mac.lastSeen, clock.now)
                                Text("${mac.name} · $detail",
                                    Modifier.weight(1f), fontSize = 13.sp, fontWeight = FontWeight.Medium, color = palette.onSurfaceVariant)
                                Text(if (rows.isEmpty()) "Retry" else rows.size.toString(), color = palette.onSurfaceVariant, fontSize = 13.sp)
                                Icon(if (visible) Icons.Default.ExpandMore else Icons.Default.ChevronRight,
                                    if (visible) "Collapse" else "Expand", Modifier.size(20.dp), tint = palette.onSurfaceVariant)
                            }
                        }
                        if (visible) items(rows, key = { "offline/${mac.id}/${it.id}" }) { row ->
                            WorkspaceInboxRow(row, clock.now, compact, false, false, {}, { onOpen(row) }, { onDialog("offline", row) })
                        }
                    }
                }
                WorkspaceScroll(state)
            }
        }
        if (macs.isNotEmpty() && !searching && !failed) {
            // An unavailable target still owns the whole touch area. In particular, a tap
            // while the connection is updating must never open the row behind the button.
            val canCreate = createTarget?.online == true && !loading && notice == null
            Box(Modifier.align(Alignment.BottomEnd).padding(end = 18.dp, bottom = 4.dp).size(56.dp)
                .clip(CircleShape).background(palette.surface).border(1.dp, palette.onBackground.copy(alpha = .1f), CircleShape)
                .testTag("workspaces.new").clickable(role = Role.Button) { onDialog(if (canCreate) "create" else "unavailable", null) },
                contentAlignment = Alignment.Center) {
                Icon(Icons.Default.Add, "New Workspace", tint = palette.onBackground.copy(alpha = if (canCreate) 1f else .35f))
            }
        }
    }
}

@Composable
private fun WorkspaceCircle(icon: ImageVector, label: String, action: () -> Unit, selected: Boolean = false) {
    val p = MaterialTheme.colorScheme
    IconButton(onClick = action, modifier = Modifier.size(48.dp)) {
        Box(Modifier.size(44.dp).clip(CircleShape).background(if (selected) p.primary else p.surface)
            .border(1.dp, p.onBackground.copy(alpha = .09f), CircleShape),
            contentAlignment = Alignment.Center) {
            Icon(icon, label, tint = if (selected) p.onPrimary else p.onBackground)
        }
    }
}

@Composable
private fun WorkspaceSearch(query: String, onQuery: (String) -> Unit, done: () -> Unit) {
    val focus = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 5.dp), verticalAlignment = Alignment.CenterVertically) {
        OutlinedTextField(value = query, onValueChange = onQuery, modifier = Modifier.weight(1f).focusRequester(focus),
            singleLine = true, shape = CircleShape, placeholder = { Text("Search workspaces") },
            leadingIcon = { Icon(Icons.Default.Search, null) },
            trailingIcon = { if (query.isNotEmpty()) IconButton(onClick = { onQuery("") }) { Icon(Icons.Default.Close, "Clear") } })
        TextButton(onClick = done) { Text("Cancel") }
    }
    LaunchedEffect(focus) {
        focus.requestFocus()
        keyboard?.show()
    }
}
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun WorkspaceHeading(section: WsSection, folded: Boolean, toggle: () -> Unit, manage: () -> Unit) {
    val palette = MaterialTheme.colorScheme
    val group = section.group != null
    val behavior = if (group) Modifier.combinedClickable(
        onClick = toggle, onLongClick = manage, onLongClickLabel = "Manage group",
    ) else Modifier
    Row(Modifier.fillMaxWidth().then(behavior).padding(start = 33.dp, top = 14.dp, bottom = 3.dp, end = 13.dp)
        .semantics {
            heading()
            if (group) stateDescription = if (folded) "Collapsed, ${section.members} workspaces" else "Expanded"
        }, verticalAlignment = Alignment.CenterVertically) {
        section.groupColor?.let { wsSwatches[it] }?.removePrefix("#")?.toLongOrNull(16)?.let {
            Box(Modifier.size(10.dp).clip(CircleShape).background(Color(0xff000000L or it)))
            Spacer(Modifier.width(6.dp))
        }
        Text(section.title, Modifier.weight(1f), fontSize = 13.sp, lineHeight = 16.sp,
            fontWeight = FontWeight.SemiBold, color = palette.onSurfaceVariant)
        if (group) Icon(if (folded) Icons.Default.ChevronRight else Icons.Default.ExpandMore,
            if (folded) "Expand" else "Collapse", Modifier.size(18.dp), tint = palette.onSurfaceVariant)
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun WorkspaceInboxRow(
    row: WsItem, now: Long, compact: Boolean, selected: Boolean, swiped: Boolean, slide: (Boolean) -> Unit,
    open: () -> Unit, dialog: (String) -> Unit,
) {
    val p = MaterialTheme.colorScheme
    val haptics = LocalHapticFeedback.current
    val prefs = LocalPrefs.current
    val threshold = with(LocalDensity.current) { 32.dp.toPx() }
    val actions = if (row.offline) Modifier else Modifier.pointerInput(row.id, swiped, threshold) {
        var drag = 0f
        detectHorizontalDragGestures(
            onDragStart = { drag = 0f },
            onDragEnd = {
                if (drag < -threshold) slide(true)
                if (drag > threshold) slide(false)
            },
            onHorizontalDrag = { _, dx -> drag += dx },
        )
    }
    Row(Modifier.fillMaxWidth().height(IntrinsicSize.Min).then(actions)) {
        Column(
            Modifier.weight(1f).testTag("workspaces.${row.listKey}").alpha(if (row.offline) .60f else 1f)
                .background(if (selected) p.primary.copy(alpha = .18f) else Color.Transparent)
                .combinedClickable(
                    onLongClickLabel = "Workspace actions",
                    onLongClick = {
                        if (prefs.getBoolean("haptics", true)) haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                        dialog(if (row.offline) "offline" else "menu")
                    }, onClick = { if (swiped) slide(false) else open() })
                .semantics {
                    this.selected = selected
                    customActions = if (row.offline) emptyList() else listOf(
                        CustomAccessibilityAction("Rename") { dialog("rename"); true },
                        CustomAccessibilityAction("Close Workspace") { dialog("close"); true },
                    )
                }
        ) {
            Row(Modifier.fillMaxWidth().padding(top = 9.dp, end = 18.dp), verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.width(33.dp), contentAlignment = Alignment.Center) {
                    when {
                        row.waiting -> Box(Modifier.size(10.dp).clip(CircleShape).background(Color(0xFFFFCC00))
                            .semantics { contentDescription = "Needs you" })
                        row.busy -> Icon(Icons.Default.MoreHoriz, "Working", Modifier.size(15.dp), tint = p.onSurfaceVariant)
                        row.unread -> Box(Modifier.size(8.dp).clip(CircleShape).background(p.onBackground)
                            .semantics { contentDescription = "Unread" })
                        row.pinned -> Icon(Icons.Default.PushPin, "Pinned", Modifier.size(14.dp), tint = p.onSurfaceVariant)
                    }
                }
                if (row.icon.isNotEmpty() || row.color != null) {
                    val glyph = wsIcon(row.icon)
                    val color = row.color?.let { Color(it) } ?: p.onSurfaceVariant
                    if (glyph != null) Icon(glyph, null, Modifier.size(19.dp), tint = color)
                    else if (row.icon.isNotBlank()) Text(row.icon, fontSize = 16.sp, maxLines = 1,
                        modifier = Modifier.width(21.dp), color = color)
                    else Box(Modifier.size(11.dp).clip(CircleShape).background(color))
                    Spacer(Modifier.width(6.dp))
                }
                Text(row.name, Modifier.weight(1f), fontSize = 17.sp, lineHeight = 21.sp,
                    fontWeight = FontWeight.SemiBold, color = p.onBackground, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(row.currentAge(now), fontSize = 13.sp, lineHeight = 16.sp, color = if (row.waiting) p.onBackground else p.onSurfaceVariant)
            }
            if (!compact) {
                val detail = row.task.ifBlank { row.branch.ifBlank { row.mac } }
                val text = buildAnnotatedString {
                    if (row.status.isNotBlank()) {
                        withStyle(SpanStyle(
                            color = if (row.waiting || row.unread) p.onBackground else p.onSurfaceVariant,
                            fontWeight = if (row.waiting) FontWeight.SemiBold else FontWeight.Normal,
                        )) { append(row.status) }
                        if (detail.isNotBlank()) append(" · ")
                    }
                    append(detail)
                }
                Text(text, Modifier.padding(start = 33.dp, end = 16.dp, top = 1.dp), fontSize = 15.sp,
                    lineHeight = 19.sp, maxLines = 1, overflow = TextOverflow.Ellipsis, color = p.onSurfaceVariant)
            }
            HorizontalDivider(Modifier.padding(start = 33.dp, end = 15.dp, top = 9.dp), thickness = .5.dp,
                color = p.onBackground.copy(alpha = .18f))
        }
        if (swiped) {
            for ((action, label) in listOf("rename" to "Rename", "close" to "Close")) {
                Box(Modifier.fillMaxHeight().background(if (action == "close") Color(0xffce3428) else p.primary)
                    .clickable { dialog(action) }.padding(horizontal = 13.dp), contentAlignment = Alignment.Center) {
                    Text(label, color = Color.White, fontSize = 14.sp)
                }
            }
        }
    }
}

@Composable
private fun WorkspaceMessage(title: String, description: String, button: String, action: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Column(Modifier.fillMaxWidth().padding(horizontal = 24.dp, vertical = 84.dp),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Icon(Icons.Default.Layers, null, Modifier.size(42.dp), tint = colors.onSurfaceVariant)
        Text(title, fontSize = 21.sp, fontWeight = FontWeight.SemiBold, color = colors.onBackground,
            textAlign = TextAlign.Center)
        Text(description, color = colors.onSurfaceVariant, textAlign = TextAlign.Center)
        TextButton(onClick = action) { Text(button) }
    }
}

@Composable
private fun ListSkeleton(starting: String?) {
    val colors = MaterialTheme.colorScheme
    Column(Modifier.fillMaxWidth().padding(start = 33.dp, top = 30.dp, end = 16.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Text(starting ?: "Loading workspaces…", color = colors.onSurfaceVariant)
        repeat(6) {
            Spacer(Modifier.fillMaxWidth(if (it % 2 == 0) .54f else .35f).height(14.dp)
                .clip(RoundedCornerShape(6.dp)).background(colors.surface))
            Spacer(Modifier.fillMaxWidth(.9f).height(12.dp).clip(RoundedCornerShape(6.dp)).background(colors.surface))
            HorizontalDivider(color = colors.onBackground.copy(alpha = .1f))
        }
    }
}
