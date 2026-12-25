package dev.cmux.android

import android.Manifest
import android.content.Intent
import android.net.Uri
import android.os.SystemClock
import android.provider.Settings
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.core.*
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner
import java.util.Locale
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

@Composable
internal fun ChiefCallRoute(
    start: String,
    onBack: () -> Unit,
    open: (String) -> Unit,
    conversation: String? = null,
    title: String = "Chief",
) {
    val demo = LocalDemo.current
    if (start.startsWith("chief-computer")) {
        ChiefCallComputer(start, onBack, open)
        return
    }
    val identity = LocalIdentity.current
    val prefs = LocalPrefs.current
    if (!BuildConfig.DEBUG || !demo && !prefs.getBoolean("calls", false) && !prefs.getBoolean("voice", false)) {
        LaunchedEffect(Unit) { onBack() }
        return
    }
    val live = LocalLive.current
    val feed = LocalFeed.current
    val mac by live.macId.collectAsState()
    val team by live.teamId.collectAsState()
    // Do not move the call when the workspace selection or the roster changes.
    val location = remember(conversation, live) { mac to team }
    val scope = rememberCoroutineScope()
    val inbox = LocalChiefInbox.current?.takeIf { !demo && conversation == null && it.session.macId == location.first }
    val chief = remember(conversation, live) {
        inbox?.session ?:
        ChiefSession(demo, "chief", location.first, conversation, live, identity, prefs, scope)
    }
    var reconnect by remember { mutableIntStateOf(0) }
    if (inbox == null) LaunchedEffect(chief, reconnect) { if (!demo && chief.macId == mac) chief.listen() }
    var attempt by remember(chief) { mutableIntStateOf(0) }
    val call = remember(chief, attempt) {
        ChiefCallSession(if (attempt == 0) start else "chief-call", chief, live, feed, identity, title,
            prefs.getString("callModel", null) ?: defaultCallModel,
            prefs.getString("callVoice", null) ?: defaultCallVoice)
    }
    var checking by remember(call) { mutableStateOf(false) }
    var consent by remember(call) { mutableStateOf(false) }
    var minimized by remember(call) { mutableStateOf(demo && start == "chief-call-minimized") }
    var keyboard by remember(call) { mutableStateOf(demo && start == "chief-call-keyboard") }
    val lifecycle = checkNotNull(LocalView.current.findViewTreeLifecycleOwner()).lifecycle
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (!demo && call.stage == CallStage.READY) {
            if (granted && lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) {
                scope.launch { call.connect() }
            } else call.end(ChiefCallFailure.MICROPHONE)
        }
    }
    DisposableEffect(call, lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP && !demo &&
                call.stage in setOf(CallStage.LIVE, CallStage.CONNECTING)) call.end()
        }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            call.end()
        }
    }
    LaunchedEffect(call, mac, team) {
        if (!demo && location != (mac to team)) call.end(ChiefCallFailure.CHANGED)
    }
    LaunchedEffect(call, chief.rows, call.stage) {
        if (!demo) call.chiefReplies()
        if (call.stage == CallStage.ENDED) minimized = false
    }
    LaunchedEffect(call, call.stage) {
        if (!demo && call.stage == CallStage.CONNECTING) {
            delay(30_000)
            if (call.stage == CallStage.CONNECTING) call.end(ChiefCallFailure.CONNECTION)
        }
    }
    BackHandler {
        when {
            keyboard -> keyboard = false
            minimized -> minimized = false
            call.stage == CallStage.LIVE -> minimized = true
            else -> { call.end(); onBack() }
        }
    }
    fun checkKey() {
        if (!demo && !checking) {
            checking = true
            scope.launch {
                try {
                    if (identity.chiefCallKey() == null) call.end(ChiefCallFailure.KEY)
                    else if (call.stage == CallStage.READY && lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) {
                        permission.launch(Manifest.permission.RECORD_AUDIO)
                    }
                } catch (_: IdentityError) {
                    call.end(ChiefCallFailure.CONNECTION)
                } finally {
                    checking = false
                }
            }
        }
    }
    val context = LocalContext.current
    if (minimized) {
        Box(Modifier.fillMaxSize()) {
            ChiefThread("chief", chief, title, "", { minimized = false },
                { if (it == "chief-call") minimized = false else open(it) },
                { if (demo) chief.retryDemo() else reconnect++ })
            Row(Modifier.align(Alignment.TopCenter).statusBarsPadding().padding(top = 4.dp)
                .clip(CircleShape).background(Color(0xff16643e)).clickable { minimized = false }
                .padding(horizontal = 14.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Default.Call, "Return to call", tint = Color.White, modifier = Modifier.size(18.dp))
                Text(title, Modifier.padding(horizontal = 8.dp), color = Color.White)
                CallElapsed(call)
            }
        }
    } else {
        CallBody(call, title, chief.engine.avatar, keyboard,
            toggleKeyboard = { keyboard = !keyboard },
            minimize = { minimized = true; keyboard = false },
            start = {
                if (demo) scope.launch { call.connect() }
                else if (!chief.agreed && chief.canSend) consent = true
                else checkKey()
            },
            retry = { attempt++; keyboard = false },
            settings = {
                if (call.failure == ChiefCallFailure.MICROPHONE) {
                    if (!demo) context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.fromParts("package", context.packageName, null)))
                    onBack()
                } else open("settings-calls")
            },
            done = onBack)
    }
    if (consent) AlertDialog(
        onDismissRequest = { consent = false },
        title = { Text(stringResource(R.string.ios_chief_mobile_chief_aiconsent_title)) },
        text = {
            Text("When you ask Chief to work on your Mac, Chief shares messages with " +
                chief.engine.providerLabel + ". You can turn this off in Chief’s info.")
        },
        confirmButton = {
            TextButton({
                chief.grantConsent()
                consent = false
                checkKey()
            }) { Text("Agree and Continue") }
        },
        dismissButton = { TextButton({ consent = false }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
    )
    call.pending?.let { request ->
        AlertDialog(onDismissRequest = { call.confirm(false) },
            title = { Text("Send to $title?") },
            text = { Text(request.second, Modifier.verticalScroll(rememberScrollState())) },
            confirmButton = { TextButton({ call.confirm(true) }) { Text(stringResource(R.string.ios_voice_chieflive_button_send)) } },
            dismissButton = { TextButton({ call.confirm(false) }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } })
    }
}

private val callMuted = Color.White.copy(alpha = .68f)
private val callCapsule = Color.White.copy(alpha = .12f)

@Composable
private fun CallBody(
    call: ChiefCallSession, title: String, avatar: String, keyboard: Boolean,
    toggleKeyboard: () -> Unit, minimize: () -> Unit, start: () -> Unit,
    retry: () -> Unit, settings: () -> Unit, done: () -> Unit,
) {
    val running = call.stage == CallStage.LIVE
    val failed = call.failure
    BoxWithConstraints(Modifier.fillMaxSize().background(Brush.verticalGradient(
        listOf(Color(0xff30333d), Color(0xff101218), Color(0xff050507)))).statusBarsPadding()) {
        val compact = maxHeight < 480.dp
        Column(Modifier.fillMaxSize().padding(horizontal = 20.dp, vertical = 8.dp),
            horizontalAlignment = Alignment.CenterHorizontally) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                if (running) IconButton(minimize) {
                    Icon(Icons.Default.KeyboardArrowDown, "Minimize call", tint = Color.White)
                }
                Spacer(Modifier.weight(1f))
                val model = if (call.demo) "Demo call" else when (call.model) {
                    defaultCallModel -> "GPT Realtime 2.1"
                    else -> "GPT Realtime 2.1 mini"
                }
                Text(model, Modifier.background(callCapsule, CircleShape).padding(horizontal = 11.dp, vertical = 6.dp),
                    color = callMuted, fontSize = 12.sp)
            }
            if (!compact) CallAvatar(call, avatar)
            Text(title, Modifier.semantics { heading() }, fontSize = 22.sp,
                color = Color.White, fontWeight = FontWeight.SemiBold)
            Row(Modifier.padding(top = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(call.status, Modifier.semantics { liveRegion = LiveRegionMode.Polite }, color = callMuted)
                if (call.started > 0 && failed == null) {
                    Text(" · ", color = callMuted)
                    CallElapsed(call)
                }
            }
            Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                when {
                    failed != null -> Text(failed.reason, Modifier.verticalScroll(rememberScrollState()),
                        color = Color.White, textAlign = TextAlign.Center)
                    call.stage == CallStage.READY -> Text(
                        if (call.demo) "Try the call controls. This demo uses no microphone or API key."
                        else "Your microphone, call text and requested Chief context go directly to OpenAI. " +
                            "OpenAI bills your account. Ending the call stops the microphone.",
                        Modifier.verticalScroll(rememberScrollState()), color = callMuted, textAlign = TextAlign.Center)
                    call.stage == CallStage.CONNECTING -> CmuxSpinner(color = Color.White, role = "connecting")
                    else -> Captions(call)
                }
            }
            if (running && keyboard) CallKeyboard(call)
            Row(Modifier.fillMaxWidth().padding(top = 12.dp),
                horizontalArrangement = Arrangement.SpaceEvenly, verticalAlignment = Alignment.CenterVertically) {
                when (call.stage) {
                    CallStage.READY -> {
                        TextButton(done) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel), color = Color.White) }
                        Button(start) { Text("Start Call") }
                    }
                    CallStage.ENDED -> {
                        when (failed) {
                            ChiefCallFailure.MICROPHONE, ChiefCallFailure.KEY, ChiefCallFailure.MODEL ->
                                TextButton(settings) { Text("Open Settings", color = Color.White) }
                            ChiefCallFailure.LIMIT, ChiefCallFailure.CONNECTION ->
                                TextButton(retry) { Text("Try Again", color = Color.White) }
                            else -> Unit
                        }
                        Button(done) { Text("Done") }
                    }
                    else -> {
                        if (running) {
                            CallButton("Mute", if (call.muted) Icons.Default.MicOff else Icons.Default.Mic, call.muted, call::mute)
                            CallButton("Speaker", Icons.Default.VolumeUp, call.speaker, call::switchSpeaker)
                            CallButton("Keyboard", Icons.Default.Keyboard, keyboard, toggleKeyboard)
                        }
                        CallButton("End", Icons.Default.CallEnd, false, { call.end() }, Color(0xffff3b30))
                    }
                }
            }
        }
    }
}

