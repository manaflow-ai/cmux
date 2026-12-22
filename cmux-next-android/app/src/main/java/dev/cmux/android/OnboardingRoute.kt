package dev.cmux.android

import android.Manifest
import android.animation.ValueAnimator
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.*
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch
import kotlin.math.*

internal fun introOut(seconds: Float, start: Float, end: Float) =
    1 - (1 - ((seconds - start) / (end - start)).coerceIn(0f, 1f)).pow(3)

// Use the same entrance timings as OnboardingChrome.swift. Only content rises.
// Buttons remain at their final position and accept input from the first frame.
@Composable
internal fun Modifier.onboardingRise(order: Int): Modifier {
    if (!ValueAnimator.areAnimatorsEnabled()) return this
    val progress = remember { Animatable(0f) }
    LaunchedEffect(order) { progress.animateTo(1f, tween(600, 80 + 70 * order, LinearOutSlowInEasing)) }
    return graphicsLayer {
        alpha = progress.value
        translationY = 12.dp.toPx() * (1f - progress.value)
    }
}

internal enum class FirstRunStep {
    INTRO, TEAM, CREATE, PAIR, PERMISSIONS, NOTIFICATIONS, PLANS, FINISH;

    val progressStep get() = if (this == CREATE) TEAM else this

    // SetupFlow.step(after:in:) uses the latest list, even when discovery just
    // removed the current question. A successful create advances past Team.
    fun next(plan: List<FirstRunStep>) = plan.firstOrNull { it > this } ?: FINISH
    fun previous(plan: List<FirstRunStep>) = plan.lastOrNull { it < this }

    companion object {
        fun requested(start: String): FirstRunStep? = when (start.removePrefix("onboarding-").substringBefore('-')) {
            "plans" -> PLANS
            "setup" -> INTRO
            "teams" -> TEAM
            "create" -> CREATE
            "pair", "pairing" -> PAIR
            "permissions" -> PERMISSIONS
            "notifications" -> NOTIFICATIONS
            "finale" -> FINISH
            else -> null
        }

        fun plan(
            teamCount: Int?, ready: Boolean, askNotifications: Boolean,
            permissionVariant: String? = null,
            sellsPlans: Boolean = false,
        ): List<FirstRunStep> {
            if (teamCount == 1 && ready && !askNotifications) return emptyList()
            return buildList {
                add(INTRO)
                if (teamCount != 1) add(TEAM)
                if (!ready) add(PAIR)
                if (permissionVariant != null) add(PERMISSIONS)
                if (askNotifications && (permissionVariant == null || permissionVariant == "permissions-minimal")) {
                    add(NOTIFICATIONS)
                }
                if (sellsPlans) add(PLANS)
            }
        }
    }
}

