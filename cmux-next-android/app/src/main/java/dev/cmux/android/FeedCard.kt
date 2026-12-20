package dev.cmux.android

import android.text.format.DateUtils
import androidx.compose.foundation.border
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.spring
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.layout.positionInParent
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.roundToInt

/** A release can invoke only the outer action. An approval always requires a separate tap. */
internal fun feedSwipeResult(distance: Float, width: Int, reveal: Float, actions: List<FeedAction>): FeedAction? {
    if (distance < maxOf(reveal, width * .68f)) return null
    return actions.firstOrNull()?.takeIf {
        it == FeedAction.DENY || it == FeedAction.DECLINE || it == FeedAction.DONE
    }
}

@Composable
private fun FeedSwipe(
    enabled: Boolean,
    actions: List<FeedAction>,
    revealed: Boolean,
    reveal: (Boolean) -> Unit,
    dispatch: (FeedAction) -> Unit,
    content: @Composable () -> Unit,
) {
    val palette = MaterialTheme.colorScheme
    val tray = (actions.size * 82).dp
    val width = with(LocalDensity.current) { tray.toPx() }
    var dragged by remember { mutableStateOf<Float?>(null) }
    val resting by animateFloatAsState(
        targetValue = dragged ?: if (revealed) width else 0f,
        animationSpec = if (dragged != null) snap() else spring(stiffness = 720f),
        label = "Feed actions",
    )
    val currentReveal by rememberUpdatedState(reveal)
    val currentAction by rememberUpdatedState(dispatch)
    Box(Modifier.fillMaxWidth().clipToBounds()) {
        if (revealed || dragged != null || resting > 0f) {
            val outer = when (actions.first()) {
                FeedAction.DENY, FeedAction.ALWAYS_DENY, FeedAction.DECLINE -> Color(0xffd53131)
                FeedAction.DONE -> Color(0xff9045d0)
                FeedAction.ALLOW, FeedAction.ALWAYS_ALLOW -> Color(0xff19844b)
                else -> palette.primary
            }
            Box(Modifier.matchParentSize().background(outer), contentAlignment = Alignment.CenterEnd) {
                Row(Modifier.width(tray).fillMaxHeight()) {
                    actions.asReversed().forEach { action ->
                        val color = when (action) {
                            FeedAction.ALLOW, FeedAction.ALWAYS_ALLOW -> Color(0xff19844b)
                            actions.first() -> outer
                            else -> palette.primary
                        }
                        Column(
                            Modifier.weight(1f).fillMaxHeight().testTag("feed.swipe.${action.name}").background(color)
                                .clickable(enabled = enabled && revealed, role = Role.Button) {
                                    currentReveal(false)
                                    currentAction(action)
                                },
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.Center,
                        ) {
                            Icon(when (action) {
                                FeedAction.ALLOW, FeedAction.ALWAYS_ALLOW -> Icons.Outlined.VerifiedUser
                                FeedAction.DECLINE, FeedAction.DENY, FeedAction.ALWAYS_DENY -> Icons.Outlined.Close
                                FeedAction.READ -> Icons.Outlined.Drafts
                                FeedAction.UNREAD -> Icons.Outlined.MarkEmailUnread
                                FeedAction.DONE -> Icons.Outlined.Check
                                else -> Icons.Outlined.Reply
                            }, null, tint = Color.White)
                            Text(action.title, fontSize = 13.sp, color = Color.White)
                        }
                    }
                }
            }
        }
        Box(
            Modifier.fillMaxWidth().absoluteOffset { IntOffset(-(dragged ?: resting).roundToInt(), 0) }
                .background(palette.background)
                .pointerInput(actions, revealed, enabled, width) {
                    if (!enabled) return@pointerInput
                    detectHorizontalDragGestures(
                        onDragStart = { dragged = if (revealed) width else 0f },
                        onDragCancel = { dragged = null },
                        onDragEnd = {
                            val travel = dragged ?: 0f
                            val full = feedSwipeResult(travel, size.width, width, actions)
                            dragged = null
                            currentReveal(full == null && travel >= width / 3)
                            if (full != null) currentAction(full)
                        },
                    ) { _, delta ->
                        dragged = ((dragged ?: 0f) - delta).coerceIn(0f, size.width.toFloat())
                    }
                },
        ) {
            // The covered card cannot compete with the revealed tray for a
            // "Deny" tap or expose a second approval through accessibility.
            Box(if (revealed) Modifier.clearAndSetSemantics {} else Modifier) { content() }
            if (revealed) Box(Modifier.matchParentSize().clickable(onClickLabel = "Close actions") { reveal(false) })
        }
    }
}

