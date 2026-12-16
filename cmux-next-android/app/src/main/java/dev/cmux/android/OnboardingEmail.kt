package dev.cmux.android

import android.os.SystemClock
import android.text.InputType
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.keyframes
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.core.widget.doAfterTextChanged
import java.text.Normalizer
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive

/** Input adapter for the six boxes in EmailCodeEntry.swift. */
internal object EmailEntry {
    const val size = 6
    const val resendMs = 30_000L

    fun secondsLeft(deadline: Long, now: Long): Int =
        ((deadline - now).coerceAtLeast(0) + 999L).div(1000L).toInt()

    // A paste from Mail can contain prose. Prefer an uppercase code, even
    // when a later lowercase word or timestamp has the same length.
    fun insert(before: String, incoming: String): String {
        val folded = buildString {
            Normalizer.normalize(incoming, Normalizer.Form.NFKC).codePoints().forEach { cp ->
                if (Character.isDigit(cp)) append(Character.digit(cp, 10)) else appendCodePoint(cp)
            }
        }
        fun accepted(word: String) = word.filter { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' }
        val clean = accepted(folded)
        if (clean.length == size) return clean.uppercase()
        if (clean.length < size) return (before + clean.uppercase()).take(size)
        val words = folded.split(Regex("[\\s\\p{Z}]+")).map(::accepted)
        val candidates = words.asReversed().filter { it.length == size }
        fun upper(word: String) = word.none { it in 'a'..'z' }
        candidates.firstOrNull(::upper)?.let { return it }
        var group = ""
        var found: String? = null
        for (word in words) {
            if (!upper(word)) group = ""
            else if (word.isNotEmpty()) {
                group = (group + " " + word).trim()
                while (group.count { it != ' ' } > size) group = group.substringAfter(' ', "")
                group.replace(" ", "").takeIf { it.length == size }?.let { found = it }
            }
        }
        return found ?: (candidates.firstOrNull { it.any(Char::isDigit) } ?: candidates.firstOrNull())
            ?.uppercase() ?: before
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun OnboardingEmail(start: String, close: () -> Unit, verified: () -> Unit) {
    val identity = LocalIdentity.current
    val demo = LocalDemo.current
    val colors = MaterialTheme.colorScheme
    val initial = start.substringAfter("email:", "").trim()
    val preview = demo && start in setOf("email-code", "email-error")
    // Keep the code and address outside the saved-state bundle.
    var email by remember { mutableStateOf(if (preview) "aziz@example.com" else initial) }
    var checking by remember { mutableStateOf(preview || IdentityProtocol.validEmail(initial)) }
    var code by remember { mutableStateOf("") }
    var delivery by remember { mutableIntStateOf(0) }
    var sending by remember { mutableStateOf(false) }
    var verifying by remember { mutableStateOf(false) }
    var failure by remember { mutableStateOf(if (demo && start == "email-error") "That code is invalid or expired." else null) }
    var failures by remember { mutableIntStateOf(0) }
    var deadline by remember { mutableLongStateOf(SystemClock.elapsedRealtime() + EmailEntry.resendMs) }
    val complete by rememberUpdatedState(verified)
    val valid = IdentityProtocol.validEmail(email)

    fun changeEmail() {
        code = ""
        sending = false
        verifying = false
        checking = false
        failure = null
    }
    fun send() {
        if (!valid || sending || verifying) return
        if (demo) {
            failure = "Email sign-in is unavailable in the demo. Reopen cmux to use your account."
            return
        }
        email = email.trim()
        checking = true
        sending = true
        failure = null
        code = ""
        deadline = SystemClock.elapsedRealtime() + EmailEntry.resendMs
        delivery++
    }
    // The code page opens immediately. Its check waits for the current
    // delivery, and leaving the page cancels both jobs.
    if (checking) {
        LaunchedEffect(delivery) {
            if (!sending || demo) return@LaunchedEffect
            try {
                identity.sendEmail(email)
                ensureActive()
                sending = false
            } catch (e: IdentityError) {
                ensureActive()
                changeEmail()
                failure = e.message
            }
        }
        LaunchedEffect(code, sending) {
            if (code.length != EmailEntry.size || sending) return@LaunchedEffect
            verifying = true
            try {
                if (demo) throw IdentityError("Email verification is unavailable in the demo.")
                identity.verifyEmail(email, code)
                ensureActive()
                complete()
            } catch (e: IdentityError) {
                ensureActive()
                failure = e.message
                code = ""
                failures++
                verifying = false
            }
        }
    }
    ModalBottomSheet(
        onDismissRequest = close,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = if (colors.background.luminance() < .5f) colors.surface else colors.background,
        properties = ModalBottomSheetProperties(
            securePolicy = if (demo || !checking) SecureFlagPolicy.Inherit else SecureFlagPolicy.SecureOn,
        ),
        dragHandle = null,
    ) {
        BackHandler(enabled = checking) { changeEmail() }
        Column(
            Modifier.fillMaxHeight(.94f).fillMaxWidth().imePadding().padding(horizontal = 20.dp, vertical = 12.dp),
        ) {
            IconButton(onClick = { if (checking) changeEmail() else close() }) {
                if (checking) Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back")
                else Icon(Icons.Default.Close, "Close")
            }
            Column(Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState())) {
                Text(
                    if (checking) "Check your email" else "What's your email?",
                    Modifier.padding(top = 8.dp).semantics { heading() },
                    fontWeight = FontWeight.SemiBold, fontSize = 21.sp,
                )
                Text(
                    if (checking) "Enter the code we sent to $email." else "We'll send you a code to sign in.",
                    Modifier.padding(top = 6.dp, bottom = 20.dp), color = colors.onSurfaceVariant,
                )
                if (checking) {
                    EmailCodeBoxes(code, verifying, failures) {
                        if (!verifying && code != it) {
                            failure = null
                            code = it
                        }
                    }
                } else {
                    val focus = remember { FocusRequester() }
                    TextField(
                        value = email,
                        onValueChange = { email = it; failure = null },
                        modifier = Modifier.fillMaxWidth().focusRequester(focus).semantics { contentDescription = "Email" },
                        placeholder = { Text("name@example.com") },
                        shape = RoundedCornerShape(12.dp),
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email, imeAction = ImeAction.Next),
                        keyboardActions = KeyboardActions(onNext = { send() }),
                    )
                    LaunchedEffect(Unit) { focus.requestFocus() }
                }
                failure?.let {
                    Text(it, Modifier.fillMaxWidth().padding(top = 12.dp).semantics { liveRegion = LiveRegionMode.Polite },
                        color = colors.error, fontSize = 14.sp, textAlign = if (checking) TextAlign.Center else TextAlign.Start)
                }
                if (checking) {
                    ResendButton(deadline, !sending && !verifying) { send() }
                    OnboardingButton("Use a different email", primary = false) { changeEmail() }
                }
            }
            if (!checking) OnboardingButton("Continue", enabled = valid) { send() }
        }
    }
}

@Composable
private fun ResendButton(deadline: Long, enabled: Boolean, send: () -> Unit) {
    var seconds by remember(deadline) { mutableIntStateOf(EmailEntry.secondsLeft(deadline, SystemClock.elapsedRealtime())) }
    LaunchedEffect(deadline) {
        while (seconds > 0) {
            delay(1_000L)
            seconds = EmailEntry.secondsLeft(deadline, SystemClock.elapsedRealtime())
        }
    }
    Spacer(Modifier.height(20.dp))
    OnboardingButton(
        if (seconds > 0) "Resend in 0:" + seconds.toString().padStart(2, '0') else "Resend code",
        enabled = enabled && seconds == 0, primary = false, onClick = send,
    )
}

@Composable
private fun EmailCodeBoxes(code: String, verifying: Boolean, failures: Int, update: (String) -> Unit) {
    val colors = MaterialTheme.colorScheme
    val shake = remember { Animatable(0f) }
    var focused by remember { mutableStateOf(false) }
    LaunchedEffect(failures) {
        if (failures > 0) shake.animateTo(0f, keyframes {
            durationMillis = 280
            -8f at 50
            8f at 100
            -5f at 160
            5f at 220
        })
    }
    val scale = LocalDensity.current.fontScale.coerceAtLeast(1f)
    val count = if (scale >= 1.5f) 3 else 6
    val latestCode by rememberUpdatedState(code)
    val onEdit by rememberUpdatedState(update)
    val locked by rememberUpdatedState(verifying)
    val shape = RoundedCornerShape(12.dp)
    Box(Modifier.fillMaxWidth().graphicsLayer { translationX = shake.value.dp.toPx() }, contentAlignment = Alignment.Center) {
        Column(
            Modifier.alpha(if (verifying) .4f else 1f).clearAndSetSemantics { },
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            repeat(EmailEntry.size / count) { row ->
                val width = if (count == 3) (48f * scale).coerceAtMost(100f) else 48f
                Row(Modifier.widthIn(max = (count * width + 8 * (count - 1)).dp).fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    repeat(count) { col ->
                        val index = row * count + col
                        val active = focused && index == code.length.coerceAtMost(EmailEntry.size - 1)
                        Box(
                            Modifier.weight(1f).height((56 * scale).dp).background(colors.surfaceVariant, shape)
                                .then(if (active) Modifier.border(2.dp, colors.onBackground, shape) else Modifier),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(code.getOrNull(index)?.toString().orEmpty(),
                                fontSize = 22.sp, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.Medium)
                        }
                    }
                }
            }
        }
        // One native field owns input, paste, autofill and accessibility for all six boxes.
        AndroidView(
            modifier = Modifier.matchParentSize(),
            factory = { context ->
                EditText(context).apply {
                    isSaveEnabled = false
                    setSingleLine()
                    inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS or
                        InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS
                    imeOptions = EditorInfo.IME_ACTION_DONE or EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
                    setAutofillHints("smsOTPCode", "emailOTPCode")
                    contentDescription = "Code"
                    background = null
                    setTextColor(android.graphics.Color.TRANSPARENT)
                    isCursorVisible = false
                    setOnFocusChangeListener { _, has -> focused = has }
                    doAfterTextChanged { value ->
                        val raw = value.toString()
                        val previous = latestCode
                        if (raw != previous) {
                            val insertion = if (raw.startsWith(previous)) raw.drop(previous.length) else raw
                            val prefix = if (raw.startsWith(previous)) previous else ""
                            // Prevent edits while the request is in flight without
                            // disabling the view or dropping the keyboard.
                            val normalized = if (locked) previous else EmailEntry.insert(prefix, insertion)
                            if (raw != normalized) {
                                setText(normalized)
                                setSelection(normalized.length)
                            }
                            onEdit(normalized)
                        }
                    }
                    post {
                        if (isAttachedToWindow && requestFocus()) {
                            context.getSystemService(InputMethodManager::class.java)?.showSoftInput(this, 0)
                        }
                    }
                }
            },
            update = { field ->
                if (field.text.toString() != code) field.setText(code)
                field.setSelection(code.length)
            },
        )
        if (verifying) CmuxSpinner(Modifier.size(24.dp), strokeWidth = 2.dp, role = "button")
    }
}
