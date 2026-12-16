package dev.cmux.android

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.LifecycleOwner
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.testTag
import kotlinx.coroutines.flow.collectLatest
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.WarningAmber
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.*
import androidx.compose.ui.platform.*
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.*
import kotlinx.coroutines.launch

@Composable
internal fun ChiefConversation(
    scene: String,
    selected: String?,
    title: String,
    initialDraft: String,
    menu: () -> Unit,
    open: (String) -> Unit,
    composition: ChiefHomeComposition? = null,
) {
    val demo = LocalDemo.current
    val live = LocalLive.current
    val mac by live.macId.collectAsState()
    val account = LocalIdentity.current
    val prefs = LocalPrefs.current
    val sampleScene = if (demo && scene == "chief-turn-failed" && darkMode) "chief-turn-failed-dark" else scene
    key(if (demo) null else mac, selected, demo) {
        val scope = rememberCoroutineScope()
        val inbox = LocalChiefInbox.current?.takeIf { !demo && selected == null && it.session.macId == mac }
        val session = inbox?.session ?: remember {
            ChiefSession(demo, sampleScene, mac, selected, live, account, prefs, scope)
        }
        var reconnect by remember { mutableIntStateOf(0) }
        if (inbox == null) LaunchedEffect(session, reconnect) { session.listen() }
        ChiefThread(
            scene, session, title, initialDraft, menu, open,
            reconnect = { if (demo) session.retryDemo() else if (inbox != null) inbox.reconnect() else reconnect++ },
            composition = composition,
        )
    }
}