@Composable
internal fun FeedCard(
    post: FeedPost,
    read: Boolean,
    pending: Boolean,
    replying: Boolean,
    revealed: Boolean,
    replies: List<String>,
    failure: String?,
    reveal: (Boolean) -> Unit,
    action: (FeedAction) -> Unit,
    answer: (Map<String, AgentAnswer>) -> Unit,
    reply: (String) -> Unit,
    initiallyExpanded: Boolean = false,
    permissionAnchor: ((Int) -> Unit)? = null,
) {
    val palette = MaterialTheme.colorScheme
    val muted = palette.onSurfaceVariant
    var menuOpen by remember { mutableStateOf(false) }
    val swipe = post.swipeActions(read)
    val openLabel = when {
        post.macRequest == null -> "Open tab"
        post.hasDestination -> "Open link"
        else -> "Mark as read"
    }
    FeedSwipe(!pending && !replying, swipe, revealed, reveal, action) {
        Row(
            Modifier.fillMaxWidth().testTag("feed.row.${post.id}")
                .semantics {
                    customActions = swipe.map { a -> CustomAccessibilityAction(a.title) {
                        if (!pending) action(a)
                        !pending
                    } }
                }
                .clickable(onClickLabel = openLabel) { action(if (post.hasDestination) FeedAction.OPEN else FeedAction.READ) }
                .padding(horizontal = 16.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Box(Modifier.padding(top = 12.dp).size(40.dp).background(palette.surfaceVariant, CircleShape),
                contentAlignment = Alignment.Center) {
                when {
                    post.terminal -> Icon(Icons.Outlined.Terminal, null)
                    feedAgentKind(post.name) != null -> FeedAgentMark(post.name)
                    else -> Text(post.name.take(1), fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
                }
                if (!read) Box(
                    Modifier.align(Alignment.TopEnd).offset(x = 2.dp, y = (-2).dp)
                        .size(9.dp).background(palette.onBackground, CircleShape)
                        .border(2.dp, palette.background, CircleShape)
                        .semantics { contentDescription = "Unread" },
                )
            }
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    val seconds = (System.currentTimeMillis() - post.createdAt) / 1000
                    val age = when {
                        seconds < 45 -> "now"
                        seconds < 3600 -> "${(seconds / 60).coerceAtLeast(1L)}m"
                        seconds < 86400 -> "${seconds / 3600}h"
                        else -> "${seconds / 86400}d"
                    }
                    val spokenDate = DateUtils.formatDateTime(androidx.compose.ui.platform.LocalContext.current,
                        post.createdAt, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_SHOW_TIME)
                    Row(Modifier.weight(1f), verticalAlignment = Alignment.CenterVertically) {
                        Text(
                            post.name, fontWeight = FontWeight.SemiBold, fontSize = 15.sp, maxLines = 1,
                            overflow = TextOverflow.Ellipsis, modifier = Modifier.widthIn(max = 100.dp),
                        )
                        val place = if (post.macRequest != null) post.mac else post.place
                        Text(
                            " · $place", color = muted, fontSize = 15.sp,
                            modifier = Modifier.weight(1f, fill = false).semantics {
                                contentDescription = if (post.macRequest == null) "$place, ${post.mac}" else place
                            }, maxLines = 1, overflow = TextOverflow.Ellipsis,
                        )
                        Text(" · $age", fontSize = 15.sp, color = muted, maxLines = 1,
                            modifier = Modifier.clearAndSetSemantics { contentDescription = spokenDate })
                    }
                    Box {
                        IconButton(onClick = { menuOpen = true }, modifier = Modifier.size(44.dp)) {
                            Icon(Icons.Outlined.MoreHoriz, "Event actions", tint = muted)
                        }
                        DropdownMenu(menuOpen, { menuOpen = false }) {
                            val options = listOfNotNull(FeedAction.OPEN.takeIf { post.hasDestination },
                                FeedAction.COPY, FeedAction.SHARE, if (read) FeedAction.UNREAD else FeedAction.READ,
                                FeedAction.DONE, FeedAction.MUTE.takeIf { post.workspaceId.isNotEmpty() })
                            options.forEach { option ->
                                val label = when (option) {
                                    FeedAction.READ -> "Mark as read"
                                    FeedAction.UNREAD -> "Mark as unread"
                                    FeedAction.OPEN -> openLabel
                                    else -> option.title
                                }
                                DropdownMenuItem(text = { Text(label) }, enabled = !pending, onClick = {
                                    menuOpen = false
                                    action(option)
                                })
                            }
                        }
                    }
                }
                post.quote?.let { quote ->
                    var expanded by rememberSaveable(post.id) { mutableStateOf(false) }
                    val side = if (post.fromAgent) Alignment.Start else Alignment.End
                    Column(Modifier.fillMaxWidth().padding(
                        start = if (post.fromAgent) 0.dp else 28.dp,
                        end = if (post.fromAgent) 28.dp else 0.dp,
                    ), horizontalAlignment = side) {
                        Text(if (post.fromAgent) "Asked you" else "↩ You", color = muted, fontSize = 11.sp)
                        Text(
                            quote,
                            Modifier.clip(RoundedCornerShape(16.dp)).background(palette.surfaceVariant)
                                .clickable { expanded = !expanded }.animateContentSize().padding(12.dp, 8.dp),
                            maxLines = if (expanded) Int.MAX_VALUE else 3, overflow = TextOverflow.Ellipsis,
                            color = muted, fontSize = 15.sp, lineHeight = 20.sp,
                        )
                    }
                }
                post.label?.let {
                    Row(
                        Modifier.background(palette.surface, CircleShape).padding(10.dp, 3.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        if (post.row.kind == AgentRowKind.QUESTION) Icon(Icons.Outlined.HelpOutline, null, Modifier.size(14.dp))
                        else Box(Modifier.size(7.dp).background(
                            if (post.row.kind == AgentRowKind.FAILED) palette.error else Color(0xffff9f0a), CircleShape,
                        ))
                        Spacer(Modifier.width(6.dp))
                        Text(it, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                    }
                }
                if (post.row.text.isNotBlank()) FeedBody(post.row, initiallyExpanded, post.macRequest)
                when {
                    pending -> Row(verticalAlignment = Alignment.CenterVertically) {
                        CmuxSpinner(Modifier.size(18.dp), strokeWidth = 2.dp, role = "button")
                        Text("Sending…", Modifier.padding(start = 8.dp), color = muted)
                    }
                    post.row.resolved != null -> Text(post.row.resolved, fontSize = 15.sp, color = muted)
                    post.macRequest != null -> if (!post.hasDestination) Text(
                        "Continue on ${post.mac}.", color = muted, fontSize = 15.sp,
                    )
                    post.needsInput -> Button(onClick = { action(FeedAction.OPEN) }) { Text("Open in Terminal") }
                    post.row.kind == AgentRowKind.QUESTION -> {
                        val owner = if (LocalDemo.current || post.terminal) null
                            else LocalLive.current.draftOwner(post.sourceMac, post.tabId)
                        AgentQuestionCard(post.row, answer, owner)
                        if (post.terminal) Button(onClick = { action(FeedAction.OPEN) }) { Text("Open in Terminal") }
                    }
                    post.row.kind == AgentRowKind.PERMISSION -> FeedPermissionCard(post, permissionAnchor, action)
                }
                if (failure != null) {
                    Text(failure, color = palette.error, fontSize = 14.sp)
                    if (post.acceptsDecision(FeedAction.DECLINE)) {
                        TextButton(onClick = { action(FeedAction.DECLINE) }) {
                            Text("Decline", color = palette.error)
                        }
                    }
                }
                if (replies.isNotEmpty()) {
                    Text("You replied", color = muted, fontSize = 13.sp, modifier = Modifier.align(Alignment.End))
                    for (message in replies) Text(message,
                        Modifier.align(Alignment.End).background(palette.surface, RoundedCornerShape(16.dp)).padding(12.dp, 8.dp))
                }
                if (replying) FeedReply(post.id, pending, reply)
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    val buttons = listOfNotNull(
                        if (post.takesReply) FeedAction.REPLY to Icons.Outlined.ChatBubbleOutline else null,
                        if (post.hasDestination) FeedAction.OPEN to Icons.Outlined.OpenInNew else null,
                        FeedAction.COPY to Icons.Outlined.ContentCopy,
                        FeedAction.SHARE to Icons.Outlined.Share,
                    )
                    for ((event, icon) in buttons) {
                        Row(
                            modifier = Modifier.testTag("feed.action.${post.id}.${event.name}")
                                .heightIn(min = 44.dp).weight(1f, fill = false)
                                .clickable(enabled = !pending || event != FeedAction.REPLY, role = Role.Button) { action(event) },
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Icon(icon, null, Modifier.size(16.dp), tint = muted)
                            Text(event.title, fontSize = 13.sp, color = muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                    }
                }
                HorizontalDivider(color = palette.outlineVariant, thickness = .5.dp)
            }
        }
    }
}

@Composable
private fun FeedPermissionCard(post: FeedPost, anchor: ((Int) -> Unit)?, action: (FeedAction) -> Unit) {
    val palette = MaterialTheme.colorScheme
    val clipboard = LocalClipboardManager.current
    val command = post.row.detail
    val offered = post.permissionActions()
    val measure = if (anchor == null) Modifier else Modifier.onGloballyPositioned {
        anchor(it.positionInParent().y.roundToInt())
    }
    Column(Modifier.fillMaxWidth().then(measure), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (command.isNotBlank()) {
            val lineCount = remember(command) { command.count { it == '\n' } + 1 }
            var expanded by rememberSaveable(post.id, post.row.permissionFingerprint) { mutableStateOf(false) }
            val capped = !expanded && with(LocalDensity.current) { 19.sp.toDp() * lineCount + 20.dp > 120.dp }
            Column(Modifier.fillMaxWidth().background(palette.surface, RoundedCornerShape(14.dp))) {
                Row(Modifier.padding(horizontal = 16.dp).heightIn(min = 40.dp),
                    verticalAlignment = Alignment.CenterVertically) {
                    Text("Command", Modifier.weight(1f), fontWeight = FontWeight.Medium,
                        fontSize = 13.sp, color = palette.onSurfaceVariant)
                    IconButton(onClick = { clipboard.setText(AnnotatedString(command)) }, modifier = Modifier.size(40.dp)) {
                        Icon(Icons.Outlined.ContentCopy, "Copy command", Modifier.size(18.dp))
                    }
                }
                Box(Modifier.fillMaxWidth().then(if (capped) Modifier.height(80.dp) else Modifier)) {
                    SelectionContainer {
                        Text(command, Modifier.horizontalScroll(rememberScrollState()).padding(16.dp, 4.dp, 16.dp, 16.dp),
                            fontFamily = FontFamily.Monospace, fontSize = 13.sp, lineHeight = 19.sp)
                    }
                    if (capped) Box(Modifier.matchParentSize().background(
                        Brush.verticalGradient(listOf(Color.Transparent, palette.surface))),
                        contentAlignment = Alignment.BottomCenter) {
                        TextButton(onClick = { expanded = true }) { Text("Show all $lineCount lines", color = palette.onSurface) }
                    }
                }
            }
        }
        if (offered.isEmpty()) Button(onClick = { action(FeedAction.OPEN) }) { Text("Open tab") }
        for (choices in offered.chunked(2)) {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                for (choice in choices) {
                    val primary = choice == FeedAction.ALLOW
                    val destructive = choice == FeedAction.DENY || choice == FeedAction.ALWAYS_DENY
                    val label = if (primary) "Allow once" else choice.title
                    var confirm by remember(post, choice) { mutableStateOf(false) }
                    Button(
                        onClick = {
                            if (post.terminal && choice == FeedAction.ALWAYS_ALLOW) confirm = true
                            else action(choice)
                        },
                        modifier = Modifier.weight(1f).heightIn(min = 44.dp)
                            .testTag("feed.permission.${post.id}.${choice.name}"),
                        colors = ButtonDefaults.buttonColors(
                            containerColor = if (primary) palette.onBackground else palette.surfaceVariant,
                            contentColor = when {
                                destructive -> palette.error
                                primary -> palette.background
                                else -> palette.onSurface
                            },
                        ),
                        shape = CircleShape,
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 8.dp),
                    ) { Text(label, fontWeight = FontWeight.SemiBold, fontSize = 17.sp, lineHeight = 21.sp) }
                    if (confirm) AlertDialog(
                        onDismissRequest = { confirm = false },
                        title = { Text("Always allow this action?") },
                        text = { Text(command.ifBlank { post.row.text }) },
                        dismissButton = { TextButton(onClick = { confirm = false }) {
                            Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel))
                        } },
                        confirmButton = { TextButton(onClick = { confirm = false; action(choice) }) { Text(label) } },
                    )
                }
                if (offered.size > 1 && choices.size == 1) Spacer(Modifier.weight(1f))
            }
        }
    }
}

