package dev.cmux.android

import androidx.compose.foundation.background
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
import androidx.compose.material.icons.filled.Group
import androidx.compose.material.icons.filled.Person
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch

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
        if (roster != null) {
            // Space selection does not depend on Mac discovery or a live link.
            byTeam = try {
                (if (demo) demoSettingsMacs(prefs) else identity.macs()).groupBy { it.teamId }
            } catch (_: IdentityError) { null }
        }
    }
    LazyColumn(Modifier.widthIn(max = 480.dp).fillMaxSize().padding(horizontal = 12.dp)) {
        item {
            Column(Modifier.padding(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text("Choose a space", Modifier.onboardingRise(0).semantics { heading() }, color = colors.onBackground,
                    fontSize = 28.sp, fontWeight = FontWeight.SemiBold)
                Text("Your Macs appear in their signed-in space.", Modifier.onboardingRise(1),
                    color = colors.onSurfaceVariant, fontSize = 16.sp)
                if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
            }
        }
        item {
            val personal = if (demo) "personal-demo" else roster?.firstOrNull { it.id.startsWith("personal-") }?.id
            SetupTeamRow("Personal", enabled = !busy, hint = "Just you", macs = personal?.let { byTeam?.get(it) },
                choose = { select(null) }) {
                Icon(Icons.Default.Person, null, tint = colors.onBackground)
            }
        }
        val loaded = roster
        if (loaded != null) {
            items(loaded.filterNot { it.id.startsWith("personal-") }, key = { it.id }) { team ->
                val style = TeamBadgeStyle.read(prefs, team.id)
                val tint = if (style.transparent && !style.glyph.isNullOrBlank()) Color.Transparent
                    else Color(android.graphics.Color.parseColor(style.color))
                SetupTeamRow(team.name, !busy, color = tint, macs = byTeam?.getOrDefault(team.id, emptyList()),
                    choose = { select(team.id) }) {
                    Text(style.glyph ?: team.name.take(1).uppercase(), color = Color.White, fontWeight = FontWeight.Bold)
                }
            }
            item {
                SetupTeamRow("Create a team", !busy, choose = create) {
                    Icon(Icons.Default.Add, null, tint = colors.onBackground)
                }
            }
        } else if (error == null) {
            items(2) {
                Row(Modifier.fillMaxWidth().padding(10.dp), verticalAlignment = Alignment.CenterVertically) {
                    Spacer(Modifier.size(40.dp).background(colors.surface, RoundedCornerShape(10.dp)))
                    Spacer(Modifier.width(12.dp))
                    Spacer(Modifier.size(132.dp, 18.dp).background(colors.surface, RoundedCornerShape(6.dp)))
                }
            }
        }
        error?.let { message ->
            item {
                Row(Modifier.fillMaxWidth().padding(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text(message, Modifier.weight(1f), color = colors.error)
                    TextButton({ refresh++ }) { Text(stringResource(R.string.ios_design_recovery_retry)) }
                }
            }
        }
    }
}

@Composable
private fun SetupTeamRow(
    title: String, enabled: Boolean, hint: String? = null, color: Color = MaterialTheme.colorScheme.surface,
    macs: List<IdentityMac>? = null, choose: () -> Unit, avatar: @Composable () -> Unit,
) {
    Row(Modifier.fillMaxWidth().heightIn(min = 60.dp).onboardingRise(if (hint == null) 3 else 2)
        .clip(RoundedCornerShape(14.dp)).clickable(enabled = enabled, onClick = choose)
        .padding(horizontal = 8.dp, vertical = 6.dp), horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.size(36.dp).background(color, RoundedCornerShape(10.dp)).clearAndSetSemantics {},
            contentAlignment = Alignment.Center) {
            avatar()
        }
        Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
            Text(title, fontSize = 17.sp, color = MaterialTheme.colorScheme.onBackground, fontWeight = FontWeight.Medium)
            if (hint != null || macs != null) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    if (hint != null) Text(hint, fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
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
    Row(Modifier.heightIn(min = 16.dp).clearAndSetSemantics {
        contentDescription = "$online of ${macs.size} Macs online"
    }, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        repeat(minOf(macs.size, 5)) { index ->
            val color = if (index < online) Color(0xff34c759) else secondary.copy(alpha = .55f)
            Spacer(Modifier.size(7.dp).background(color, CircleShape))
        }
        if (macs.size > 5) Text("+${macs.size - 5}", fontSize = 13.sp, color = secondary)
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
    Column(Modifier.widthIn(max = 480.dp).fillMaxSize().padding(20.dp),
        horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.weight(1f), contentAlignment = Alignment.Center) {
            Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()),
                horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Icon(Icons.Default.Group, null, Modifier.size(40.dp), tint = colors.onBackground)
                Text("Create your team", Modifier.semantics { heading() }, color = colors.onBackground,
                    fontSize = 28.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
                OutlinedTextField(name, { name = it; error = null }, Modifier.fillMaxWidth(),
                    singleLine = true, enabled = !busy, label = { Text("Team name") },
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done, autoCorrectEnabled = false),
                    keyboardActions = KeyboardActions(onDone = { create() }))
                error?.let { Text(it, color = colors.error) }
            }
        }
        OnboardingButton("Create team", enabled = name.isNotBlank(), busy = busy, onClick = ::create)
    }
}
