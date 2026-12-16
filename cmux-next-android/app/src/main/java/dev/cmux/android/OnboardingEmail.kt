package dev.cmux.android

import android.content.Context
import android.os.SystemClock
import android.text.InputType
import android.view.inputmethod.EditorInfo
import android.widget.EditText
import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.keyframes
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.core.view.SoftwareKeyboardControllerCompat
import androidx.core.widget.doAfterTextChanged
import java.text.Normalizer
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive

/** Input adapter for the six boxes in EmailCodeEntry.swift. */
internal object EmailEntry {
    const val size = 6
    const val resendMs = 30_000L
    enum class Page { ADDRESS, CODE, ERROR }

    fun page(start: String, preview: Boolean): Page? = when (start) {
        "email", "signin" -> Page.ADDRESS
        "email-code" -> if (preview) Page.CODE else Page.ADDRESS
        "email-error" -> if (preview) Page.ERROR else Page.ADDRESS
        else -> null
    }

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
internal fun OnboardingEmail(
    page: EmailEntry.Page, close: () -> Unit, verified: () -> Unit, mockEmailDone: (() -> Unit)?,
) {
    val identity = LocalIdentity.current
    val demo = LocalDemo.current
    val colors = MaterialTheme.colorScheme
    val mock = BuildConfig.DEBUG && demo && mockEmailDone != null
    val preview = mock && page != EmailEntry.Page.ADDRESS
    // Keep the code and address outside the saved-state bundle.
    var email by remember { mutableStateOf(if (preview) "someone@example.com" else "") }
    var checking by remember { mutableStateOf(preview) }
    var code by remember { mutableStateOf("") }
    var delivery by remember { mutableIntStateOf(0) }
    var sending by remember { mutableStateOf(false) }
    var verifying by remember { mutableStateOf(false) }
    var failure by remember { mutableStateOf(
        if (preview && page == EmailEntry.Page.ERROR) "Invalid code. Please try again." else null
    ) }
    var failures by remember { mutableIntStateOf(0) }
    var deadline by remember { mutableLongStateOf(SystemClock.elapsedRealtime() + EmailEntry.resendMs) }
    val complete by rememberUpdatedState(verified)
    val valid = IdentityProtocol.validEmail(email) || (mock && email.trim() == "42")
    val sheet = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val dark = colors.background.luminance() < .5f

    fun changeEmail() {
        code = ""
        sending = false
        verifying = false
        checking = false
        failure = null
    }
    fun send() {
        if (!valid || sending || verifying) return
        if (demo && !mock) {
            failure = "Email sign-in is unavailable in the demo. Reopen cmux to use your account."
            return
        }
        email = email.trim()
        checking = true
        sending = !demo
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
                if (demo) {
                    // Match the iOS DEBUG mock only. No account, token or verified-login
                    // callback is involved, even when the mock code is accepted.
                    if (BuildConfig.DEBUG && mock && code == "424242") mockEmailDone?.invoke()
                    else throw IdentityError("Invalid code. Please try again.")
                } else {
                    identity.verifyEmail(email, code)
                    ensureActive()
                    complete()
                }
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
        sheetState = sheet,
        shape = RoundedCornerShape(topStart = 36.dp, topEnd = 36.dp),
        containerColor = if (dark) colors.surface else colors.background,
        properties = ModalBottomSheetProperties(
            securePolicy = if (demo || !checking) SecureFlagPolicy.Inherit else SecureFlagPolicy.SecureOn,
        ),
        dragHandle = null,
    ) {
        BackHandler(enabled = checking) { changeEmail() }
        // The IME can leave only 330 dp of sheet height on a 320 × 640 dp phone.
        // Measure the space left by the actual keyboard, including split windows.
        // Reduce gaps only. Keep the editor, tap targets and scroll fallback intact.
        val normalCodeHeightPx = with(LocalDensity.current) { 400.dp.roundToPx() }
        var shortSheet by remember { mutableStateOf(false) }
        val compact = checking && shortSheet
        Column(
            Modifier.fillMaxHeight(.925f).fillMaxWidth().imePadding()
                .onSizeChanged { shortSheet = it.height < normalCodeHeightPx }
                .padding(horizontal = 20.dp, vertical = if (compact) 8.dp else 12.dp),
        ) {
            Box(Modifier.height(if (compact) 48.dp else 52.dp), contentAlignment = Alignment.CenterStart) {
                IconButton(
                    onClick = { if (checking) changeEmail() else close() },
                    modifier = Modifier.offset(x = (-4).dp).size(44.dp).background(colors.onBackground.copy(alpha = .09f), CircleShape)
                        .border(.5.dp, colors.onBackground.copy(alpha = .16f), CircleShape),
                ) {
                    if (checking) Icon(Icons.AutoMirrored.Filled.KeyboardArrowLeft, "Back", Modifier.size(28.dp))
                    else Icon(Icons.Default.Close, "Close", Modifier.size(21.dp))
                }
            }
            // Reset the offset when switching editors, keeping the same composition
            // group as the native code field and the address field trade places.
            val scroll = rememberSaveable(checking, saver = ScrollState.Saver) { ScrollState(0) }
            Column(Modifier.weight(1f).fillMaxWidth().verticalScroll(scroll)) {
                Text(
                    if (checking) "Check your email" else "What's your email?",
                    Modifier.padding(top = if (compact) 4.dp else 12.dp).semantics { heading() },
                    fontWeight = FontWeight.SemiBold, fontSize = 20.sp, lineHeight = 24.sp,
                )
                Text(
                    if (checking) "Enter the code we sent to $email." else "We'll send you a code to sign in.",
                    Modifier.padding(
                        top = if (compact) 4.dp else 6.dp,
                        bottom = when {
                            compact -> 8.dp
                            checking -> 24.dp
                            else -> 20.dp
                        },
                    ),
                    color = colors.onSurfaceVariant, fontSize = 15.sp, lineHeight = 20.sp,
                )
                if (checking) {
                    EmailCodeBoxes(code, verifying, failures, sheet.currentValue == SheetValue.Expanded) {
                        if (!verifying && code != it) {
                            failure = null
                            code = it
                        }
                    }
                } else {
                    val focus = remember { FocusRequester() }
                    OnboardingInput(
                        value = email,
                        onValueChange = { email = it; failure = null },
                        modifier = Modifier.focusRequester(focus),
                        label = "Email", hint = "name@example.com",
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email,
                            imeAction = ImeAction.Next, autoCorrectEnabled = false),
                        keyboardActions = KeyboardActions(onNext = { send() }),
                    )
                    LaunchedEffect(Unit) { focus.requestFocus() }
                }
                failure?.let {
                    val gap = when {
                        compact -> 4.dp
                        checking -> 14.dp
                        else -> 10.dp
                    }
                    Text(it, Modifier.fillMaxWidth().padding(top = gap)
                        .semantics { liveRegion = LiveRegionMode.Polite },
                        color = if (dark) Color(0xffff453a) else Color(0xffd70015),
                        fontSize = 13.sp, lineHeight = 18.sp, textAlign = if (checking) TextAlign.Center else TextAlign.Start)
                }
                if (checking) {
                    Spacer(Modifier.height(if (compact) 4.dp else 20.dp))
                    ResendButton(deadline, !sending && !verifying) { send() }
                    EmailTextAction("Use a different email") { changeEmail() }
                }
            }
            if (!checking) {
                Spacer(Modifier.height(12.dp))
                Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                    OnboardingButton("Continue", enabled = valid) { send() }
                }
            }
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
    EmailTextAction(
        if (seconds > 0) "Resend in 0:" + seconds.toString().padStart(2, '0') else "Resend code",
        enabled = enabled && seconds == 0, onClick = send,
    )
}

@Composable
private fun EmailTextAction(title: String, enabled: Boolean = true, onClick: () -> Unit) {
    val ink = MaterialTheme.colorScheme.onBackground
    Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
        TextButton(
            onClick = onClick, enabled = enabled,
            colors = ButtonDefaults.textButtonColors(contentColor = ink, disabledContentColor = ink.copy(alpha = .4f)),
        ) {
            Text(title, fontSize = 17.sp, lineHeight = 22.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
        }
    }
}

@Composable
internal fun OnboardingInput(
    value: String, onValueChange: (String) -> Unit, label: String, keyboardOptions: KeyboardOptions,
    keyboardActions: KeyboardActions, modifier: Modifier = Modifier, hint: String = label, enabled: Boolean = true,
) {
    val colors = MaterialTheme.colorScheme
    val fill = if (colors.background.luminance() < .5f) colors.surfaceVariant else colors.surface
    BasicTextField(
        value, onValueChange,
        modifier.fillMaxWidth().heightIn(min = 52.dp).background(fill, RoundedCornerShape(14.dp))
            .semantics { contentDescription = label },
        singleLine = true, enabled = enabled, keyboardOptions = keyboardOptions, keyboardActions = keyboardActions,
        textStyle = TextStyle(color = colors.onBackground, fontSize = 17.sp, lineHeight = 22.sp),
        cursorBrush = SolidColor(colors.onBackground),
        decorationBox = { input ->
            Box(Modifier.padding(horizontal = 16.dp, vertical = 14.dp), contentAlignment = Alignment.CenterStart) {
                if (value.isEmpty()) Text(hint, color = colors.onSurfaceVariant.copy(alpha = .7f),
                    fontSize = 17.sp, lineHeight = 22.sp)
                input()
            }
        },
    )
}

// The sheet owns another Android window. A post from the factory can race its first
// window focus and silently drop the IME request. Wait for both focus and expansion,
// and request once so dismissing the keyboard by hand always sticks.
private class EmailCodeInput(context: Context) : EditText(context) {
    private var requested = false
    var expanded = false
        set(value) {
            field = value
            showWhenReady()
        }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        showWhenReady()
    }