@Composable
private fun FeedBody(row: AgentRow, initiallyExpanded: Boolean, request: MacFeedRequest?) {
    var expanded by rememberSaveable(row.id) { mutableStateOf(initiallyExpanded) }
    val cap = with(LocalDensity.current) { 224.sp.toDp() }
    val limit = with(LocalDensity.current) { cap.roundToPx() }
    var height by remember(row.text) { mutableIntStateOf(0) }
    Box(Modifier.fillMaxWidth().testTag("feed.body.${row.id}").animateContentSize().clipToBounds()
        .then(if (expanded) Modifier else Modifier.heightIn(max = cap))) {
        val body = Modifier.fillMaxWidth().wrapContentHeight(Alignment.Top, unbounded = true)
            .onSizeChanged { height = it.height }
        if (request == null) AgentMarkdown(row.text, body)
        else {
            // An arbitrary PR title must not add a second, poster-chosen link.
            val linkColor = MaterialTheme.colorScheme.primary
            Text(buildAnnotatedString {
                withStyle(SpanStyle(fontWeight = FontWeight.Bold)) { append(request.title) }
                if (request.linkLabel.isNotEmpty()) {
                    append("\n\n")
                    if (request.url == null) append(request.body)
                    else withStyle(SpanStyle(color = linkColor, textDecoration = TextDecoration.Underline)) {
                        append(request.linkLabel)
                    }
                }
            }, body, fontSize = 17.sp, lineHeight = 25.sp)
        }
        if (!expanded && height > limit) {
            Box(Modifier.fillMaxWidth().height(32.dp).align(Alignment.BottomCenter).background(
                Brush.verticalGradient(listOf(Color.Transparent, MaterialTheme.colorScheme.background)),
            ))
        }
    }
    if (height > limit) {
        Text(if (expanded) "Show less" else "Show more",
            Modifier.clickable { expanded = !expanded }.testTag("feed.row.showMore").padding(vertical = 6.dp),
            fontWeight = FontWeight.SemiBold, fontSize = 15.sp)
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun FeedReply(id: String, sending: Boolean, send: (String) -> Unit) {
    val palette = MaterialTheme.colorScheme
    var draft by rememberSaveable(id) { mutableStateOf("") }
    val focus = remember { FocusRequester() }
    val reveal = remember(id) { BringIntoViewRequester() }
    var focused by remember(id) { mutableStateOf(false) }
    val imeBottom = WindowInsets.ime.getBottom(LocalDensity.current)
    LaunchedEffect(id) { focus.requestFocus() }
    LaunchedEffect(id, imeBottom, focused) {
        if (focused) {
            withFrameNanos { }
            reveal.bringIntoView()
        }
    }
    Row(Modifier.fillMaxWidth().bringIntoViewRequester(reveal).padding(bottom = 8.dp).background(palette.surface, RoundedCornerShape(22.dp)).padding(start = 14.dp),
        verticalAlignment = Alignment.CenterVertically) {
        BasicTextField(
            value = draft,
            onValueChange = { draft = it },
            enabled = !sending,
            maxLines = 5,
            textStyle = LocalTextStyle.current.copy(color = palette.onBackground, fontSize = 16.sp),
            cursorBrush = SolidColor(palette.primary),
            modifier = Modifier.weight(1f).testTag("feed.reply.field.$id").focusRequester(focus)
                .onFocusChanged { focused = it.hasFocus }.semantics { contentDescription = "Reply" },
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
            keyboardActions = KeyboardActions(onSend = { if (draft.isNotBlank() && !sending) send(draft.trim()) }),
            decorationBox = { editor ->
                Box {
                    if (draft.isEmpty()) Text("Reply…", color = palette.onSurfaceVariant)
                    editor()
                }
            },
        )
        IconButton(onClick = { send(draft.trim()) }, modifier = Modifier.testTag("feed.reply.send.$id"),
            enabled = draft.isNotBlank() && !sending) {
            Icon(Icons.Outlined.ArrowCircleUp, stringResource(R.string.ios_voice_chieflive_button_send), tint = palette.primary)
        }
    }
}
