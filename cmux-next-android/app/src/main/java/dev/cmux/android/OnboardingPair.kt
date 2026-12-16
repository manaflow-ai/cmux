package dev.cmux.android

import android.animation.ValueAnimator
import androidx.compose.animation.core.*
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.*
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlin.math.*

internal enum class ApprovalPhase(val rank: Int) {
    READY(0), ASKING(1), CONNECTING(2), DECLINED(3), FAILED(3), OFFLINE(3), SIGNED_OUT(3), CHANGED_KEY(3);

    val retryLabel get() = when (this) {
        DECLINED -> "Ask Again"
        FAILED, OFFLINE -> "Try Again"
        else -> null
    }
}

internal data class ApprovalRow(
    val id: String, val name: String, val phase: ApprovalPhase, val detail: String? = null,
) {
    val title get() = when (phase) {
        ApprovalPhase.READY -> "$name is ready"
        ApprovalPhase.ASKING -> "Allow this phone on $name"
        ApprovalPhase.CONNECTING -> "Connecting to $name…"
        ApprovalPhase.DECLINED -> "$name didn’t allow this phone"
        ApprovalPhase.OFFLINE -> "Can’t reach $name"
        ApprovalPhase.SIGNED_OUT -> "Sign in again to reach $name"
        else -> "Couldn’t connect to $name"
    }
}

internal fun sortedApprovals(rows: Collection<ApprovalRow>) =
    rows.sortedWith(compareBy({ it.phase.rank }, { it.name }))

// Setup asks every online Mac in the selected space. An empty team
// cannot authorize an approval request in another team.
internal fun pairingTargets(macs: List<IdentityMac>, selected: String) =
    macs.filter { it.online && it.teamId == selected }.distinctBy { it.id }

internal fun approvalPhase(issue: IdentityIssue) = when (issue) {
    IdentityIssue.DECLINED -> ApprovalPhase.DECLINED
    IdentityIssue.CHANGED_KEY -> ApprovalPhase.CHANGED_KEY
    IdentityIssue.SIGNED_OUT -> ApprovalPhase.SIGNED_OUT
    IdentityIssue.OFFLINE -> ApprovalPhase.OFFLINE
    IdentityIssue.OTHER -> ApprovalPhase.FAILED
}

internal fun demoApprovals(start: String): List<ApprovalRow> {
    val phase = when (start) {
        "pair-ready", "pair-review" -> ApprovalPhase.READY
        "pair-error", "pair-expired" -> ApprovalPhase.FAILED
        "pair-changed-key" -> ApprovalPhase.CHANGED_KEY
        "pair-signed-out" -> ApprovalPhase.SIGNED_OUT
        "pair-declined" -> ApprovalPhase.DECLINED
        "pair-offline" -> ApprovalPhase.OFFLINE
        "pair-asking" -> ApprovalPhase.ASKING
        "pair-connecting" -> ApprovalPhase.CONNECTING
        else -> return emptyList()
    }
    val detail = when (start) {
        "pair-expired" -> "Pairing expired. Try again and choose Allow on the Mac."
        "pair-changed-key" -> "This Mac’s identity changed. Check the Mac before pairing again."
        "pair-signed-out" -> "This phone’s session ended. Sign out, then sign in."
        "pair-error" -> "The Mac didn’t respond. Try again."
        else -> null
    }
    return listOf(ApprovalRow("demo", "MacBook Pro", phase, detail))
}

