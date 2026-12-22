package dev.cmux.android

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.time.temporal.ChronoUnit
import kotlin.math.roundToInt

/** As with MessagesStamp on iOS, compare calendar days instead of elapsed hours. */
private class HomeStamp {
    private val zone = ZoneId.systemDefault()
    private val today = LocalDate.now(zone)
    private val time = DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT)
    private val weekday = DateTimeFormatter.ofPattern("EEEE")
    private val date = DateTimeFormatter.ofLocalizedDate(FormatStyle.SHORT)

    fun format(instant: Instant): String {
        val local = instant.atZone(zone)
        return when (ChronoUnit.DAYS.between(local.toLocalDate(), today)) {
            0L -> time.format(local)
            1L -> "Yesterday"
            in 2L..6L -> weekday.format(local)
            else -> date.format(local)
        }
    }
}

private data class HomeMenu(val pin: Boolean, val read: Boolean, val delete: Boolean) {
    val visible get() = pin || read || delete
}

@Composable
internal fun ChiefHomeList(
    pinned: List<HomeConversation>,
    rows: List<HomeConversation>,
    revealSearch: () -> Unit,
    choose: (HomeConversation) -> Unit,
    togglePin: (HomeConversation) -> Unit,
    toggleRead: (HomeConversation) -> Unit,
    hide: (HomeConversation) -> Unit,
) {
    val prefs = LocalPrefs.current
    val actions = HomeMenu(
        settingsMenuShown(prefs, "homeRow.pin"),
        settingsMenuShown(prefs, "homeRow.read"),
        settingsMenuShown(prefs, "homeRow.delete"),
    )
    val list = rememberLazyListState()
    val threshold = with(LocalDensity.current) { 48.dp.toPx() }
    val reveal by rememberUpdatedState(revealSearch)
    val pull = remember(list, threshold) {
        object : NestedScrollConnection {
            private var distance = 0f
            override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
                if (source == NestedScrollSource.UserInput) {
                    distance = if (list.canScrollBackward || consumed.y < 0) 0f
                        else (distance + available.y).coerceAtLeast(0f)
                }
                return Offset.Zero
            }

            override suspend fun onPreFling(available: Velocity): Velocity {
                if (distance >= threshold) reveal()
                distance = 0f
                return Velocity.Zero
            }
        }
    }
    val stamp = remember(rows) { HomeStamp() }
    LazyColumn(Modifier.fillMaxSize().nestedScroll(pull), state = list,
        contentPadding = PaddingValues(bottom = 16.dp)) {
        if (pinned.isNotEmpty()) item(key = "pins") {
            Column(Modifier.padding(horizontal = 8.dp, vertical = 6.dp)) {
                pinned.chunked(3).forEach { group ->
                    Row(Modifier.fillMaxWidth()) {
                        group.forEach { row ->
                            key(row.id) {
                                HomeCell(row, Modifier.weight(1f), actions, choose, togglePin, toggleRead, hide) {
                                    PinnedHomeTile(row)
                                }
                            }
                        }
                        repeat(3 - group.size) { Spacer(Modifier.weight(1f)) }
                    }
                }
            }
        }
        items(rows, key = { "row/" + it.id }) { row ->
            HomeCell(row, Modifier.fillMaxWidth(), actions, choose, togglePin, toggleRead, hide) {
                HomeLine(row, row.activity?.let(stamp::format).orEmpty())
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun HomeCell(
    row: HomeConversation,
    modifier: Modifier,
    actions: HomeMenu,
    choose: (HomeConversation) -> Unit,
    togglePin: (HomeConversation) -> Unit,
    toggleRead: (HomeConversation) -> Unit,
    hide: (HomeConversation) -> Unit,
    content: @Composable () -> Unit,
) {
    val palette = MaterialTheme.colorScheme
    val pin = if (row.pinned) "Unpin" else "Pin"
    val read = if (row.unread) "Mark as Read" else "Mark as Unread"
    val threshold = with(LocalDensity.current) { 64.dp.toPx() }
    var menu by remember(row.id) { mutableStateOf(false) }
    var confirmHide by remember(row.id) { mutableStateOf(false) }
    var drag by remember(row.id) { mutableFloatStateOf(0f) }
    val slide by animateFloatAsState(drag, label = "Conversation swipe")
    val pinAction by rememberUpdatedState(newValue = { togglePin(row) })
    val readAction by rememberUpdatedState(newValue = { toggleRead(row) })
    val pinIcon = Icons.Filled.PushPin
    val readIcon = if (row.unread) Icons.Filled.Drafts else Icons.Filled.MarkEmailUnread
    Box(modifier.clipToBounds()) {
        if (slide != 0f) {
            val right = slide > 0
            Box(Modifier.matchParentSize().background(if (right) palette.primary else Color(0xFFBE6400))
                .padding(horizontal = 18.dp), contentAlignment = if (right) Alignment.CenterStart else Alignment.CenterEnd) {
                Icon(if (right) readIcon else pinIcon, null, tint = Color.White)
            }
        }
        Box(Modifier.fillMaxWidth().offset { IntOffset(slide.roundToInt(), 0) }
            .background(palette.background)
            .semantics(mergeDescendants = true) {
                stateDescription = listOfNotNull(
                    "Pinned".takeIf { row.pinned },
                    when {
                        row.unreadCount > 1 -> "${row.unreadCount} unread"
                        row.unread -> "Unread"
                        else -> null
                    },
                    "Muted".takeIf { row.muted },
                ).joinToString(", ")
                customActions = listOf(
                    CustomAccessibilityAction(pin) { pinAction(); true },
                    CustomAccessibilityAction(read) { readAction(); true },
                )
            }
            .pointerInput(row.id, threshold) {
                detectHorizontalDragGestures(
                    onDragCancel = { drag = 0f },
                    onDragEnd = {
                        when {
                            drag >= threshold -> readAction()
                            drag <= -threshold -> pinAction()
                        }
                        drag = 0f
                    },
                ) { _, delta -> drag = (drag + delta).coerceIn(-threshold * 1.4f, threshold * 1.4f) }
            }
            .combinedClickable(onClick = { choose(row) }, onLongClick = if (actions.visible) ({ menu = true }) else null)
            .alpha(if (row.muted) .62f else 1f)) {
            content()
        }
        DropdownMenu(expanded = menu && actions.visible, onDismissRequest = { menu = false }) {
            if (actions.pin) DropdownMenuItem(text = { Text(pin) }, leadingIcon = { Icon(pinIcon, null) },
                onClick = { menu = false; pinAction() })
            if (actions.read) DropdownMenuItem(text = { Text(read) }, leadingIcon = { Icon(readIcon, null) },
                onClick = { menu = false; readAction() })
            if (actions.delete) DropdownMenuItem(
                text = { Text("Delete Conversation from List") },
                leadingIcon = { Icon(Icons.Filled.DeleteOutline, null) },
                onClick = { menu = false; confirmHide = true },
            )
        }
        if (confirmHide) {
            AlertDialog(
                onDismissRequest = { confirmHide = false },
                title = { Text("Hide conversation?") },
                text = { Text("This hides “${row.title}” from this list. Your messages stay on your Mac.") },
                dismissButton = { TextButton(onClick = { confirmHide = false }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
                confirmButton = {
                    TextButton(onClick = { confirmHide = false; hide(row) }) { Text("Hide") }
                },
            )
        }
    }
}

@Composable
private fun HomeMonogram(row: HomeConversation, large: Boolean) {
    val initials = remember(row.title, row.main) {
        if (row.main) "C" else row.title.splitToSequence(' ').filter { it.isNotEmpty() }
            .take(2).joinToString("") { it.substring(0, it.offsetByCodePoints(0, 1)) }.uppercase()
    }
    val colors = if (row.chief) listOf(Color(0xFF756C93), Color(0xFF392E57))
        else listOf(Color(0xFF98A2B5), Color(0xFF56677D))
    Box(Modifier.size(if (large) 76.dp else 48.dp).background(Brush.verticalGradient(colors), CircleShape),
        contentAlignment = Alignment.Center) {
        Text(initials, color = Color.White, fontSize = if (large) 29.sp else 19.sp,
            fontWeight = FontWeight.SemiBold, maxLines = 1)
    }
}

@Composable
private fun HomeIndicator(row: HomeConversation) {
    when {
        row.unread -> Box(Modifier.size(10.dp).background(MaterialTheme.colorScheme.primary, CircleShape))
        row.muted -> Icon(Icons.Filled.NotificationsOff, null, Modifier.size(14.dp),
            tint = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun PinnedHomeTile(row: HomeConversation) {
    val palette = MaterialTheme.colorScheme
    Column(Modifier.fillMaxWidth().padding(horizontal = 4.dp, vertical = 8.dp),
        horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.fillMaxWidth().heightIn(min = 94.dp), contentAlignment = Alignment.BottomCenter) {
            HomeMonogram(row, large = true)
            if (row.working || row.unread && row.preview.isNotEmpty()) {
                Text(if (row.working) "•••" else row.preview,
                    Modifier.align(Alignment.TopEnd).background(palette.surfaceVariant, RoundedCornerShape(14.dp))
                        .padding(horizontal = 9.dp, vertical = 5.dp)
                        .semantics { if (row.working) contentDescription = "Typing" },
                    color = palette.onSurfaceVariant, fontSize = 12.sp, lineHeight = 15.sp,
                    maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
        }
        Row(Modifier.padding(top = 6.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            HomeIndicator(row)
            Text(row.title, maxLines = 1, overflow = TextOverflow.Ellipsis, fontSize = 14.sp,
                color = palette.onBackground, fontWeight = if (row.unread) FontWeight.SemiBold else FontWeight.Normal)
        }
    }
}

@Composable
private fun HomeLine(row: HomeConversation, stamp: String) {
    val palette = MaterialTheme.colorScheme
    Row(Modifier.fillMaxWidth().padding(end = 12.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.width(23.dp), contentAlignment = Alignment.Center) { HomeIndicator(row) }
        HomeMonogram(row, large = false)
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Row(Modifier.fillMaxWidth().padding(top = 11.dp),
                verticalAlignment = Alignment.CenterVertically) {
                Text(row.title, Modifier.weight(1f), fontSize = 17.sp, maxLines = 1,
                    overflow = TextOverflow.Ellipsis, fontWeight = FontWeight.SemiBold, color = palette.onBackground)
                Text(stamp, fontSize = 13.sp, color = palette.onSurfaceVariant, maxLines = 1)
                Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, Modifier.size(18.dp),
                    tint = palette.onSurfaceVariant)
            }
            if (row.detail.isNotBlank()) Text(row.detail, fontSize = 12.sp, lineHeight = 15.sp,
                color = palette.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(if (row.working) "Typing…" else row.preview, Modifier.padding(top = 2.dp, bottom = 11.dp),
                fontSize = 15.sp, lineHeight = 19.sp, color = palette.onSurfaceVariant, maxLines = 2,
                overflow = TextOverflow.Ellipsis)
            HorizontalDivider(color = palette.onBackground.copy(alpha = .12f))
        }
    }
}
