package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.animate
import androidx.compose.animation.core.spring
import androidx.compose.foundation.background
import androidx.compose.foundation.systemGestureExclusion
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.AbsoluteAlignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

@Composable
internal fun TeamContainer(
    opened: Boolean, enabled: Boolean, change: (Boolean) -> Unit,
    select: (String) -> Unit, content: @Composable () -> Unit,
) {
    val focus = LocalFocusManager.current
    val view = LocalView.current
    val density = LocalDensity.current
    // The drawer only needs the host width. Keep page effects, dialogs and
    // AndroidViews in the activity composition, outside a layout subcomposition.
    var measuredWidth by remember { mutableIntStateOf(0) }
    val maxWidth = if (measuredWidth > 0) with(density) { measuredWidth.toDp() }
        else LocalConfiguration.current.screenWidthDp.dp
    Box(
        Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background).testTag("shell.drawer")
            .onSizeChanged { measuredWidth = it.width },
    ) {
        val wide = maxWidth >= 600.dp
        val width = (maxWidth * .75f).coerceIn(300.dp, 360.dp).coerceAtMost(maxWidth)
        val pixels = with(density) { width.toPx().coerceAtLeast(1f) }
        var offset by remember { mutableFloatStateOf(if (opened) 1f else 0f) }
        var tracking by remember { mutableStateOf(false) }
        var momentum by remember { mutableFloatStateOf(0f) }
        val progress = offset.coerceIn(0f, 1f)
        LaunchedEffect(opened, tracking) {
            if (opened || tracking) focus.clearFocus()
            if (!tracking) {
                val velocity = momentum
                momentum = 0f
                animate(offset, if (opened) 1f else 0f, velocity, spring(.89f, 530f)) { position, _ ->
                    offset = position.coerceAtLeast(0f)
                }
            }
        }
        val swipe = Modifier.draggable(
            enabled = enabled || opened,
            state = rememberDraggableState { delta ->
                val next = (offset + delta / pixels).coerceAtLeast(0f)
                if ((offset > .4f) != (next > .4f)) {
                    view.performHapticFeedback(android.view.HapticFeedbackConstants.CLOCK_TICK)
                }
                offset = next
            },
            orientation = Orientation.Horizontal,
            onDragStarted = { tracking = true },
            onDragStopped = { velocity ->
                change(teamDrawerOpens(offset, velocity / density.density))
                momentum = velocity / pixels
                tracking = false
            },
        )
        val drawer: @Composable () -> Unit = {
            if (progress > 0f) {
                Box(
                    Modifier.absoluteOffset { IntOffset(if (wide) ((progress - 1f) * pixels).roundToInt() else 0, 0) }
                        .width(width).fillMaxHeight().background(MaterialTheme.colorScheme.background)
                        .semantics { paneTitle = "Teams" },
                ) { TeamDrawer(select) }
            }
        }
        // A row that consumes its own horizontal drag wins outside the leading strip.
        // The same parent must own the gesture until release, including while the
        // scrim appears, so the opening finger cannot be cancelled by recomposition.
        Box(Modifier.fillMaxSize().then(swipe)) {
            if (!wide) drawer()
            Box(
                Modifier.fillMaxSize().absoluteOffset {
                    val distance = if (offset > 1f) 1f + (offset - 1f) / 3f else offset
                    IntOffset(if (wide) 0 else (pixels * distance).roundToInt(), 0)
                }
                    .clip(RoundedCornerShape(if (wide) 0.dp else 26.dp * progress))
                    .background(MaterialTheme.colorScheme.background),
            ) {
                Box(if (opened) Modifier.clearAndSetSemantics {} else Modifier) { content() }
                if (progress > 0f) {
                    Box(
                        Modifier.fillMaxSize().background(Color.Black.copy(alpha = progress * .36f))
                            .clickable(onClickLabel = "Close teams") { change(false) },
                    )
                }
                if (enabled && !opened) {
                    Box(Modifier.align(AbsoluteAlignment.CenterLeft).width(20.dp).fillMaxHeight().then(swipe)) {
                        // Reserve only the middle grip. Above and below it, and on the
                        // opposite edge, the Android system Back gesture stays available.
                        Spacer(Modifier.align(Alignment.Center).fillMaxWidth().height(200.dp)
                            .systemGestureExclusion())
                    }
                }
            }
            if (wide) drawer()
        }
        BackHandler(opened) { change(false) }
    }
}