@Composable
private fun CallElapsed(call: ChiefCallSession) {
    var now by remember(call) { mutableLongStateOf(SystemClock.elapsedRealtime()) }
    LaunchedEffect(call, call.stopped) {
        while (call.stopped == 0L) {
            now = SystemClock.elapsedRealtime()
            delay(1000)
        }
    }
    val elapsed = ((call.stopped.takeIf { it > 0 } ?: now) - call.started).coerceAtLeast(0L) / 1000
    Text(String.format(Locale.ROOT, "%d:%02d", elapsed / 60, elapsed % 60), color = callMuted)
}

@Composable
private fun CallAvatar(call: ChiefCallSession, avatar: String) {
    val pulse = if (call.speaking && android.animation.ValueAnimator.areAnimatorsEnabled()) {
        val transition = rememberInfiniteTransition(label = "Voice")
        transition.animateFloat(128f, 150f, infiniteRepeatable(tween(630), RepeatMode.Reverse), label = "Ring").value
    } else 136f
    Box(Modifier.size(160.dp), contentAlignment = Alignment.Center) {
        if (call.speaking || call.listening) {
            Box(Modifier.size(pulse.dp).border(3.dp,
                if (call.listening) Color(0xff34c759) else Color.White.copy(alpha = .4f), CircleShape))
        }
        Box(Modifier.size(120.dp).background(Brush.verticalGradient(listOf(Color(0xff6b6b6b),
            Color(0xff424242))), CircleShape).clip(CircleShape)
            .clickable(call.speaking, onClickLabel = "Interrupt Chief", onClick = call::interrupt),
            contentAlignment = Alignment.Center) {
            Text(avatar, color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 36.sp)
        }
    }
}

