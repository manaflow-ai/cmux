package dev.cmux.android

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.outlined.Group
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch

@Composable
private fun setupWidth() = if (LocalDensity.current.fontScale >= 1.5f) 620.dp else 480.dp

// Leave space between the progress bar and the page on tall phones.
// On shorter screens or at large text sizes keep the controls within reach.
@Composable
private fun setupTopInset(): Dp {
    val screen = LocalConfiguration.current
    return if (screen.screenWidthDp < 600 && screen.screenHeightDp >= 760 && LocalDensity.current.fontScale < 1.5f)
        76.dp else 12.dp
}

@Composable
internal fun OnboardingTeams(start: String, create: () -> Unit, next: () -> Unit) {
    val identity = LocalIdentity.current
    val demo = LocalDemo.current
    val prefs = LocalPrefs.current
    val scope = rememberCoroutineScope()
    val colors = MaterialTheme.colorScheme
    var roster by remember { mutableStateOf<List<IdentityTeam>?>(null) }
    var byTeam by remember { mutableStateOf<Map<String, List<IdentityMac>>?>(null) }
    var refresh by remember { mutableIntStateOf(0) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    fun select(id: String?) {
        if (busy) return
        busy = true
        error = null
        scope.launch {
            try {
                if (!demo) identity.selectTeam(id)
                prefs.edit().putString("activeTeam", id ?: if (demo) "personal-demo" else
                    roster?.firstOrNull { it.id.startsWith("personal-") }?.id).apply()
                next()
            } catch (e: IdentityError) {
                error = e.message
            } finally {
                busy = false
            }
        }
    }
    LaunchedEffect(refresh) {
        roster = null
        byTeam = null
        error = null
        try {
            roster = when {
                !demo -> identity.teams()
                start == "teams-loading" && refresh == 0 -> null
                start == "teams-error" && refresh == 0 -> throw IdentityError("Couldn't load your teams.")
                start == "teams-empty" -> emptyList()
                else -> listOf(IdentityTeam("demo", "Manaflow", false), IdentityTeam("fleet", "Build Fleet", false)) +
                    prefs.getStringSet("teams", emptySet()).orEmpty().sorted().map { IdentityTeam("demo-$it", it, false) }
            }
        } catch (e: IdentityError) {
            error = e.message
        }
        if (demo || roster != null) {
            // Space selection does not depend on Mac discovery or a live link.
            byTeam = try {
                (if (demo) demoSettingsMacs(prefs) else identity.macs()).groupBy { it.teamId }
            } catch (_: IdentityError) { null }
        }
    }
    val wide = LocalConfiguration.current.screenWidthDp >= 600
    LazyColumn(
        Modifier.widthIn(max = setupWidth()).fillMaxSize().padding(horizontal = 10.dp)
            .testTag("setup.teams.choose"),
        verticalArrangement = if (wide) Arrangement.Center else Arrangement.Top,
    ) {
        item {
            Column(Modifier.padding(start = 10.dp, end = 10.dp, top = setupTopInset(),
                bottom = 16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text("Choose a space", Modifier.onboardingRise(0).semantics { heading() }, color = colors.onBackground,
                    fontSize = 28.sp, lineHeight = 34.sp, fontWeight = FontWeight.SemiBold)
                Text("Your Macs appear in their signed-in space.", Modifier.onboardingRise(1),
                    color = colors.onSurfaceVariant, fontSize = 15.sp, lineHeight = 20.sp)
                if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
            }
        }
        item {
            val personal = if (demo) "personal-demo" else roster?.firstOrNull { it.id.startsWith("personal-") }?.id
            SetupTeamRow("Personal", enabled = !busy, hint = "Just you", macs = personal?.let { byTeam?.get(it) },
                modifier = Modifier.testTag("setup.teams.personal"), choose = { select(null) }) {
                if (personal != null) {
                    val style = TeamBadgeStyle.read(prefs, personal)
                    val badge = if (demo && style.glyph == null && !prefs.contains("teamColor.$personal"))
                        style.copy(glyph = "🌵") else style
                    SetupBadge("Personal", badge)
                } else {
                    Box(Modifier.size(36.dp).background(colors.surfaceVariant, RoundedCornerShape(10.dp)),
                        contentAlignment = Alignment.Center) {
                        Icon(Icons.Default.Person, null, Modifier.size(20.dp), tint = colors.onBackground)
                    }
                }
            }
        }
        val loaded = roster
        if (loaded != null) {
            items(loaded.filterNot { it.id.startsWith("personal-") }, key = { it.id }) { team ->
                SetupTeamRow(team.name, !busy, macs = byTeam?.getOrDefault(team.id, emptyList()),
                    choose = { select(team.id) }) {
                    SetupBadge(team.name, TeamBadgeStyle.read(prefs, team.id))
                }
            }
            item {
                SetupTeamRow("Create a team", !busy, modifier = Modifier.testTag("setup.teams.create"), choose = create) {
                    Box(Modifier.size(36.dp).drawBehind {
                        val width = 1.5.dp.toPx()
                        drawRoundRect(colors.outlineVariant, Offset(width / 2, width / 2),
                            Size(size.width - width, size.height - width),
                            cornerRadius = CornerRadius(10.dp.toPx()),
                            style = Stroke(width, pathEffect = PathEffect.dashPathEffect(floatArrayOf(4.dp.toPx(), 3.dp.toPx()))))
                    }, contentAlignment = Alignment.Center) {
                        Icon(Icons.Default.Add, null, Modifier.size(22.dp), tint = colors.onBackground)
                    }
                }
            }
        } else if (error == null) {
            item {
                val fill = if (colors.background.luminance() < .5f) colors.surfaceVariant else colors.surface
                Column(Modifier.testTag("setup.teams.loading").onboardingRise(3)
                    .semantics { contentDescription = "Loading teams" }) {
                    repeat(2) {
                        Row(Modifier.fillMaxWidth().height(60.dp).padding(horizontal = 10.dp),
                            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            Spacer(Modifier.size(36.dp).background(fill, RoundedCornerShape(10.dp)))
                            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                Spacer(Modifier.fillMaxWidth(.6f).height(14.dp).background(fill, CircleShape))
                                Spacer(Modifier.fillMaxWidth(.4f).height(11.dp).background(fill, CircleShape))
                            }
                        }
                    }
                }
            }
        }
        error?.let { message ->
            item {
                Row(Modifier.testTag("setup.teams.failed").fillMaxWidth().heightIn(min = 60.dp)
                    .padding(horizontal = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text(message, Modifier.weight(1f).semantics { liveRegion = LiveRegionMode.Polite },
                        color = colors.onSurfaceVariant, fontSize = 15.sp, lineHeight = 20.sp)
                    TextButton({ refresh++ }, enabled = !busy) {
                        Text(stringResource(R.string.ios_design_recovery_retry), color = colors.onBackground,
                            fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
                    }
                }
            }
        }
    }
}

@Composable
private fun SetupBadge(name: String, style: TeamBadgeStyle) {
    val colors = MaterialTheme.colorScheme
    val transparent = style.transparent && !style.glyph.isNullOrBlank()
    val shape = RoundedCornerShape(10.dp)
    val background = if (transparent) Modifier.border(1.dp, colors.outlineVariant, shape)
        else Modifier.background(Color(android.graphics.Color.parseColor(style.color)), shape)
    Box(Modifier.size(36.dp).then(background), contentAlignment = Alignment.Center) {
        val text = style.glyph ?: name.takeIf { it.isNotEmpty() }?.let {
            it.substring(0, it.offsetByCodePoints(0, 1)).uppercase()
        }.orEmpty()
        if (text.isNotEmpty()) {
            val size = if (text.codePointAt(0) >= 0x1f000) 22 else 17
            Text(text, color = if (transparent) colors.onBackground else Color.White,
                fontWeight = FontWeight.SemiBold, fontSize = (size / LocalDensity.current.fontScale).sp,
                maxLines = 1)
        }
    }
}

@Composable
private fun SetupTeamRow(
    title: String, enabled: Boolean, hint: String? = null, modifier: Modifier = Modifier,
    macs: List<IdentityMac>? = null, choose: () -> Unit, avatar: @Composable () -> Unit,
) {
    Row(modifier.fillMaxWidth().heightIn(min = 60.dp).onboardingRise(if (hint == null) 3 else 2)
        .clip(RoundedCornerShape(14.dp)).clickable(enabled = enabled, onClick = choose)
        .padding(horizontal = 10.dp, vertical = 6.dp), horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.size(36.dp).clearAndSetSemantics {},
            contentAlignment = Alignment.Center) {
            avatar()
        }
        Column(verticalArrangement = Arrangement.spacedBy(5.dp)) {
            Text(title, fontSize = 17.sp, lineHeight = 22.sp, color = MaterialTheme.colorScheme.onBackground,
                fontWeight = FontWeight.Normal)
            if (hint != null || macs != null) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    if (hint != null) Text(hint, fontSize = 13.sp, lineHeight = 16.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    if (macs != null && (hint == null || macs.isNotEmpty())) TeamMacPresence(macs)
                }
            }
        }
    }
}

@Composable
private fun TeamMacPresence(macs: List<IdentityMac>) {
    val secondary = MaterialTheme.colorScheme.onSurfaceVariant
    if (macs.isEmpty()) {
        Text("No Macs", fontSize = 13.sp, color = secondary)
        return
    }
    val online = macs.count { it.online }
    val green = if (MaterialTheme.colorScheme.background.luminance() < .5f) Color(0xff30d158) else Color(0xff34c759)
    Row(Modifier.heightIn(min = 16.dp).clearAndSetSemantics {
        contentDescription = "$online of ${macs.size} Macs online"
    }, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        repeat(minOf(macs.size, 5)) { index ->
            val color = if (index < online) green else secondary.copy(alpha = .55f)
            Spacer(Modifier.size(7.dp).background(color, CircleShape))
        }
        if (macs.size > 5) Text("+${macs.size - 5}", Modifier.padding(start = 2.dp), fontSize = 13.sp,
            lineHeight = 16.sp, color = secondary)
    }
}

@Composable
internal fun OnboardingCreateTeam(next: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val demo = LocalDemo.current
    val prefs = LocalPrefs.current
    val identity = LocalIdentity.current
    val scope = rememberCoroutineScope()
    var name by rememberSaveable { mutableStateOf("") }
    var error by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    fun create() {
        if (busy || name.isBlank()) return
        val label = name.trim()
        busy = true
        error = null
        scope.launch {
            try {
                val id = if (demo) {
                    val existing = prefs.getStringSet("teams", emptySet()).orEmpty()
                    prefs.edit().putStringSet("teams", existing + label).apply()
                    "demo-$label"
                } else identity.createTeam(label).id
                prefs.edit().putString("activeTeam", id).apply()
                next()
            } catch (e: IdentityError) {
                error = e.message
            } finally {
                busy = false
            }
        }
    }
    Column(Modifier.testTag("setup.teams.create-page").widthIn(max = setupWidth()).fillMaxSize()
        .padding(horizontal = 20.dp),
        horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.weight(1f), contentAlignment = Alignment.Center) {
            Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(top = setupTopInset()),
                horizontalAlignment = Alignment.CenterHorizontally) {
                Icon(Icons.Outlined.Group, null, Modifier.onboardingRise(0).size(60.dp), tint = colors.onBackground)
                Text("Create your team", Modifier.padding(top = 14.dp, bottom = 14.dp)
                    .widthIn(max = 320.dp).onboardingRise(1).semantics { heading() }, color = colors.onBackground,
                    fontSize = 28.sp, lineHeight = 34.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
                OnboardingInput(name, { name = it; error = null }, label = "Team name",
                    modifier = Modifier.onboardingRise(2), enabled = !busy,
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done, autoCorrectEnabled = false),
                    keyboardActions = KeyboardActions(onDone = { create() }))
                error?.let { Text(it, Modifier.fillMaxWidth().padding(top = 10.dp)
                    .semantics { liveRegion = LiveRegionMode.Polite }, fontSize = 13.sp, color = colors.error) }
            }
        }
        Spacer(Modifier.height(12.dp))
        OnboardingButton("Create team", enabled = name.isNotBlank(), busy = busy, onClick = ::create)
        Spacer(Modifier.height(24.dp))
    }
}
