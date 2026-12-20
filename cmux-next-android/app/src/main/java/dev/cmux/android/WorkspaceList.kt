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
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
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
    onPull: () -> Unit = onRefresh,
    pullReading: Boolean = loading,
    disconnected: Boolean = false,
    onAccount: (() -> Unit)? = null,
    focusSearch: Boolean = false,
    onSearchFocused: () -> Unit = {},
    showsUnread: (WsItem) -> Boolean = { it.unread },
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
    if (demo) DeveloperStressScroll(state)
    Box(Modifier.fillMaxSize().background(palette.background)) {
        Column(Modifier.fillMaxSize()) {
            // The split sidebar keeps its search drawer under the title, even
            // beside an open tab. On a phone it replaces the navigation row.
            if (!searching || layout.wide) Row(Modifier.fillMaxWidth()
                .padding(horizontal = if (layout.wide) 8.dp else 14.dp).heightIn(min = 62.dp),
                verticalAlignment = Alignment.CenterVertically) {
                WorkspaceCircle(Icons.Default.Menu, "Teams", menu)
                Column(Modifier.weight(1f).padding(horizontal = 6.dp),
                    horizontalAlignment = Alignment.CenterHorizontally) {
                    Text("Workspaces", fontSize = 17.sp, lineHeight = 21.sp, fontWeight = FontWeight.SemiBold,
                        color = palette.onBackground, modifier = Modifier.semantics { heading() })
                    if (subtitle.isNotEmpty()) Text(subtitle, fontSize = 13.sp, lineHeight = 16.sp,
                        color = palette.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                Box {
                    WorkspaceCircle(Icons.Default.FilterList, stringResource(R.string.ios_workspaces_mobile_workspaces_filter), { filters = true }, selectedMac != null)
                    DropdownMenu(expanded = filters, onDismissRequest = { filters = false }) {
                        for (enabled in listOf(false, true)) {
                            DropdownMenuItem(
                                text = { Text(if (enabled) stringResource(R.string.ios_workspaces_mobile_workspaces_group_folder) else stringResource(R.string.ios_workspaces_mobile_workspaces_group_none)) },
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
                                        if (choice != null) Text(if (choice.online) stringResource(R.string.ios_model_mobile_presence_online) else workspaceMacPresence(choice.name, choice.offlineReason, choice.lastSeen, clock.now),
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
            if (searching || layout.wide) {
                WorkspaceSearch(
                    query, onQuery, wide = layout.wide, active = searching, focusSearch = focusSearch,
                    onFocused = { if (!searching) onSearch(true) }, onSearchFocused = onSearchFocused,
                    done = { onSearch(false) },
                )
            }
            if (notice != null && (starting == null || notice != "Updating…")) {
                Row(Modifier.align(Alignment.CenterHorizontally).clip(CircleShape)
                    .background(palette.surface).then(if (notice.contains("Retry")) Modifier.clickable(onClick = onRefresh) else Modifier)
                    .padding(horizontal = 16.dp, vertical = 8.dp).semantics { liveRegion = LiveRegionMode.Polite },
                    horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    when (notice) {
                        "Offline" -> Icon(Icons.Default.WifiOff, null, Modifier.size(15.dp), tint = palette.onBackground)
                        "Reconnecting…", "Updating…" -> CmuxSpinner(Modifier.size(14.dp), palette.onSurfaceVariant)
                    }
                    Text(notice, color = palette.onBackground, fontWeight = FontWeight.SemiBold, fontSize = 13.sp)
                }
            }
            WorkspacePullRefresh(Modifier.weight(1f).fillMaxWidth(), state, pullReading, onPull, { onSearch(true) }) {
                LazyColumn(Modifier.fillMaxSize().testTag("workspaces.list"), state = state,
                    contentPadding = PaddingValues(bottom = 92.dp)) {
                    if (page != WorkspaceInbox.Rows) {
                        item(key = "message") {
                            when (page) {
                                WorkspaceInbox.Loading -> ListSkeleton(if (disconnected) "Waiting for a connection…" else starting)
                                WorkspaceInbox.Error -> WorkspaceMessage("Couldn't load workspaces",
                                    if (disconnected) "This phone is offline. Workspaces load when it’s back online."
                                    else "cmux couldn't reach the service. It tries again on its own.", "Retry", onRefresh)
                                WorkspaceInbox.NoSearchResults -> WorkspaceMessage("No results", "Try another name or branch.", "Clear Search") { onQuery("") }
                                WorkspaceInbox.NoMacs -> WorkspaceConnectMac(onPair, onAccount)
                                WorkspaceInbox.Offline -> WorkspaceMessage("${selectedMac?.name} is offline",
                                    "Open cmux on the Mac to reconnect.", "Retry", onRefresh)
                                WorkspaceInbox.Empty -> WorkspaceMessage("No workspaces", "Use the + button to create one.",
                                    stringResource(R.string.ios_workspaces_mobile_workspaces_new)) { onDialog("create", null) }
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
                                    { swiped = null; onOpen(row) }, { swiped = null; onDialog(it, row) }, showsUnread(row))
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
        if (!searching) {
            // An unavailable target still owns the whole touch area. In particular, a tap
            // while the connection is updating must never open the row behind the button.
            val canCreate = createTarget?.online == true && !loading && !failed && notice == null
            Box(Modifier.align(Alignment.BottomEnd).padding(end = 21.dp, bottom = 8.dp).size(56.dp)
                .clip(CircleShape).background(palette.surface).border(1.dp, palette.onBackground.copy(alpha = .1f), CircleShape)
                .testTag("workspaces.new").clickable(role = Role.Button) { onDialog(if (canCreate) "create" else "unavailable", null) },
                contentAlignment = Alignment.Center) {
                Icon(Icons.Default.Add, stringResource(R.string.ios_workspaces_mobile_workspaces_new), tint = palette.onBackground.copy(alpha = if (canCreate) 1f else .35f))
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
private fun WorkspaceSearch(
    query: String, onQuery: (String) -> Unit, wide: Boolean, active: Boolean, focusSearch: Boolean,
    onFocused: () -> Unit, onSearchFocused: () -> Unit, done: () -> Unit,
) {
    val focus = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    val palette = MaterialTheme.colorScheme
    val cancel = stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)
    Row(Modifier.fillMaxWidth().heightIn(min = if (wide) 52.dp else 62.dp)
        .padding(horizontal = if (wide) 16.dp else 14.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        Row(
            Modifier.weight(1f).heightIn(min = 44.dp).background(palette.surface, CircleShape)
                .border(1.dp, palette.onBackground.copy(alpha = .07f), CircleShape)
                .padding(start = 12.dp, end = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(Icons.Default.Search, null, Modifier.size(21.dp), tint = palette.onSurfaceVariant)
            BasicTextField(
                value = query, onValueChange = onQuery,
                modifier = Modifier.weight(1f).focusRequester(focus).testTag("workspaces.search")
                    .onFocusChanged { if (wide && it.isFocused) onFocused() }.padding(vertical = 10.dp)
                    .semantics { contentDescription = "Search workspaces" },
                singleLine = true, textStyle = LocalTextStyle.current.copy(fontSize = 17.sp, color = palette.onBackground),
                keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Search),
                cursorBrush = SolidColor(palette.primary),
                decorationBox = { inner ->
                    Box(contentAlignment = Alignment.CenterStart) {
                        if (query.isEmpty()) Text("Search", fontSize = 17.sp, maxLines = 1,
                            overflow = TextOverflow.Ellipsis, color = palette.onSurfaceVariant)
                        inner()
                    }
                },
            )
            if (query.isNotEmpty()) IconButton(onClick = { onQuery("") }, modifier = Modifier.size(32.dp)) {
                Icon(Icons.Default.Cancel, "Clear", tint = palette.onSurfaceVariant)
            }
        }
        if (!wide || active) IconButton(onClick = done, modifier = Modifier.size(48.dp).background(palette.surface, CircleShape)
            .semantics { text = AnnotatedString(cancel) }) {
            Icon(Icons.Default.Close, null, tint = palette.onBackground)
        }
    }
    LaunchedEffect(focus, wide, focusSearch) {
        if (!wide || focusSearch) {
            focus.requestFocus()
            keyboard?.show()
            if (wide) onSearchFocused()
        }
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
    Row(Modifier.fillMaxWidth().then(behavior).padding(start = 32.dp, top = 14.dp, bottom = 2.dp, end = 20.dp)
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
    open: () -> Unit, dialog: (String) -> Unit, unread: Boolean = row.unread,
) {
    val p = MaterialTheme.colorScheme
    val haptics = LocalHapticFeedback.current
    val prefs = LocalPrefs.current
    val mark = workspaceReadAction(unread)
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
    // Only the revealed action buttons need the intrinsic row height. The
    // accessible title below measures against the true available width.
    val largeType = LocalDensity.current.fontScale >= 1.3f && !swiped
    Row(Modifier.fillMaxWidth().then(if (swiped) Modifier.height(IntrinsicSize.Min) else Modifier).then(actions)) {
        Column(
            Modifier.weight(1f).testTag("workspaces.${row.listKey}").alpha(
                when { row.offline -> .60f; row.archived -> .45f; else -> 1f }
            )
                .background(when {
                    !selected -> Color.Transparent
                    p.background.luminance() < .5f -> Color.White.copy(alpha = .16f)
                    else -> Color.Black.copy(alpha = .09f)
                })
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
                        CustomAccessibilityAction(mark.spoken) { dialog(mark.command); true },
                        CustomAccessibilityAction("Close Workspace") { dialog("close"); true },
                    )
                }
        ) {
            val detail = row.task.ifBlank { row.branch.ifBlank { row.folder.ifBlank { row.mac } } }
            val status = when {
                row.waiting || row.busy -> row.status
                unread && !row.offline -> "Done"
                row.status == "Done" -> ""
                else -> row.status
            }
            val twoLines = !compact && (status.isNotBlank() || detail.isNotBlank())
            Row(Modifier.fillMaxWidth().padding(top = 10.dp, end = 20.dp).heightIn(min = if (twoLines) 21.dp else 32.dp), verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.width(32.dp), contentAlignment = Alignment.Center) {
                    when {
                        row.waiting -> Box(Modifier.size(10.dp).clip(CircleShape).background(Color(0xFFFFCC00))
                            .semantics { contentDescription = "Needs you" })
                        row.busy -> Icon(Icons.Default.MoreHoriz, "Working", Modifier.size(15.dp), tint = p.onSurfaceVariant)
                        unread -> Box(Modifier.size(8.dp).clip(CircleShape).background(p.onBackground)
                            .semantics { contentDescription = "Unread" })
                        row.pinnedAnywhere -> Icon(Icons.Default.PushPin, "Pinned", Modifier.size(14.dp), tint = p.onSurfaceVariant)
                    }
                }
                if (row.icon.isNotEmpty() || row.color != null) {
                    val glyph = wsIcon(row.icon)
                    val color = row.color?.let { Color(it) } ?: p.onSurfaceVariant
                    if (glyph != null) Icon(glyph, null, Modifier.size(19.dp), tint = color)
                    else if (row.icon.isNotBlank()) Text(row.icon, fontSize = 16.sp, maxLines = 1,
                        modifier = Modifier.width(21.dp), color = color)
                    else Box(Modifier.size(11.dp).clip(CircleShape).background(color))
                    Spacer(Modifier.width(5.dp))
                }
                val age = row.currentAge(now)
                val ageColor = if (row.waiting) p.onBackground else p.onSurfaceVariant
                if (!largeType) {
                    Text(row.name, Modifier.weight(1f), fontSize = 17.sp, lineHeight = 21.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = if (row.archived) p.onSurfaceVariant else p.onBackground,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                    if (age.isNotEmpty()) {
                        Spacer(Modifier.width(16.dp))
                        Text(age, fontSize = 13.sp, lineHeight = 16.sp, color = ageColor,
                            style = LocalTextStyle.current.copy(fontFeatureSettings = "tnum"))
                    }
                } else BoxWithConstraints(Modifier.weight(1f)) {
                    val nameStyle = LocalTextStyle.current.copy(
                        fontWeight = FontWeight.SemiBold, fontSize = 17.sp, lineHeight = 21.sp,
                    )
                    val ageStyle = LocalTextStyle.current.copy(fontSize = 13.sp, lineHeight = 16.sp)
                    val measurer = rememberTextMeasurer()
                    val width = constraints.maxWidth
                    // Match WorkspaceRow.accessibleNameLine. Android also allows
                    // line breaks at a dot or within an oversized word. Reject
                    // those layouts before the row is drawn.
                    fun fits(room: Int, lines: Int): Boolean {
                        if (room <= 0) return false
                        val result = measurer.measure(row.name, nameStyle,
                            constraints = Constraints(maxWidth = room), maxLines = lines)
                        if (result.hasVisualOverflow) return false
                        return (1 until result.lineCount).all { line ->
                            val index = result.getLineStart(line)
                            val before = row.name.getOrNull(index - 1)
                            val after = row.name.getOrNull(index)
                            before?.isWhitespace() == true || after?.isWhitespace() == true ||
                                (before == '-' && after?.isLetter() == true &&
                                    row.name.getOrNull(index - 2)?.isWhitespace() == false)
                        }
                    }
                    val gap = if (age.isEmpty()) 0.dp else 12.dp
                    val ageWidth = measurer.measure(age, ageStyle, maxLines = 1).size.width
                    val inline = fits(width - ageWidth - with(LocalDensity.current) { gap.roundToPx() }, 2)
                    if (inline) {
                        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Top) {
                            Text(row.name, Modifier.weight(1f), style = nameStyle,
                                color = if (row.archived) p.onSurfaceVariant else p.onBackground, maxLines = 2)
                            Spacer(Modifier.width(gap))
                            if (age.isNotEmpty()) Text(age, style = ageStyle, color = ageColor)
                        }
                    } else {
                        val full = fits(width, 3)
                        val size = if (full) 17.sp else {
                            // At 200% Android scales small type more than headings. A ratio
                            // derived from the 17 sp measurement can still truncate the last
                            // word. Fit the actual rendered size, down to iOS's half-size floor.
                            fun fitsOneLine(sp: Float) = measurer.measure(
                                row.name, nameStyle.copy(fontSize = sp.sp), maxLines = 1, softWrap = false,
                            ).size.width < width
                            var lower = 8.5f
                            if (fitsOneLine(lower)) {
                                var upper = 17f
                                repeat(6) {
                                    val middle = (lower + upper) / 2f
                                    if (fitsOneLine(middle)) lower = middle else upper = middle
                                }
                            }
                            lower.sp
                        }
                        Column {
                            Text(row.name, Modifier.fillMaxWidth(), style = nameStyle, fontSize = size,
                                color = if (row.archived) p.onSurfaceVariant else p.onBackground, softWrap = full,
                                maxLines = if (full) 3 else 1, overflow = TextOverflow.Ellipsis)
                            if (age.isNotEmpty()) Text(age, style = ageStyle, color = ageColor)
                        }
                    }
                }
            }
            if (twoLines) {
                val text = buildAnnotatedString {
                    if (status.isNotBlank()) {
                        withStyle(SpanStyle(
                            color = if (row.waiting || unread) p.onBackground else p.onSurfaceVariant,
                            fontWeight = if (row.waiting || unread) FontWeight.SemiBold else FontWeight.Normal,
                        )) { append(status) }
                        if (detail.isNotBlank()) append(" · ")
                    }
                    append(detail)
                }
                if (text.isNotBlank()) Text(text,
                    Modifier.padding(start = 32.dp, end = 20.dp, top = 3.dp), fontSize = 15.sp, lineHeight = 18.sp,
                    maxLines = if (largeType) 2 else 1, overflow = TextOverflow.Ellipsis, color = p.onSurfaceVariant)
            }
            HorizontalDivider(Modifier.padding(start = 32.dp, end = 16.dp, top = 10.dp), thickness = .5.dp,
                color = if (p.background.luminance() < .5f) Color(0xFF38383A) else Color(0xFFC6C6C8))
        }
        if (swiped) {
            val markLabel = stringResource(if (unread) R.string.ios_workspaces_mobile_workspacerow_swipe_read
                else R.string.ios_workspaces_mobile_workspacerow_swipe_unread)
            for ((action, label) in listOf("rename" to "Rename", mark.command to markLabel, "close" to "Close")) {
                val tint = when (action) {
                    "close" -> Color(0xffce3428)
                    "rename" -> Color(0xff626268)
                    else -> Color(0xff0066ca)
                }
                Box(Modifier.fillMaxHeight().widthIn(min = 48.dp, max = 88.dp).background(tint)
                    .clickable(role = Role.Button) { dialog(action) }.padding(horizontal = 10.dp), contentAlignment = Alignment.Center) {
                    Text(label, color = Color.White, fontSize = 14.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
            }
        }
    }
}

@Composable
private fun WorkspaceConnectMac(onPair: () -> Unit, onAccount: (() -> Unit)?) {
    val colors = MaterialTheme.colorScheme
    // The enclosing list owns scrolling, including at accessibility sizes.
    val available = androidx.compose.ui.platform.LocalConfiguration.current.screenHeightDp.dp
    Column(
        Modifier.fillMaxWidth().padding(horizontal = 20.dp)
            .heightIn(min = ((available - 140.dp) * .8f).coerceAtLeast(0.dp))
            .testTag("workspaces.connect-mac"),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center,
    ) {
        Icon(Icons.Default.DesktopMac, null, Modifier.size(30.dp), tint = colors.onBackground)
        Text("Connect your Mac", Modifier.padding(top = 16.dp, bottom = 12.dp).semantics { heading() },
            fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = colors.onBackground)
        Text("No Macs in this team.", Modifier.padding(bottom = 20.dp),
            fontSize = 15.sp, color = colors.onSurfaceVariant, textAlign = TextAlign.Center)
        Column(Modifier.widthIn(max = 340.dp).fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(14.dp)) {
            Column {
                NumberedStep(1, "Sign in to cmux on your Mac ", "with this account", ".")
                if (onAccount != null) TextButton(onClick = onAccount) { Text("Account Settings") }
            }
            NumberedStep(2, "In cmux on your Mac, turn on ", "Settings → Mobile → Allow iPhone Connections", ".")
            Row(Modifier.padding(top = 6.dp).semantics { liveRegion = LiveRegionMode.Polite },
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                CmuxSpinner(Modifier.size(15.dp), color = colors.onSurfaceVariant, role = "connecting")
                Text(stringResource(R.string.ios_chief_mobile_chief_waitingforyourmac),
                    fontSize = 15.sp, color = colors.onSurfaceVariant)
            }
        }
        TextButton(onClick = onPair) { Text("Connect Mac") }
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
    val fill = if (colors.background.luminance() < .5f) colors.surfaceVariant else colors.surface
    Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp).padding(top = 8.dp)) {
        Text(starting ?: "Loading workspaces…", Modifier.fillMaxWidth().padding(vertical = 12.dp),
            color = colors.onSurfaceVariant, textAlign = TextAlign.Center, fontSize = 15.sp)
        repeat(6) {
            Column(Modifier.fillMaxWidth().height(60.dp), verticalArrangement = Arrangement.Center) {
                Spacer(Modifier.fillMaxWidth(.6f).height(14.dp).background(fill, CircleShape))
                Spacer(Modifier.height(8.dp))
                Spacer(Modifier.fillMaxWidth(.4f).height(11.dp).background(fill, CircleShape))
            }
        }
    }
}