@Composable
private fun Captions(call: ChiefCallSession) {
    if (call.captions.isEmpty() && call.partial.isBlank() && call.partialUser.isBlank()) {
        Text(stringResource(R.string.ios_voice_chieflive_hint),
            textAlign = TextAlign.Center, color = callMuted)
        return
    }
    LazyColumn(Modifier.fillMaxSize(), reverseLayout = true, verticalArrangement = Arrangement.spacedBy(12.dp),
        contentPadding = PaddingValues(vertical = 16.dp)) {
        if (call.partialUser.isNotBlank()) item {
            Text(call.partialUser, Modifier.fillMaxWidth(), color = callMuted, textAlign = TextAlign.End)
        }
        if (call.partial.isNotBlank()) item { Text(call.partial, color = callMuted, fontSize = 20.sp) }
        items(call.captions.asReversed()) { line ->
            when (line.who) {
                "You" -> Text(line.text, Modifier.fillMaxWidth().padding(start = 48.dp), color = callMuted,
                    textAlign = TextAlign.End, fontSize = 17.sp)
                "" -> Text(line.text, Modifier.background(Color(0x222fc36d), CircleShape)
                    .padding(horizontal = 12.dp, vertical = 7.dp), fontSize = 13.sp, color = Color(0xff4dcc84))
                else -> Text(line.text, color = Color.White, fontSize = 20.sp, fontWeight = FontWeight.Medium)
            }
        }
    }
}