    override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
        super.onWindowFocusChanged(hasWindowFocus)
        if (hasWindowFocus) showWhenReady()
    }

    private fun showWhenReady() {
        if (requested || !expanded) return
        post {
            if (!requested && expanded && isAttachedToWindow && hasWindowFocus() && requestFocus()) {
                requested = true
                SoftwareKeyboardControllerCompat(this).show()
            }
        }
    }
}

@Composable
private fun EmailCodeBoxes(
    code: String, verifying: Boolean, failures: Int, expanded: Boolean, update: (String) -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val shake = remember { Animatable(0f) }
    var focused by remember { mutableStateOf(false) }
    val view = LocalView.current
    LaunchedEffect(failures) {
        if (failures > 0 && android.os.Build.VERSION.SDK_INT >= 30) {
            view.performHapticFeedback(android.view.HapticFeedbackConstants.REJECT)
        }
        if (failures > 0) shake.animateTo(0f, keyframes {
            durationMillis = 400
            -8f at 65
            8f at 130
            -6f at 200
            6f at 265
            -3f at 330
        })
    }
    val scale = LocalDensity.current.fontScale.coerceAtLeast(1f)
    val count = if (scale >= 1.5f) 3 else 6
    val latestCode by rememberUpdatedState(code)
    val onEdit by rememberUpdatedState(update)
    val locked by rememberUpdatedState(verifying)
    val shape = RoundedCornerShape(12.dp)
    val fill = if (colors.background.luminance() < .5f) colors.surfaceVariant else colors.surface
    Box(Modifier.fillMaxWidth().testTag("onboarding.email.code")
        .graphicsLayer { translationX = shake.value.dp.toPx() }, contentAlignment = Alignment.Center) {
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
                            Modifier.weight(1f).height((56 * scale).dp).background(fill, shape)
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
                EmailCodeInput(context).apply {
                    isSaveEnabled = false
                    isFocusableInTouchMode = true
                    setSingleLine()
                    inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS or
                        InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS
                    imeOptions = EditorInfo.IME_ACTION_NONE or EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING or
                        EditorInfo.IME_FLAG_NO_EXTRACT_UI
                    setAutofillHints("smsOTPCode", "emailOTPCode")
                    contentDescription = context.getString(R.string.ios_design_codeboxes_label)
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
                }
            },
            update = { field ->
                field.expanded = expanded
                if (field.text.toString() != code) field.setText(code)
                field.setSelection(code.length)
            },
        )
        if (verifying) CmuxSpinner(Modifier.size(24.dp), strokeWidth = 2.dp, role = "button")
    }
}