@Composable
internal fun OnboardingPair(start: String, email: String?, next: () -> Unit) {
    val demo = LocalDemo.current
    val identity = LocalIdentity.current
    val colors = MaterialTheme.colorScheme
    val prefs = LocalPrefs.current
    val rows = remember(start, demo) {
        mutableStateMapOf<String, ApprovalRow>().apply {
            if (demo) demoApprovals(start).forEach { put(it.id, it) }
        }
    }
    var retry by remember { mutableIntStateOf(0) }
    var discoveryError by remember { mutableStateOf<String?>(null) }
    var macs by remember { mutableStateOf(emptyList<IdentityMac>()) }
    val attempts = remember { mutableStateMapOf<String, Int>() }
    if (!demo) {
        var selected by remember(identity) { mutableStateOf<String?>(null) }
        LaunchedEffect(identity, retry) {
            while (isActive) {
                try {
                    val team = selected ?: identity.teams().firstOrNull { it.selected }?.id
                        ?: throw IdentityError("Choose a team.")
                    selected = team
                    val targets = pairingTargets(identity.macs(team), team)
                    currentCoroutineContext().ensureActive()
                    macs = targets
                    discoveryError = null
                    val online = macs.mapTo(mutableSetOf()) { it.id }
                    rows.keys.toList().filterNot { it in online }.forEach { rows.remove(it) }
                    rows.values.filter { it.phase == ApprovalPhase.READY && !identity.isPaired(it.id) }
                        .forEach { attempts[it.id] = (attempts[it.id] ?: 0) + 1 }
                } catch (e: IdentityError) {
                    currentCoroutineContext().ensureActive()
                    if (e.issue == IdentityIssue.SIGNED_OUT) {
                        macs = emptyList()
                        rows.clear()
                        selected = null
                    }
                    discoveryError = e.message
                }
                delay(5000)
            }
        }
        macs.forEach { mac ->
            key(mac.id) {
                LaunchedEffect(mac.id, attempts[mac.id]) {
                    val row = ApprovalRow(mac.id, mac.name, ApprovalPhase.CONNECTING)
                    rows[mac.id] = row
                    try {
                        identity.pair(mac.id) { asking ->
                            launch {
                                if (rows[mac.id]?.phase in listOf(ApprovalPhase.CONNECTING, ApprovalPhase.ASKING)) {
                                    rows[mac.id] = if (asking) row.copy(phase = ApprovalPhase.ASKING) else row
                                }
                            }
                        }
                        currentCoroutineContext().ensureActive()
                        rows[mac.id] = row.copy(phase = ApprovalPhase.READY)
                    } catch (e: IdentityError) {
                        currentCoroutineContext().ensureActive()
                        rows[mac.id] = row.copy(phase = approvalPhase(e.issue), detail = e.message)
                    }
                }
            }
        }
    }
    val ordered = sortedApprovals(rows.values)
    val ready = ordered.firstOrNull()?.phase == ApprovalPhase.READY
    Column(Modifier.widthIn(max = 480.dp).fillMaxSize().padding(horizontal = 20.dp),
        horizontalAlignment = Alignment.CenterHorizontally) {
        Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(top = 24.dp),
            verticalArrangement = Arrangement.Center, horizontalAlignment = Alignment.CenterHorizontally) {
            PairArt(ready)
            Text("Connect your Mac", Modifier.padding(top = 24.dp).onboardingRise(1).semantics { heading() },
                fontSize = 28.sp, fontWeight = FontWeight.SemiBold, color = colors.onBackground)
            Column(Modifier.widthIn(max = 340.dp).padding(top = 14.dp).onboardingRise(2),
                verticalArrangement = Arrangement.spacedBy(14.dp)) {
                val review = demo && start == "pair-review"
                if (!review) {
                    NumberedStep(1, "Sign in to cmux on your Mac ",
                        if (email.isNullOrBlank()) "with this account" else "as $email", ".")
                    NumberedStep(2, "In cmux on your Mac, turn on ", "Settings → Mobile → Allow iPhone Connections", ".")
                    NumberedStep(3, "Click ", "Allow", " when your Mac asks about this phone.")
                }
                Column(Modifier.fillMaxWidth().padding(top = if (review) 0.dp else 6.dp)
                    .semantics { liveRegion = LiveRegionMode.Polite },
                    horizontalAlignment = if (review) Alignment.CenterHorizontally else Alignment.Start,
                    verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    if (ordered.isEmpty() && discoveryError == null) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            CmuxSpinner(Modifier.size(15.dp), color = colors.onSurfaceVariant, role = "connecting")
                            Text(stringResource(R.string.ios_chief_mobile_chief_waitingforyourmac), Modifier.padding(start = 10.dp),
                                color = colors.onSurfaceVariant, fontSize = 15.sp)
                        }
                    }
                    discoveryError?.let {
                        Text(it, color = colors.onSurfaceVariant)
                        TextButton(onClick = { retry++ }) { Text("Try Again") }
                    }
                    ordered.forEach { row ->
                        ApprovalStatus(row) {
                            if (demo) rows[row.id] = row.copy(phase = ApprovalPhase.ASKING)
                            else attempts[row.id] = (attempts[row.id] ?: 0) + 1
                        }
                    }
                }
            }
        }
        Box(Modifier.padding(top = 12.dp, bottom = 24.dp).testTag("setup.pair-mac.cta")) {
            // Keep a single CTA through the approval transition. Its action
            // resolves the first allowed Mac at touch-up, even mid-press.
            OnboardingButton(if (ready) "Continue" else "Not now", primary = ready) {
                val allowed = sortedApprovals(rows.values).firstOrNull { it.phase == ApprovalPhase.READY }
                if (!demo && allowed != null) {
                    macs.firstOrNull { it.id == allowed.id }?.let { mac ->
                        prefs.edit().putString("live.mac.${mac.teamId}", mac.id).apply()
                    }
                }
                next()
            }
        }
    }
}