@Composable
private fun CallKeyboard(call: ChiefCallSession) {
    var draft by remember { mutableStateOf("") }
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { focus.requestFocus() }
    fun submit() { if (call.type(draft.trim())) draft = "" }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        BasicTextField(draft, { draft = it }, Modifier.weight(1f).focusRequester(focus)
            .background(callCapsule, RoundedCornerShape(20.dp)).padding(horizontal = 14.dp, vertical = 10.dp),
            maxLines = 4, textStyle = MaterialTheme.typography.bodyLarge.copy(color = Color.White),
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
            keyboardActions = KeyboardActions(onSend = { submit() }),
            cursorBrush = SolidColor(Color.White), decorationBox = { content ->
                if (draft.isEmpty()) Text(stringResource(R.string.ios_voice_chieflive_typeplaceholder), color = callMuted)
                content()
            })
        IconButton(::submit, enabled = draft.isNotBlank()) {
            Icon(Icons.Default.ArrowCircleUp, stringResource(R.string.ios_voice_chieflive_button_send), tint = if (draft.isBlank()) callMuted else Color.Green)
        }
    }
}

@Composable
private fun RowScope.CallButton(
    title: String, icon: ImageVector, active: Boolean, press: () -> Unit, tint: Color? = null,
) {
    val stateLabel = stringResource(
        if (active) R.string.ios_voice_chieflive_value_on else R.string.ios_voice_chieflive_value_off,
    )
    Column(Modifier.weight(1f).clip(RoundedCornerShape(16.dp)).clickable(onClick = press)
        .semantics { if (tint == null) stateDescription = stateLabel },
        horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.padding(horizontal = 2.dp).widthIn(max = 68.dp).fillMaxWidth().aspectRatio(1f)
            .background(tint ?: if (active) Color.White else callCapsule, CircleShape),
            contentAlignment = Alignment.Center) {
            Icon(icon, null, tint = if (active) Color.Black else Color.White)
        }
        Text(title, color = Color.White, modifier = Modifier.padding(top = 6.dp), fontSize = 12.sp)
    }
}