@Composable
fun OnboardingRoute(
    start: String,
    signedIn: () -> Unit,
    tryDemo: () -> Unit,
    reviewAccount: Boolean = false,
) {
    val identity = LocalIdentity.current
    val demo = LocalDemo.current
    val review = demo && (reviewAccount || start == "setup-review")
    val prefs = LocalPrefs.current
    // Only an authenticated review account can mark the live launch complete.
    // A debug preview writes exclusively to the isolated demo preferences.
    val launchPrefs = if (reviewAccount) LocalLaunchPrefs.current else prefs
    val signOut = LocalOnSignOut.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val colors = MaterialTheme.colorScheme
    var step by rememberSaveable(start) { mutableStateOf(FirstRunStep.requested(start)) }
    val current = step
    if (current == null) {
        // A mock verification may only advance the isolated debug setup stack.
        val mockEmailDone: (() -> Unit)? = if (BuildConfig.DEBUG && demo && !reviewAccount) {
            { step = FirstRunStep.INTRO }
        } else null
        OnboardingWelcome(start, tryDemo, signedIn, mockEmailDone)
        return
    }
    var email by remember(demo, reviewAccount) {
        mutableStateOf(if (demo && !reviewAccount) "aziz@example.com" else null)
    }
    if (start == "pair-settings") {
        BackHandler(onBack = signedIn)
        LaunchedEffect(demo) {
            if (!demo) email = try { identity.accountEmail() } catch (_: IdentityError) { null }
        }
        Column(Modifier.fillMaxSize().statusBarsPadding(), horizontalAlignment = Alignment.CenterHorizontally) {
            OnboardingHeader(FirstRunStep.PAIR, listOf(FirstRunStep.PAIR), back = signedIn)
            OnboardingPair(if (review) "pair-review" else start, email, signedIn)
        }
        return
    }
    val asks = remember {
        val canAsk = Build.VERSION.SDK_INT >= 33 &&
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        (canAsk && !prefs.getBoolean("askedNotifications", false)) || demo
    }
    val permissions = remember(start) {
        if (start.startsWith("permissions")) start
        else if (BuildConfig.DEBUG) when (val mode = prefs.getString("devswitch.onboarding.permissions", "off")) {
            "checklist" -> "permissions"
            "cards", "minimal", "recommended" -> "permissions-$mode"
            else -> null
        } else null
    }
    val sellsPlans = BuildConfig.DEBUG && demo && !review && (start == "onboarding-plans" || start.startsWith("onboarding-plans-") ||
        (prefs.getBoolean("billingDemo", false) && prefs.getString("demoPlan", "Free").equals("Free", ignoreCase = true)))
    var plan by rememberSaveable(start, review) {
        mutableStateOf(ArrayList(FirstRunStep.plan(
            if (review || demo && start.startsWith("pair")) 1 else null, false, asks, permissions, sellsPlans,
        )))
    }
    var confirm by remember { mutableStateOf(false) }
    var signingOut by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val done by rememberUpdatedState(signedIn)
    fun finish() {
        launchPrefs.edit().putBoolean("setupFinished", true).apply()
        done()
    }
    LaunchedEffect(identity, demo, reviewAccount) {
        launchPrefs.edit().putBoolean("setupFinished", false).apply()
        if (!demo || reviewAccount) {
            try {
                email = identity.accountEmail()
                if (email == null) {
                    signOut()
                    return@LaunchedEffect
                }
                if (reviewAccount) return@LaunchedEffect
                val teams = identity.teams()
                val count = teams.count { !it.id.startsWith("personal-") }
                val selected = teams.firstOrNull { it.selected }
                // A persisted pin can outlive permission on the Mac. Only skip
                // pairing for a verified, active link in this account's space.
                val ready = count == 1 && selected != null && try {
                    identity.macs(selected.id).any { it.online && identity.isPaired(it.id) }
                } catch (_: IdentityError) { false }
                // Never skip past a choice already visible to the person.
                if (step == FirstRunStep.INTRO) {
                    val planned = FirstRunStep.plan(count, ready, asks, permissions)
                    if (planned.isEmpty()) finish() else plan = ArrayList(planned)
                }
            } catch (_: IdentityError) {
                // A failed discovery leaves the Personal choice, Pair and their retries available.
            }
        }
    }
    if (current == FirstRunStep.FINISH) {
        // Demo captures must hold the finale long enough to compare its settled frame.
        // The live flow still completes automatically after the animation.
        OnboardingFinale(::finish, holdInDemo = demo && BuildConfig.DEBUG && start == "finale")
        return
    }
    val previous = current.previous(plan)
    val back = { if (previous != null) step = previous else confirm = true }
    val next = { if (step == current) step = current.next(plan) }
    BackHandler(onBack = back)
    val pages = rememberSaveableStateHolder()
    Column(
        Modifier.fillMaxSize().statusBarsPadding(),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Box(Modifier.weight(1f).widthIn(max = 620.dp).fillMaxWidth()) {
            AnimatedContent(
                targetState = current, transitionSpec = {
                    fadeIn(tween(175)) togetherWith fadeOut(tween(100))
                }, label = "Setup page",
            ) { page ->
                pages.SaveableStateProvider(page.name) {
                    Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally) {
                        if (page != FirstRunStep.INTRO) {
                            OnboardingHeader(page, plan, back.takeIf { previous != null })
                        }
                        val advance = { if (page == current) next() }
                        when (page) {
                            FirstRunStep.INTRO -> OnboardingTour(start, plan, advance)
                            FirstRunStep.TEAM -> OnboardingTeams(start, { step = FirstRunStep.CREATE }, advance)
                            FirstRunStep.CREATE -> OnboardingCreateTeam(advance)
                            FirstRunStep.PAIR -> OnboardingPair(if (review) "pair-review" else start, email, advance)
                            FirstRunStep.PERMISSIONS -> OnboardingPermissionStep(permissions ?: "permissions", advance)
                            FirstRunStep.NOTIFICATIONS -> OnboardingPermissionStep("notifications", advance)
                            FirstRunStep.PLANS -> if (sellsPlans) SetupDemoPlans(advance, start)
                                else LaunchedEffect(Unit) { advance() }
                            FirstRunStep.FINISH -> Unit
                        }
                    }
                }
            }
        }
        Row(Modifier.widthIn(max = 480.dp).padding(horizontal = 16.dp),
            horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically) {
            email?.let {
                Text("Signed in as $it  ·", color = colors.onSurfaceVariant,
                    fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false))
            }
            TextButton({ confirm = true }, contentPadding = PaddingValues(horizontal = 8.dp)) {
                Text("Sign out", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = colors.onBackground)
            }
        }
    }
    if (confirm) {
        AlertDialog(onDismissRequest = { if (!signingOut) confirm = false },
            title = { Text("Sign out and start over?") },
            text = { Text(error ?: "You can sign in again with this or another account.") },
            confirmButton = {
                TextButton(enabled = !signingOut, onClick = {
                    signingOut = true
                    scope.launch {
                        try {
                            if (!demo || reviewAccount) identity.signOut()
                            // Email sign-in keeps the enclosing root on its welcome route.
                            // Reset this nested stack too, even when the route didn't change.
                            step = null
                            signOut()
                        } catch (e: IdentityError) {
                            error = e.message
                        } finally {
                            signingOut = false
                        }
                    }
                }) { Text("Sign out", color = colors.error) }
            },
            dismissButton = { TextButton({ confirm = false; error = null }, enabled = !signingOut) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
        )
    }
}