private val colors @Composable get() = MaterialTheme.colorScheme
private val darkMode @Composable get() = colors.background.luminance() < .5f
private val capsule @Composable get() = if (darkMode) Color(0xff222224) else Color(0xfff5f5f7)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ChiefThread(
    scene: String, session: ChiefSession, title: String, initialDraft: String,
    menu: () -> Unit, open: (String) -> Unit, reconnect: () -> Unit,
    composition: ChiefHomeComposition? = null,
) {
    val embedded = composition?.embedded == true
    val demo = session.demo
    val prefs = LocalPrefs.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val focus = remember { FocusRequester() }
    val list = rememberLazyListState()
    val rows = session.rows
    var reply by remember { mutableStateOf(if (demo && scene == "chief-reply") rows.lastOrNull() else null) }
    var file by (composition?.attachment ?: remember { mutableStateOf<String?>(null) })
    var picking by remember { mutableStateOf(false) }
    var pickingFile by remember { mutableStateOf(false) }
    var consent by remember { mutableStateOf(demo && scene == "chief-consent") }
    var settings by rememberSaveable { mutableStateOf(scene == "chief-info") }
    var more by rememberSaveable { mutableStateOf(scene == "chief-menu") }
    var palette by remember { mutableStateOf(demo && scene == "chief-colors") }
    var macPicker by remember { mutableStateOf(demo && scene == "chief-macs") }
    var plus by remember { mutableStateOf(false) }
    var zoom by remember { mutableFloatStateOf(prefs.getFloat("chief.zoom", 1f)) }
    val paintKey = "chief.colors.$demo.${session.macId}.${session.conversationId}"
    var paint by remember(paintKey) { mutableStateOf(ChiefColors.read(prefs.getString(paintKey, null))) }
    var actions by remember { mutableStateOf(if (demo && scene == "chief-actions") rows.lastOrNull() else null) }
    var movement by remember { mutableFloatStateOf(if (scene == "chief-times") -80f else 0f) }
    val offset by animateFloatAsState(movement, label = "Send times")
    var draft by (composition?.draft ?: rememberSaveable(stateSaver = TextFieldValue.Saver) {
        val text = when {
            initialDraft.isNotEmpty() -> initialDraft
            demo && scene == "chief-skills" -> "/"
            demo && scene == "chief-consent" -> "Help me review this change."
            else -> ""
        }
        mutableStateOf(TextFieldValue(text, TextRange(text.length)))
    })
    val workspaces = workspaceSource()
    LaunchedEffect(workspaces, workspaces.preferredMac, session.macId) {
        if (composition == null && (demo || session.macId != null && workspaces.preferredMac == session.macId)) {
            workspaces.takeChiefDraft("chief")?.let { mention ->
                val text = if (draft.text.isBlank()) mention else draft.text + "\n" + mention
                draft = TextFieldValue(text, TextRange(text.length))
                focus.requestFocus()
            }
        }
    }
    val skills = remember(draft, session.engine) {
        chiefSkills(draft.text, draft.selection.start, session.engine.skills)
    }
    val accent = paint.bubble(true, Color(0xff1696fa))
    val live = LocalLive.current
    val roster by live.macs.collectAsState()
    val offlineMac = if (demo) null else roster.firstOrNull { it.id == session.macId && !it.online }
        ?.let { workspaceMacReason(it.name, it.offlineReason) }
    val notificationPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
        prefs.edit().putBoolean("askedNotifications", true).apply()
    }
    val ready = session.canQueue && (draft.text.isNotBlank() || file != null)
    val newest = rows.lastOrNull()
    val retryTurn = remember(rows) { chiefRetryTurn(rows) }
    var retryConfirm by remember(newest?.id) { mutableStateOf(false) }
    val atEnd by remember { derivedStateOf { list.firstVisibleItemIndex == 0 && list.firstVisibleItemScrollOffset < 60 } }
    val jumpToEnd: () -> Unit = {
        if (session.hasNewer) session.newer(latest = true)
        scope.launch { list.animateScrollToItem(0) }
    }
    val focusManager = LocalFocusManager.current
    val leading: () -> Unit = { focusManager.clearFocus(); menu() }
    val showMenu by rememberUpdatedState(leading)
    val indexed = remember(rows) { rows.associateBy { it.id } }
    val reached = if (demo) ChiefExtent().include(rows) else session.extent
    LaunchedEffect(list, session, rows) {
        snapshotFlow { list.layoutInfo.visibleItemsInfo.mapNotNull { indexed[it.key as? String]?.seq } }.collectLatest { visible ->
            val first = visible.minOrNull()
            val last = visible.maxOrNull()
            session.anchor(if (atEnd && !session.hasNewer) null else last)
            if (!demo && list.isScrollInProgress && !session.busy) {
                val bottom = rows.asReversed().firstNotNullOfOrNull { it.seq }
                if (session.hasOlder && first != null && first <= (rows.firstOrNull()?.seq ?: 0L) + 3) session.older()
                else if (session.hasNewer && last != null && bottom != null && last >= bottom - 3) session.newer()
            }
        }
    }
    DisposableEffect(session) { onDispose { session.anchor(null) } }
    val answer: (ChiefBubble) -> Unit = { target ->
        reply = target
        focus.requestFocus()
        jumpToEnd()
    }
    fun share(text: String) {
        val share = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text)
        runCatching { context.startActivity(Intent.createChooser(share, null)) }
            .onFailure { session.notice = "No sharing app is available." }
    }
    fun submit() {
        if (!ready) return
        val outgoing = ChiefDraft(draft.text.trim(), file, reply?.id)
        if (!session.send(outgoing)) return
        if (!demo && Build.VERSION.SDK_INT >= 33 && !prefs.getBoolean("askedNotifications", false) &&
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
        if (embedded) composition?.submitted?.invoke()
        draft = TextFieldValue()
        file = null
        reply = null
        jumpToEnd()
    }
    fun send() {
        if (!ready) return
        if (!session.agreed) consent = true
        else submit()
    }
    LaunchedEffect(newest?.id, session.typing, session.stream) {
        if (atEnd || newest?.mine == true) list.scrollToItem(0)
    }
    val lifecycle = (context as? LifecycleOwner)?.lifecycle
    DisposableEffect(lifecycle, session, embedded) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) session.visible = true
            if (event == Lifecycle.Event.ON_PAUSE) session.visible = false
        }
        if (!embedded) lifecycle?.addObserver(observer)
        onDispose {
            session.visible = false
            lifecycle?.removeObserver(observer)
        }
    }
    LaunchedEffect(newest?.seq, atEnd, session.visible, embedded) {
        if (!embedded && atEnd && session.visible && newest?.mine == false) newest.seq?.let(session::read)
    }
    LaunchedEffect(draft.text.isNotBlank(), session.canSend) {
        if (session.canSend) session.signalTyping(draft.text.isNotBlank())
    }
    val keyboard = LocalSoftwareKeyboardController.current
    LaunchedEffect(Unit) {
        if (initialDraft.isNotEmpty() || demo && scene in setOf("chief-keyboard", "chief-turn-failed")) {
            focus.requestFocus()
            keyboard?.show()
        }
    }
    if (demo && scene == "chief-media") ChiefDraftMediaDemo { file = it }
    ChiefFilePicker(pickingFile) { uri -> pickingFile = false; if (uri != null) file = uri }
    ChiefMediaPicker(picking) { uri -> picking = false; if (uri != null) file = uri }

    Column(Modifier.fillMaxSize().background(colors.background)
        .then(if (composition == null) Modifier.statusBarsPadding() else Modifier)) {
        Box(Modifier.fillMaxWidth().weight(1f)) {
            LazyColumn(
                state = list, reverseLayout = true,
                contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = if (embedded) 10.dp else 106.dp, bottom = 10.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp, Alignment.Bottom),
                modifier = Modifier.fillMaxSize().testTag("chief.transcript").pointerInput(embedded, session.primary) {
                    if (embedded || !session.primary) return@pointerInput
                    var distance = 0f
                    detectHorizontalDragGestures(
                        onDragStart = { distance = 0f },
                        onDragEnd = { if (distance >= 72.dp.toPx()) showMenu() },
                    ) { _, amount -> distance += amount }
                },
            ) {
                if (session.hasNewer) item {
                    TextButton(onClick = { session.newer() }, enabled = !session.busy, modifier = Modifier.fillMaxWidth()) {
                        Text(if (session.busy) "Loading…" else "Load newer messages")
                    }
                }
                if (session.typing || session.stream.isNotBlank()) item {
                    Text(session.stream.ifEmpty { "•••" },
                        Modifier.clip(RoundedCornerShape(18.dp)).background(capsule).padding(14.dp, 9.dp)
                            .semantics { contentDescription = "$title is typing" },
                        color = colors.onBackground)
                }
                items(rows.asReversed(), key = { it.id }) { row ->
                    val quote = row.replyTo?.let { id -> indexed[id]?.body ?: "Original message" }
                    CompositionLocalProvider(LocalChiefColors provides paint) {
                        ChiefMessageRow(
                            row, session, quote, accent, zoom, offset,
                            showRead = row.mine && row == newest && (row.seq ?: Long.MAX_VALUE) <= session.peerRead,
                            move = { movement = it }, reply = { answer(row) }, options = { actions = row },
                        )
                    }
                }
                if (session.hasOlder) item {
                    TextButton(onClick = session::older, enabled = !session.busy, modifier = Modifier.fillMaxWidth()) {
                        Text(if (session.busy) "Loading…" else "Load earlier messages")
                    }
                }
            }
            if (rows.isEmpty()) {
                Column(Modifier.align(Alignment.Center).padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    when (session.state) {
                        ChiefState.LOADING -> CmuxSpinner(Modifier.size(24.dp), role = "page")
                        ChiefState.OFFLINE -> {
                            Icon(Icons.Default.Computer, null, Modifier.size(42.dp), tint = colors.onSurfaceVariant)
                            Text(offlineMac?.title ?: "Waiting for your Mac…", Modifier.padding(top = 14.dp),
                                fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
                            offlineMac?.let { Text(it.text, textAlign = TextAlign.Center, color = colors.onSurfaceVariant) }
                            TextButton(onClick = { open("devices") }) { Text("Devices") }
                            TextButton(onClick = reconnect) { Text("Try Again") }
                        }
                        ChiefState.FAILED -> {
                            Text("Open Chief on your Mac, then try again.", textAlign = TextAlign.Center)
                            TextButton(onClick = reconnect) { Text("Try Again") }
                        }
                        else -> Text("Start a conversation", color = colors.onSurfaceVariant)
                    }
                }
            }
            val thumb = colors.onBackground.copy(alpha = .45f)
            if (list.isScrollInProgress) Canvas(Modifier.fillMaxSize()
                .padding(top = if (embedded) 0.dp else 98.dp, end = 3.dp).testTag("chief.scrollTrack")) {
                val visible = list.layoutInfo.visibleItemsInfo.mapNotNull { indexed[it.key as? String]?.seq }
                if (visible.isEmpty()) return@Canvas
                val range = reached.thumb(visible.min(), visible.max())
                val height = ((range.endInclusive - range.start) * size.height).coerceAtLeast(20.dp.toPx())
                val y = (range.start * size.height).coerceAtMost((size.height - height).coerceAtLeast(0f))
                drawRoundRect(thumb, androidx.compose.ui.geometry.Offset(size.width - 3.dp.toPx(), y),
                    androidx.compose.ui.geometry.Size(3.dp.toPx(), height), androidx.compose.ui.geometry.CornerRadius(2.dp.toPx()))
            }
            if (!atEnd || session.hasNewer) ChiefCircle("Jump to latest", Icons.Default.KeyboardArrowDown, jumpToEnd,
                Modifier.align(Alignment.BottomEnd).padding(12.dp))
            if (!embedded) {
                val shade = colors.background
                Box(Modifier.fillMaxWidth().height(94.dp).background(
                    Brush.verticalGradient(listOf(shade.copy(alpha = .9f), shade.copy(alpha = .48f), Color.Transparent))))
                Box(Modifier.fillMaxWidth().height(6.dp).testTag("chief.loadedTop")
                    .clickable(onClickLabel = "Scroll to first loaded message") {
                        if (rows.isNotEmpty()) scope.launch { list.scrollToItem(rows.lastIndex) }
                    })
                Row(Modifier.fillMaxWidth().testTag("chief.header").padding(horizontal = 16.dp, vertical = 6.dp),
                    horizontalArrangement = Arrangement.SpaceBetween) {
                    if (composition?.primary ?: session.primary) ChiefCircle("Open teams", Icons.Default.Menu, leading)
                    else ChiefCircle("Conversations", Icons.Default.ChevronLeft, leading)
                    Box {
                        ChiefCircle("More", Icons.Default.MoreHoriz, { more = true })
                        DropdownMenu(expanded = more, onDismissRequest = { more = false }) {
                            @Composable fun action(label: String, click: () -> Unit) {
                                DropdownMenuItem(text = { Text(label) }, onClick = { more = false; click() })
                            }
                            action("New Message") { open("chief-compose") }
                            action("Conversations") { open("chief-home") }
                            if (session.primary && workspaces.macs.size > 1) action("Chief on Another Mac") { macPicker = true }
                            action("Chief Info") { settings = true }
                            action("Invite to cmux") { share("I’m using cmux to run my coding agents from my phone. Try it: https://cmux.com") }
                            if (demo || session.conversationId != null) action("Chat Colors…") { palette = true }
                            HorizontalDivider()
                            action("Zoom In") { zoom = (zoom + .1f).coerceAtMost(2f) }
                            action("Zoom Out") { zoom = (zoom - .1f).coerceAtLeast(.75f) }
                            action("Actual Size") { zoom = 1f }
                            HorizontalDivider()
                            action("Report a Response…") {
                                val report = Uri.parse("mailto:founders@cmux.com?subject=Report%20a%20Chief%20response")
                                runCatching { context.startActivity(Intent(Intent.ACTION_SENDTO, report)) }
                                    .onFailure { session.notice = "Contact support at cmux.com/support." }
                            }
                        }
                    }
                }
                Column(Modifier.align(Alignment.TopCenter).padding(top = 6.dp).clickable { settings = true },
                    horizontalAlignment = Alignment.CenterHorizontally) {
                    Box(Modifier.size(60.dp).clip(CircleShape).background(Brush.verticalGradient(
                        if (darkMode) listOf(Color(0xff585369), Color(0xff302747)) else listOf(Color(0xffb9c9e7), Color(0xff7486c2))
                    )), contentAlignment = Alignment.Center) {
                        Text(session.engine.avatar, color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 28.sp)
                    }
                    Row(Modifier.offset(y = (-4).dp).clip(CircleShape).background(capsule.copy(alpha = .9f))
                        .padding(horizontal = 12.dp, vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text(title, fontWeight = FontWeight.SemiBold, fontSize = 17.sp, maxLines = 1,
                            overflow = TextOverflow.Ellipsis, modifier = Modifier.widthIn(max = 160.dp))
                        Icon(Icons.Default.ChevronRight, null, Modifier.size(15.dp), tint = colors.onSurfaceVariant)
                    }
                    if (rows.isNotEmpty() && !session.canSend) Text(offlineMac?.title ?: "Reconnecting…",
                        color = colors.onSurfaceVariant, fontSize = 12.sp)
                }
            }
            val failureId = newest?.id?.takeIf { !embedded && session.canSend && retryTurn != null }
            var dismissed by remember(failureId) { mutableStateOf(false) }
            LaunchedEffect(failureId) {
                if (failureId != null) {
                    // Same lifetime as CmuxMobileToast with an action.
                    kotlinx.coroutines.delay(8_000)
                    dismissed = true
                }
            }
            if (failureId != null && retryTurn != null && !dismissed) {
                // Float the failure over history. Inserting a row above the
                // composer would move the latest reply when the failure clears.
                val shape = RoundedCornerShape(21.dp)
                val ink = if (darkMode) Color.White else Color.Black
                val glass = if (darkMode) Color(0xff343438) else Color(0xfff9f9fa)
                Row(Modifier.align(Alignment.TopCenter).padding(start = 16.dp, end = 16.dp, top = 106.dp)
                    .fillMaxWidth().testTag("chief.failure").clip(shape)
                    .background(glass.copy(alpha = .92f))
                    .border(.75.dp, ink.copy(alpha = .13f), shape)
                    .pointerInput(failureId) {
                        var dx = 0f
                        var dy = 0f
                        detectDragGestures(
                            onDragStart = { dx = 0f; dy = 0f },
                            onDragEnd = { if (dy <= -40.dp.toPx() || kotlin.math.abs(dx) >= 60.dp.toPx()) dismissed = true },
                        ) { _, delta -> dx += delta.x; dy += delta.y }
                    }
                    .clickable(onClickLabel = "Dismiss") { dismissed = true }
                    .padding(start = 15.dp, end = 5.dp), verticalAlignment = Alignment.Top) {
                    Icon(Icons.Outlined.WarningAmber, null, Modifier.padding(top = 8.dp).size(16.dp), tint = ink)
                    Column(Modifier.weight(1f).padding(start = 8.dp, top = 7.dp, bottom = 7.dp)) {
                        val titleId = when (newest?.failedTurn) {
                            "Chief’s model is busy." -> R.string.ios_chief_mobile_chief_failure_busytitle
                            "Chief couldn’t reach its model." -> R.string.ios_chief_mobile_chief_failure_unreachabletitle
                            "Sign in to Chief’s model on your Mac." -> R.string.ios_chief_mobile_chief_failure_signintitle
                            else -> R.string.ios_chief_mobile_chief_failure_othertitle
                        }
                        Text(stringResource(titleId), color = ink, fontWeight = FontWeight.SemiBold,
                            fontSize = 13.sp, lineHeight = 17.sp)
                        Text(stringResource(R.string.ios_chief_mobile_chief_failure_detail),
                            color = if (darkMode) Color(0xffb1b1b8) else Color(0xff626268),
                            fontSize = 13.sp, lineHeight = 17.sp)
                    }
                    Box(Modifier.clip(CircleShape).clickable {
                        if (session.agreed) {
                            session.send(retryTurn)
                            jumpToEnd()
                        } else retryConfirm = true
                    }.heightIn(min = 48.dp).padding(horizontal = 11.dp, vertical = 7.dp)) {
                        Text("Try Again", color = ink, fontSize = 13.sp, lineHeight = 17.sp,
                            fontWeight = FontWeight.SemiBold)
                    }
                }
            }
        }
        session.notice?.let { notice ->
            Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(notice, Modifier.weight(1f), color = colors.error)
                IconButton(onClick = { session.notice = null }) { Icon(Icons.Default.Close, "Dismiss") }
            }
        }
        if (skills.isNotEmpty()) LazyColumn(Modifier.fillMaxWidth().heightIn(max = 180.dp).padding(horizontal = 16.dp)) {
            items(skills) { item ->
                Column(Modifier.fillMaxWidth().clickable {
                    val value = "/" + item.name + draft.text.dropWhile { !it.isWhitespace() }.ifEmpty { " " }
                    draft = TextFieldValue(value, TextRange(item.name.length + 2))
                    focus.requestFocus()
                }.padding(vertical = 8.dp)) {
                    Text("/${item.name}", fontWeight = FontWeight.SemiBold)
                    Text(item.detail, color = colors.onSurfaceVariant, fontSize = 13.sp)
                }
            }
        }
        file?.let { ChiefMediaPreview(it, onClear = { file = null }) }
        reply?.let { target ->
            Row(Modifier.padding(horizontal = 24.dp), verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Default.Reply, null, tint = colors.primary)
                Text(target.body, Modifier.weight(1f).padding(start = 8.dp), maxLines = 1, overflow = TextOverflow.Ellipsis)
                IconButton(onClick = { reply = null }) { Icon(Icons.Default.Close, "Cancel reply") }
            }
        }
        Row(Modifier.fillMaxWidth().testTag("chief.controls").padding(horizontal = 26.dp, vertical = 3.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.Bottom) {
            Box {
                ChiefCircle("Add", Icons.Default.Add, { plus = true })
                DropdownMenu(expanded = plus, onDismissRequest = { plus = false }) {
                    DropdownMenuItem(text = { Text("Photos and videos") }, onClick = { plus = false; picking = true })
                    DropdownMenuItem(text = { Text("Files") }, onClick = { plus = false; pickingFile = true })
                    if (!embedded && BuildConfig.DEBUG && (demo || prefs.getBoolean("calls", false) ||
                            prefs.getBoolean("voice", false))) DropdownMenuItem(text = { Text("Call Chief") }, onClick = { plus = false; open("chief-call") })
                    DropdownMenuItem(text = { Text("Skills") }, onClick = {
                        plus = false
                        draft = TextFieldValue("/" + draft.text.removePrefix("/"), TextRange(1))
                        focus.requestFocus()
                    })
                }
            }
            Row(Modifier.weight(1f).testTag("chief.field").heightIn(min = 42.dp).clip(RoundedCornerShape(22.dp))
                .background(capsule).border(.5.dp, colors.onBackground.copy(alpha = .14f), RoundedCornerShape(22.dp))
                .padding(start = 16.dp, end = 5.dp), verticalAlignment = Alignment.CenterVertically) {
                BasicTextField(
                    draft, { draft = it }, Modifier.weight(1f).testTag("chief.composer").focusRequester(focus).padding(vertical = 8.dp),
                    maxLines = 16, textStyle = MaterialTheme.typography.bodyLarge.copy(color = colors.onBackground, fontSize = 17.sp),
                    cursorBrush = SolidColor(colors.primary),
                    decorationBox = { inner ->
                        Box { if (draft.text.isEmpty()) Text("Message $title", color = colors.onSurfaceVariant, fontSize = 17.sp); inner() }
                    },
                )
                if (ready) IconButton(onClick = ::send, modifier = Modifier.size(32.dp).background(accent, CircleShape)) {
                    Icon(Icons.Default.ArrowUpward, stringResource(R.string.ios_voice_chieflive_button_send), tint = Color.White)
                } else if (session.typing || session.stream.isNotEmpty()) {
                    IconButton(onClick = session::stop, modifier = Modifier.size(32.dp)) {
                        Icon(Icons.Default.StopCircle, "Stop")
                    }
                }
            }
        }
    }

    LaunchedEffect(zoom) { prefs.edit().putFloat("chief.zoom", zoom).apply() }
    if (palette) ChiefColorSheet(paint, change = {
        paint = it
        prefs.edit().putString(paintKey, it.takeIf { value -> value != ChiefColors() }?.encode()).apply()
    }, close = { palette = false })
    if (macPicker) ModalBottomSheet(onDismissRequest = { macPicker = false }) {
        Column(Modifier.verticalScroll(rememberScrollState()).padding(20.dp)) {
            Text("Chief on Another Mac", style = MaterialTheme.typography.titleLarge)
            workspaces.macs.forEach { device ->
                val selected = device.id == if (demo) workspaces.preferredMac else session.macId
                Row(Modifier.fillMaxWidth().clickable {
                    if (demo) workspaces.preferredMac = device.id else live.selectMac(device.id)
                    macPicker = false
                }.padding(vertical = 14.dp), verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Default.Computer, null)
                    Column(Modifier.weight(1f).padding(horizontal = 12.dp)) {
                        Text(device.name)
                        if (!device.online) Text(stringResource(R.string.ios_model_mobile_presence_offline), color = colors.onSurfaceVariant)
                    }
                    if (selected) Icon(Icons.Default.Check, "Current Mac")
                }
            }
        }
    }
    if (consent || retryConfirm) AlertDialog(
        onDismissRequest = { consent = false; retryConfirm = false }, title = { Text(stringResource(R.string.ios_chief_mobile_chief_aiconsent_title)) },
        text = {
            Column {
                Text("To answer, Chief sends what you write, attach or say to ${session.engine.providerLabel}. " +
                    "These services process it to write replies. You can turn sharing off in Chief’s info.")
                TextButton(onClick = {
                    val policy = Uri.parse("https://cmux.com/privacy-policy")
                    runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, policy)) }
                        .onFailure { session.notice = "Privacy Policy is at cmux.com/privacy-policy." }
                }) { Text("Privacy Policy") }
            }
        },
        confirmButton = {
            TextButton(onClick = {
                session.grantConsent()
                if (retryConfirm && retryTurn != null) session.send(retryTurn) else submit()
                retryConfirm = false
                consent = false
            }, enabled = if (retryConfirm) session.canSend && retryTurn != null else ready) { Text(stringResource(R.string.ios_chief_mobile_chief_aiconsent_agree)) }
        },
        dismissButton = { TextButton(onClick = { consent = false; retryConfirm = false }) { Text("Not Now") } },
    )
    if (settings) ModalBottomSheet(onDismissRequest = { settings = false }) {
        ChiefInfo(session, title, open = { settings = false; open(it) })
    }
    actions?.let { row ->
        ChiefActions(session, row, reply = { answer(row) }, dismiss = { actions = null }, open = open,
            quote = { selection ->
                val value = chiefQuote(selection, draft.text)
                draft = TextFieldValue(value, TextRange(value.length))
                answer(row)
            })
    }
    BackHandler(reply != null && actions == null && !settings) { reply = null }
}

@Composable
private fun ChiefCircle(label: String, icon: androidx.compose.ui.graphics.vector.ImageVector,
                        click: () -> Unit, modifier: Modifier = Modifier) {
    IconButton(click, modifier.size(44.dp).clip(CircleShape).background(capsule.copy(alpha = .92f))
        .border(.5.dp, colors.onBackground.copy(alpha = .14f), CircleShape)) {
        Icon(icon, label, tint = colors.onBackground, modifier = Modifier.size(if (label == "Add") 28.dp else 23.dp))
    }
}