@Composable
internal fun NumberedStep(number: Int, lead: String, highlight: String, tail: String) {
    val colors = MaterialTheme.colorScheme
    Row(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}) {
        Box(Modifier.sizeIn(minWidth = 22.dp, minHeight = 22.dp).background(colors.surface, CircleShape),
            contentAlignment = Alignment.Center) {
            Text(number.toString(), fontWeight = FontWeight.SemiBold, fontSize = 13.sp, color = colors.onBackground)
        }
        Text(buildAnnotatedString {
            append(lead)
            withStyle(SpanStyle(fontWeight = FontWeight.SemiBold)) { append(highlight) }
            append(tail)
        }, Modifier.padding(start = 12.dp), color = colors.onBackground, fontSize = 17.sp, lineHeight = 22.sp)
    }
}

@Composable
private fun ApprovalStatus(row: ApprovalRow, retry: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        val marker = Modifier.size(18.dp)
        when (row.phase) {
            ApprovalPhase.CONNECTING, ApprovalPhase.ASKING ->
                CmuxSpinner(marker, color = colors.onSurfaceVariant, role = "connecting")
            ApprovalPhase.READY -> Icon(Icons.Default.CheckCircle, null, marker, tint = Color(0xff34c759))
            ApprovalPhase.DECLINED -> Icon(Icons.Default.Cancel, null, marker, tint = colors.error)
            else -> Icon(Icons.Default.Error, null, marker, tint = Color(0xffff9500))
        }
        Column {
            val title = if (row.phase == ApprovalPhase.FAILED)
                stringResource(R.string.ios_transport_mobile_link_line_failed_mac, row.name)
            else row.title
            Text(title, fontSize = 15.sp, color = colors.onBackground, fontWeight = FontWeight.SemiBold)
            val detail = when (row.phase) {
                ApprovalPhase.ASKING -> "Look for cmux on your Mac"
                ApprovalPhase.DECLINED -> "Ask again, then click Allow on the Mac"
                ApprovalPhase.OFFLINE -> "Make sure cmux is open on your Mac"
                else -> row.detail
            }
            if (detail != null) Text(detail, color = colors.onSurfaceVariant, fontSize = 13.sp)
            row.phase.retryLabel?.let { TextButton(onClick = retry) { Text(it, color = colors.onBackground) } }
        }
    }
}

@Composable
private fun PairArt(ready: Boolean) {
    val ink = MaterialTheme.colorScheme.onBackground
    val progress = remember { Animatable(if (ready) 1f else 0f) }
    val pulse = remember { Animatable(0f) }
    LaunchedEffect(ready) {
        if (!ValueAnimator.areAnimatorsEnabled()) {
            progress.snapTo(if (ready) 1f else 0f)
        } else if (ready) {
            progress.animateTo(1f, tween(1600, easing = LinearEasing))
        } else {
            progress.snapTo(0f)
            while (isActive) {
                pulse.snapTo(0f)
                pulse.animateTo(1f, tween(1500))
                delay(900)
            }
        }
    }
    Canvas(Modifier.widthIn(max = 280.dp).fillMaxWidth().aspectRatio(280f / 150f).onboardingRise(0)) {
        val unit = size.width / 280f
        for (c in 0..24) for (r in 0..12) {
            val start = 11 - abs(r - 6)
            val cursor = r == 11 && c in 14..18
            val prompt = r in 1..11 && c in start..(start + 1)
            val light = when {
                cursor -> if (ready) 1f else .68f
                prompt -> ((progress.value * 1.6f - .1f - (r - 1) * .073f) / .25f).coerceIn(0f, 1f)
                else -> 0f
            }
            val scan = (c / 30f + r / 60f + .25f - pulse.value * 1.5f) / .07f
            val crest = if (ready) 0f else exp(-scan * scan)
            val base = if (ink == Color.White) .09f else .055f
            val edge = max(abs(c - 12) / 12f, abs(r - 6) / 6f)
            val field = ink.copy(alpha = (base + crest * .18f) * (1f - .75f * edge.pow(2.2f)))
            val fraction = ((c - 6f) / 6f).coerceIn(0f, 2f)
            val index = min(1, fraction.toInt())
            val tint = lerp(onboardingGradient[index], onboardingGradient[index + 1], fraction - index)
            drawRoundRect(lerp(field, tint, light), Offset((4 + c * 11) * unit, (5 + r * 11) * unit),
                Size(8 * unit, 8 * unit), CornerRadius(2 * unit))
        }
    }
}