@Composable
internal fun OnboardingHeader(
    page: FirstRunStep, plan: List<FirstRunStep>, back: (() -> Unit)? = null, skip: (() -> Unit)? = null,
) {
    val colors = MaterialTheme.colorScheme
    val index = plan.indexOf(page.progressStep).coerceAtLeast(0)
    Box(Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(horizontal = 16.dp), contentAlignment = Alignment.Center) {
        if (back != null) {
            IconButton(back, Modifier.align(Alignment.CenterStart).background(colors.surface, CircleShape)) {
                Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back", tint = colors.onBackground)
            }
        }
        Row(Modifier.semantics { contentDescription = "Setup step ${index + 1} of ${plan.size}" },
            horizontalArrangement = Arrangement.spacedBy(5.dp)) {
            repeat(plan.size) { position ->
                val width by animateDpAsState(if (position == index) 26.dp else 16.dp, label = "Setup progress")
                val brush = if (position <= index) Brush.horizontalGradient(onboardingGradient)
                    else Brush.horizontalGradient(List(2) { colors.onBackground.copy(alpha = .12f) })
                Spacer(Modifier.size(width, 4.dp).background(brush, CircleShape))
            }
        }
        if (skip != null) {
            TextButton(skip, Modifier.align(Alignment.CenterEnd).background(colors.surface, CircleShape)) {
                Text("Skip", color = colors.onBackground, fontSize = 16.sp)
            }
        }
    }
}

@Composable
private fun OnboardingFinale(finish: () -> Unit, holdInDemo: Boolean = false) {
    var finished by remember { mutableStateOf(false) }
    fun done() {
        if (!finished) {
            finished = true
            finish()
        }
    }
    val view = LocalView.current
    val clock = remember { Animatable(if (ValueAnimator.areAnimatorsEnabled()) 0f else 1.35f) }
    LaunchedEffect(Unit) {
        view.performHapticFeedback(android.view.HapticFeedbackConstants.CLOCK_TICK)
        if (clock.value == 1.35f) kotlinx.coroutines.delay(500)
        else clock.animateTo(1.35f, tween(1350, easing = LinearEasing))
        if (!holdInDemo) done()
    }
    Column(Modifier.fillMaxSize().clickable { done() }.offset(y = (-24).dp),
        verticalArrangement = Arrangement.spacedBy(26.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.size(160.dp), contentAlignment = Alignment.Center) {
            Canvas(Modifier.fillMaxSize()) {
                val t = clock.value
                val progress = introOut(t, .05f, .75f)
                drawCircle(Brush.sweepGradient(onboardingGradient), (28.8f + 52.8f * progress).dp.toPx(),
                    alpha = .9f * (1 - progress), style = Stroke(2.dp.toPx()))
                if (t in 0.12f..0.85f) {
                    val rays = introOut(t, .12f, .62f)
                    val radius = (46 + 18 * rays).dp.toPx()
                    val color = Brush.horizontalGradient(onboardingGradient,
                        center.x - 1.5.dp.toPx(), center.x + 1.5.dp.toPx())
                    repeat(8) { ray ->
                        rotate(45f * ray + 22.5f) {
                            drawLine(color, center - Offset(0f, radius - 4.5.dp.toPx()),
                                center - Offset(0f, radius + 4.5.dp.toPx()),
                                strokeWidth = 3.dp.toPx(), cap = StrokeCap.Round,
                                alpha = ((.85f - t) / .35f).coerceIn(0f, 1f))
                        }
                    }
                }
            }
            Image(painterResource(R.drawable.launch_mark), null, Modifier.height(67.dp).graphicsLayer {
                val t = clock.value
                val omega = (2 * PI / .7).toFloat()
                val damped = omega * sqrt(1 - .68f * .68f)
                val progress = if (t >= .7f) 1f else 1 - exp(-.68f * omega * t) *
                    (cos(damped * t) + .68f * omega / damped * sin(damped * t))
                scaleX = .4f + .6f * progress
                scaleY = scaleX
                alpha = (progress * 1.6f).coerceIn(0f, 1f)
            })
        }
        Text("You're all set", fontSize = 28.sp, fontWeight = FontWeight.SemiBold,
            color = MaterialTheme.colorScheme.onBackground,
            modifier = Modifier.graphicsLayer {
                alpha = introOut(clock.value, .32f, .72f)
                translationY = 8.dp.toPx() * (1 - alpha)
            })
    }
}