internal fun teamDrawerOpens(progress: Float, pointsPerSecond: Float): Boolean = when {
    pointsPerSecond > 300 -> true
    pointsPerSecond < -300 -> false
    else -> progress > .4f
}

private data class TeamRow(val id: String, val name: String, val dots: List<Boolean> = emptyList())
private enum class TeamAction(val label: String) { CREATE("Create team"), JOIN("Join with invite link"), INVITE("Invite") }

@Composable
private fun TeamDrawer(select: (String) -> Unit) {
    val live = LocalLive.current
    val macs by live.macs.collectAsState()
    val identity = LocalIdentity.current
    val demo = LocalDemo.current
    val prefs = LocalPrefs.current
    val palette = MaterialTheme.colorScheme
    val scope = rememberCoroutineScope()
    var selected by remember { mutableStateOf(prefs.getString("activeTeam", null)) }
    var teams by remember { mutableStateOf(emptyList<TeamRow>()) }
    var busy by remember { mutableStateOf(false) }
    var menu by remember { mutableStateOf(false) }
    var action by remember { mutableStateOf<TeamAction?>(null) }
    var text by remember { mutableStateOf("") }
    var sent by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var reload by remember { mutableIntStateOf(0) }
    suspend fun perform(block: suspend () -> Unit) {
        busy = true
        error = null
        try { block() }
        catch (e: IdentityError) { error = e.message }
        finally { busy = false }
    }

    LaunchedEffect(reload) {
        perform {
            if (demo) {
                teams = listOf(
                    TeamRow("demo", "Manaflow", listOf(true, false)),
                    TeamRow("personal-demo", "Personal"),
                    TeamRow("fleet", "Build Fleet", listOf(true, true, true)),
                ) + prefs.getStringSet("teams", emptySet()).orEmpty().sorted().map { TeamRow("demo-$it", it) }
            } else {
                val roster = identity.teams()
                teams = roster.map { TeamRow(it.id, it.name) }
                selected = roster.firstOrNull { it.selected }?.id
            }
            if (teams.none { it.id == selected }) selected = teams.firstOrNull()?.id
        }
    }
    Column(Modifier.fillMaxSize().statusBarsPadding().padding(14.dp)) {
        Row(Modifier.fillMaxWidth().padding(vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
            Text("Teams", Modifier.weight(1f).semantics { heading() }, color = palette.onBackground,
                fontWeight = FontWeight.Bold, fontSize = 24.sp)
            Box {
                FilledTonalIconButton(onClick = { menu = true }, colors = IconButtonDefaults.filledTonalIconButtonColors(
                    containerColor = palette.surface, contentColor = palette.onBackground,
                )) { Icon(Icons.Default.Add, "Add team") }
                DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                    for (item in listOf(TeamAction.CREATE, TeamAction.JOIN)) {
                        DropdownMenuItem(text = { Text(item.label) }, onClick = {
                            menu = false
                            text = ""
                            action = item
                        })
                    }
                }
            }
        }
        if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
        LazyColumn(Modifier.weight(1f)) {
            items(teams, key = { it.id }) { team ->
                val active = selected == team.id
                Row(
                    Modifier.fillMaxWidth().clip(RoundedCornerShape(15.dp))
                        .background(if (active) palette.surfaceVariant else Color.Transparent)
                        .selectable(active, enabled = !busy) {
                            scope.launch {
                                perform {
                                    if (!demo && !active) live.selectTeam(team.id)
                                    select(team.id)
                                }
                            }
                        }.padding(10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    val selectedColor = prefs.getString("teamColor." + team.id, null)
                    val custom = selectedColor?.takeIf { it.matches(Regex("#[a-fA-F0-9]{6}")) }
                        ?.let { Color(android.graphics.Color.parseColor(it)) }
                    val color = when {
                        prefs.getBoolean("teamTransparent." + team.id, false) -> Color.Transparent
                        custom != null -> custom
                        team.id.startsWith("personal-") -> Color(0xff30bd71)
                        team.id == "fleet" -> Color(0xfffb3e61)
                        else -> Color(0xffbc5cec)
                    }
                    Box(Modifier.size(40.dp).clip(RoundedCornerShape(11.dp)).background(color),
                        contentAlignment = Alignment.Center) {
                        Text(prefs.getString("teamEmoji." + team.id, null) ?: team.name.take(1).uppercase(), fontSize = 19.sp, fontWeight = FontWeight.Bold, color = Color.White)
                    }
                    Column {
                        Text(team.name, color = palette.onBackground, fontWeight = FontWeight.SemiBold, fontSize = 17.sp,
                            maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                            val dots = if (demo) team.dots else macs.filter { it.teamId == team.id }
                                .map { it.online }.sortedDescending().take(5)
                            dots.forEach {
                                Box(Modifier.size(7.dp).background(if (it) Color(0xff34c759) else palette.onSurfaceVariant, CircleShape))
                            }
                        }
                    }
                }
            }
        }
        if (sent) Text("Invitation sent", color = palette.onBackground)
        error?.let {
            Text(it, color = palette.error)
            TextButton(onClick = { reload++ }) { Text(stringResource(R.string.ios_design_recovery_retry)) }
        }
        val current = selected
        if (current != null && !current.startsWith("personal-")) {
            FilledTonalButton(onClick = { text = ""; action = TeamAction.INVITE }, enabled = !busy, modifier = Modifier.align(Alignment.End)) {
                Icon(Icons.Default.PersonAdd, null, Modifier.size(18.dp))
                Spacer(Modifier.width(6.dp))
                Text("Invite")
            }
        }
    }
    action?.let { item ->
        AlertDialog(
            onDismissRequest = { if (!busy) action = null },
            title = { Text(item.label) },
            text = {
                Column {
                    if (demo && item == TeamAction.INVITE) {
                        Text("Invitations need a signed-in team.")
                    } else if (demo && item == TeamAction.JOIN) {
                        Text("Sign in to accept a team invitation.")
                    } else {
                        OutlinedTextField(text, { text = it }, singleLine = true, label = {
                            Text(when (item) { TeamAction.JOIN -> "Invite link"; TeamAction.INVITE -> "Email"; else -> "Name" })
                        })
                    }
                    error?.let { Text(it, color = palette.error) }
                }
            },
            confirmButton = {
                if (!demo || item == TeamAction.CREATE) {
                    TextButton(
                        enabled = !busy && text.isNotBlank(),
                        onClick = {
                            scope.launch {
                                perform {
                                    when (item) {
                                        TeamAction.CREATE -> {
                                            val name = text.trim()
                                            if (demo) {
                                                val names = prefs.getStringSet("teams", emptySet()).orEmpty()
                                                prefs.edit().putStringSet("teams", names + name).apply()
                                            } else identity.createTeam(name)
                                        }
                                        TeamAction.JOIN -> identity.joinTeam(text.trim())
                                        TeamAction.INVITE -> {
                                            identity.inviteLink(selected ?: return@perform, text.trim())
                                            sent = true
                                        }
                                    }
                                    if (!demo && item != TeamAction.INVITE) live.refresh()
                                    action = null
                                    text = ""
                                    reload++
                                }
                            }
                        },
                    ) { Text(if (item == TeamAction.INVITE) "Send invite" else item.label) }
                }
            },
            dismissButton = { TextButton(onClick = { action = null }, enabled = !busy) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
        )
    }
}
