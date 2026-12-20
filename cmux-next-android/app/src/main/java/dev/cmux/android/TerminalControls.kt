package dev.cmux.android

import android.content.SharedPreferences
import android.os.SystemClock
import android.view.HapticFeedbackConstants
import android.view.SoundEffectConstants
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.roundToLong
import kotlinx.coroutines.delay
import org.json.JSONArray
import org.json.JSONObject

/** Transient modifiers belong to one tab. Neither drafts nor marked text are saved. */
internal data class TerminalSticky(val taps: Map<Int, Long> = emptyMap()) {
    fun tap(modifier: Int, now: Long): TerminalSticky {
        val stamp = taps[modifier]
        return when {
            stamp == null -> TerminalSticky(taps + (modifier to now))
            stamp >= 0 && now - stamp in 0L..400L -> TerminalSticky(taps + (modifier to -1L))
            else -> TerminalSticky(taps - modifier)
        }
    }

    val flags get() = taps.keys.fold(0) { sum, key -> sum or key }
    fun consumed() = TerminalSticky(taps.filterValues { it < 0 })
}

internal fun terminalDirection(dx: Float, dy: Float): String? = when {
    hypot(dx, dy) < 8f -> null
    abs(dx) >= abs(dy) -> if (dx < 0) "left" else "right"
    dy < 0 -> "up"
    else -> "down"
}

internal fun terminalRepeatDelay(distance: Float) =
    (1000.0 / (10.0 + 8.0 * ((distance - 24f) / 24f).coerceIn(0f, 1f))).roundToLong()

private val terminalModifiers = mapOf(
    "control" to terminalControl, "option" to terminalOption, "command" to terminalCommand, "shift" to terminalShift,
)

private val terminalLabels = mapOf(
    "control" to "⌃", "option" to "⌥", "command" to "⌘", "shift" to "⇧",
    "tab" to "Tab", "esc" to "Esc", "up" to "↑", "down" to "↓", "left" to "←", "right" to "→",
    "pageup" to "PgUp", "pagedown" to "PgDn", "ctrl-l" to "Clear",
)

/** Stable preference names are shared by the editor and the key row. */
internal val terminalExtraKeyNames: Map<String, String> = buildMap {
    put("enter", "Return")
    put("home", "Home")
    put("end", "End")
    put("pageup", "Page Up")
    put("pagedown", "Page Down")
    for (letter in 'a'..'z') put("ctrl-$letter", "Control " + letter.uppercaseChar())
    for (number in 1..12) put("f$number", "F$number")
    for (symbol in "~$/@|-_\\*&`#%=:;!?<>") put("symbol-${symbol.code}", symbol.toString())
    put("launcher-claude", "Claude")
    put("launcher-codex", "Codex")
    put("launcher-ollama", "Ollama")
    put("zoom-out", "Zoom Out")
    put("zoom-in", "Zoom In")
    put("hide-toolbar", "Hide Toolbar")
}

private fun terminalLabel(id: String): String = terminalLabels[id] ?: when {
    id.startsWith("ctrl-") -> "^" + id.last().uppercaseChar()
    else -> terminalExtraKeyNames[id].orEmpty()
}

private fun terminalIcon(id: String): ImageVector? = when (id) {
    "paste" -> Icons.Default.ContentPaste
    "enter" -> Icons.Default.KeyboardReturn
    "zoom-out" -> Icons.Default.ZoomOut
    "zoom-in" -> Icons.Default.ZoomIn
    "hide-toolbar" -> Icons.Default.KeyboardArrowDown
    else -> null
}

// Prepare a command for review in the terminal. The user chooses flags and presses Return.
internal val terminalLaunchers = mapOf(
    "launcher-claude" to "claude ",
    "launcher-codex" to "codex ",
    "launcher-ollama" to "ollama run ",
)

/** The same shortcut spelling as the iOS custom key editor. Validate the entire sequence first. */
internal fun terminalShortcut(value: String): List<TerminalStroke>? {
    val names = value.trim().split(Regex("\\s+"))
    if (names.size > 16 || names.first().isBlank()) return null
    return names.map { shortcut ->
        val literalPlus = shortcut.endsWith("++")
        val parts = if (literalPlus) shortcut.dropLast(2).split('+') + "+" else shortcut.split('+')
        var flags = 0
        for (part in parts.dropLast(1)) {
            val bit = when (part.lowercase()) {
                "ctrl", "control", "⌃", "^" -> terminalControl
                "option", "opt", "alt", "meta", "⌥" -> terminalOption
                "shift", "⇧" -> terminalShift
                "command", "cmd", "⌘" -> terminalCommand
                else -> return null
            }
            flags = flags or bit
        }
        val name = parts.last()
        val stroke = when (val key = name.lowercase()) {
            "space" -> TerminalStroke(text = " ")
            "escape" -> TerminalStroke("esc")
            "return" -> TerminalStroke("enter")
            "del" -> TerminalStroke("delete")
            "ins" -> TerminalStroke("insert")
            "pgdn" -> TerminalStroke("pagedown")
            "pgup" -> TerminalStroke("pageup")
            "bs" -> TerminalStroke("backspace")
            else -> if (name.length == 1 && name.first() in '!'..'~') {
                val base = terminalUnshiftedKey(name.first())
                if (base != name.first()) flags = flags or terminalShift
                // Control chords carry the unshifted key even when Shift is held.
                TerminalStroke(text = if (flags and terminalControl != 0) base.toString() else key)
            } else TerminalStroke(key).takeIf { it.code > 0 } ?: return null
        }
        if (flags and terminalControl != 0 && stroke.text.isNotEmpty()) stroke.copy(mods = flags)
        else stroke.using(flags)
    }
}

private data class TerminalCustomKey(
    val title: String,
    val value: String,
    val keys: Boolean,
    val submit: Boolean,
) {
    fun valid() = title.isNotBlank() && when {
        keys -> terminalShortcut(value) != null
        else -> (value.isNotEmpty() || submit) && value.none { it == '\u001b' || it == '\u0000' }
    }

    fun encode() = JSONObject().put("title", title).put("value", value).put("keys", keys).put("submit", submit)

    companion object {
        fun read(prefs: SharedPreferences): List<TerminalCustomKey> = runCatching {
            val array = JSONArray(prefs.getString("terminalCustomKeys", "[]") ?: "[]")
            List(array.length().coerceAtMost(64)) {
                val key = array.getJSONObject(it)
                TerminalCustomKey(key.getString("title"), key.getString("value"), key.getBoolean("keys"), key.getBoolean("submit"))
            }.filter { it.valid() }
        }.getOrDefault(emptyList())
    }
}

@Composable
internal fun TerminalKeys(
    onBytes: (ByteArray) -> Unit,
    onFind: () -> Unit,
    onSelect: () -> Unit,
    onChat: (() -> Unit)?,
    onFiles: () -> Unit,
    onSizing: () -> Unit,
    showCustomize: Boolean,
    enabled: Boolean,
    keyboardRequest: Int = 0,
    onStroke: ((TerminalStroke) -> Unit)? = null,
    onPaste: ((String) -> Unit)? = null,
    onComposer: (() -> Unit)? = null,
    pasteRequest: Int = 0,
    onFocusComposer: (() -> Unit)? = null,
    onHideToolbar: (() -> Unit)? = null,
    onZoom: ((Int) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val palette = LocalTerminalPalette.current
    val prefs = LocalPrefs.current
    val context = LocalContext.current
    val view = LocalView.current
    val clipboard = LocalClipboardManager.current
    val ime = LocalSoftwareKeyboardController.current
    val keyboard = remember(context) { TerminalInputView(context) }
    var editing by remember(showCustomize) { mutableStateOf(showCustomize) }
    var preedit by remember { mutableStateOf("") }
    var sticky by remember { mutableStateOf(TerminalSticky()) }
    var resumeComposer by remember { mutableStateOf(false) }
    var revision by remember(prefs) { mutableIntStateOf(0) }
    var pastePrompt by remember { mutableStateOf<String?>(null) }
    var message by remember { mutableStateOf<String?>(null) }
    val toolbar = remember(prefs, revision) { settingsKeys(prefs.getString("keyBar", null)) }
    val custom = remember(prefs, revision) { TerminalCustomKey.read(prefs) }
    val clickSound = prefs.getBoolean("keyClicks", true)
    val keyboardVisible = WindowInsets.ime.getBottom(LocalDensity.current) > 0
    val scroll = rememberScrollState()
    // A hidden toolbar may be mounted again with the previous request counters.
    // Only a new action may read or send the clipboard, or summon the keyboard.
    val initialKeyboardRequest = remember { keyboardRequest }
    val initialPasteRequest = remember { pasteRequest }

    DisposableEffect(prefs) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, _ -> revision++ }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    LaunchedEffect(keyboardRequest) {
        if (keyboardRequest > initialKeyboardRequest && enabled) keyboard.show()
    }
    LaunchedEffect(enabled, keyboardVisible) {
        if (!keyboardVisible || !enabled) {
            resumeComposer = false
            sticky = TerminalSticky()
        }
        if (!enabled) {
            keyboard.hide()
            pastePrompt = null
        }
    }

    // While editing a draft, only the next Control or Option chord is terminal
    // input. A locked chord keeps the terminal target until it is unlocked.
    LaunchedEffect(sticky.flags, resumeComposer) {
        if (resumeComposer && sticky.flags and (terminalControl or terminalOption) == 0) {
            resumeComposer = false
            if (keyboardVisible && enabled && keyboard.hasFocus()) onFocusComposer?.invoke()
        }
    }

    fun emit(stroke: TerminalStroke) {
        if (!enabled) return
        if (onStroke != null) onStroke(stroke) else onBytes(stroke.fallback())
    }
    fun send(stroke: TerminalStroke) {
        if (!enabled) return
        val applied = stroke.using(sticky.flags)
        sticky = sticky.consumed()
        emit(applied)
    }
    fun paste(content: String) {
        if (!enabled) return
        sticky = TerminalSticky()
        if (onPaste != null) onPaste(content) else onBytes(content.encodeToByteArray())
    }
    fun readClipboard() {
        if (!enabled) return
        val text = clipboard.getText()?.text.orEmpty()
        when {
            text.isEmpty() -> message = "The clipboard doesn’t contain text."
            text.encodeToByteArray().size > 128 * 1024 -> message = "Paste up to 128 KB at a time."
            text.any { it.isISOControl() && it != '\t' } -> pastePrompt = text
            else -> paste(text)
        }
    }
    fun arrow(direction: String) {
        if (!enabled) return
        view.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
        send(TerminalStroke(direction))
    }
    fun toggleKeyboard() {
        when {
            // Keep the current target and its draft while the keyboard is down.
            keyboardVisible -> ime?.hide()
            keyboard.hasFocus() -> keyboard.show()
            view.rootView.findFocus()?.onCheckIsTextEditor() == true -> ime?.show()
            onFocusComposer != null -> onFocusComposer()
            else -> keyboard.show()
        }
    }
    fun action(id: String) {
        if (clickSound) view.playSoundEffect(SoundEffectConstants.CLICK)
        view.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
        if (id in terminalLaunchers || id in listOf("select", "paste", "zoom-in", "zoom-out", "hide-toolbar")) {
            sticky = TerminalSticky()
        }
        val modifier = terminalModifiers[id]
        when {
            modifier != null -> {
                sticky = sticky.tap(modifier, SystemClock.elapsedRealtime())
                if (sticky.flags and (terminalControl or terminalOption) != 0 && !keyboard.hasFocus() && keyboardVisible) {
                    resumeComposer = onFocusComposer != null && view.rootView.findFocus()?.onCheckIsTextEditor() == true
                    keyboard.show()
                }
            }
            id == "select" -> if (onComposer != null) onComposer() else onSelect()
            id == "paste" -> readClipboard()
            id == "hide-toolbar" -> {
                ime?.hide()
                onHideToolbar?.invoke()
            }
            id == "zoom-out" -> onZoom?.invoke(-1)
            id == "zoom-in" -> onZoom?.invoke(1)
            id.startsWith("ctrl-") -> send(TerminalStroke(text = id.last().toString(), mods = terminalControl))
            id.startsWith("symbol-") -> send(terminalTyped(terminalExtraKeyNames.getValue(id)))
            id in terminalLaunchers -> send(terminalTyped(terminalLaunchers.getValue(id)))
            else -> send(TerminalStroke(id))
        }
    }

    LaunchedEffect(pasteRequest) { if (pasteRequest > initialPasteRequest) readClipboard() }
    if (preedit.isNotEmpty()) Text(
        preedit, color = palette.foreground, fontFamily = FontFamily.Monospace,
        modifier = Modifier.padding(horizontal = 12.dp), maxLines = 1, overflow = TextOverflow.Ellipsis,
    )
    Box(modifier.fillMaxWidth()) {
        AndroidView(
            factory = { keyboard },
            modifier = Modifier.size(1.dp),
            update = { target ->
                target.isEnabled = enabled
                target.stroke = ::send
                target.mark = { preedit = it }
                target.paste = ::readClipboard
                target.lost = { resumeComposer = false; sticky = TerminalSticky() }
            },
        )
        Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp).testTag("terminal-keybar"),
            verticalAlignment = Alignment.CenterVertically) {
            TerminalCap(
                stringResource(R.string.ios_voice_chieflive_button_keyboard), enabled, icon = if (keyboardVisible) Icons.Default.KeyboardHide else Icons.Default.Keyboard,
                width = 40,
                action = ::toggleKeyboard,
            )
            if ("joystick" in toolbar) {
                Spacer(Modifier.width(6.dp))
                TerminalJoystick(enabled, ::arrow)
            }
            if ("select" in toolbar) {
                Spacer(Modifier.width(6.dp))
                TerminalCap(if (onComposer == null) "Select text" else "Text field", true, icon = Icons.Default.TextFields) {
                    action("select")
                }
            }
            Box(Modifier.weight(1f).testTag("terminal-key-scroll").drawWithContent {
                drawContent()
                val fade = 24.dp.toPx().coerceAtMost(size.width / 2f)
                val start = fade.coerceAtMost(scroll.value.toFloat())
                val end = fade.coerceAtMost((scroll.maxValue - scroll.value).toFloat())
                if (start > 0f) drawRect(Brush.horizontalGradient(listOf(palette.background, Color.Transparent), 0f, start),
                    size = Size(start, size.height))
                if (end > 0f) drawRect(Brush.horizontalGradient(listOf(Color.Transparent, palette.background),
                    size.width - end, size.width), topLeft = Offset(size.width - end, 0f), size = Size(end, size.height))
            }) {
                Row(Modifier.horizontalScroll(scroll).padding(horizontal = 4.dp),
                    horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    for (id in toolbar) {
                        if (id == "joystick" || id == "select") continue
                        val mod = terminalModifiers[id]
                        val stamp = mod?.let { sticky.taps[it] }
                        TerminalCap(terminalExtraKeyNames[id] ?: id.replaceFirstChar { it.uppercaseChar() }, enabled,
                            label = terminalLabel(id),
                            icon = terminalIcon(id),
                            selected = stamp != null, locked = stamp == -1L,
                            repeat = id in listOf("up", "down", "left", "right"),
                        ) { action(id) }
                    }
                    for (customKey in custom) {
                        TerminalCap(customKey.title, enabled, label = customKey.title) {
                            sticky = TerminalSticky()
                            if (customKey.keys) terminalShortcut(customKey.value)?.forEach(::emit)
                            else {
                                if (customKey.value.isNotEmpty()) send(terminalTyped(customKey.value))
                                if (customKey.submit) send(TerminalStroke("enter"))
                            }
                        }
                    }
                    TerminalCap("Select text", true, icon = Icons.Default.SelectAll, action = onSelect)
                    TerminalCap("Find", true, icon = Icons.Default.Search, action = onFind)
                    if (onChat != null) TerminalCap("Switch Terminal and Chat", true, icon = Icons.Default.Chat, action = onChat)
                    TerminalCap("Files and Links", true, icon = Icons.Default.Folder, action = onFiles)
                    TerminalCap("Terminal Size", true, icon = Icons.Default.AspectRatio, action = onSizing)
                }
            }
            TerminalCap("Customize Keys", true, icon = Icons.Default.Tune) { editing = true }
        }
    }
    if (editing) TerminalKeySheet(revision, custom, { editing = false }, onFind, onSelect, onChat, onFiles, onSizing)
    pastePrompt?.let { text ->
        AlertDialog(
            onDismissRequest = { pastePrompt = null },
            title = { Text("Paste into terminal?") },
            text = { Text("This text contains control characters or line breaks that may execute commands.") },
            confirmButton = { TextButton({ pastePrompt = null; paste(text) }) { Text("Paste") } },
            dismissButton = { TextButton({ pastePrompt = null }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
        )
    }
    message?.let { warning ->
        AlertDialog(onDismissRequest = { message = null }, text = { Text(warning) },
            confirmButton = { TextButton({ message = null }) { Text("OK") } })
    }
}

@Composable
private fun TerminalCap(
    description: String,
    enabled: Boolean,
    label: String = "",
    icon: ImageVector? = null,
    width: Int = 32,
    selected: Boolean = false,
    locked: Boolean = false,
    repeat: Boolean = false,
    action: () -> Unit,
) {
    val palette = LocalTerminalPalette.current
    val interaction = remember { MutableInteractionSource() }
    val pressed by interaction.collectIsPressedAsState()
    var repeated by remember { mutableStateOf(false) }
    val currentAction by rememberUpdatedState(action)
    LaunchedEffect(pressed, repeat, enabled) {
        if (!pressed || !repeat || !enabled) return@LaunchedEffect
        repeated = false
        delay(400)
        while (true) {
            repeated = true
            currentAction()
            delay(100)
        }
    }
    val shape = RoundedCornerShape(8.dp)
    val ink = if (selected) palette.background else palette.foreground.copy(alpha = if (enabled) 1f else .38f)
    val fill = if (selected) palette.foreground else palette.surface
    Box(
        Modifier.heightIn(min = 28.dp).widthIn(min = width.dp, max = 132.dp)
            .background(if (pressed) palette.muted else fill, shape)
            .border(1.dp, Brush.verticalGradient(listOf(palette.foreground.copy(alpha = .18f),
                palette.foreground.copy(alpha = .045f), palette.foreground.copy(alpha = .09f))), shape)
            .clickable(interactionSource = interaction, indication = null, enabled = enabled, role = Role.Button) {
                if (!repeated) action()
                repeated = false
            }
            .clearAndSetSemantics {
                contentDescription = description
                role = Role.Button
                if (!enabled) disabled()
                this.selected = selected
                if (locked) stateDescription = "Locked" else if (selected) stateDescription = "On"
                onClick { if (enabled) action(); enabled }
            }
            .padding(horizontal = if (icon == null && label.length > 1) 6.dp else 4.dp),
        contentAlignment = Alignment.Center,
    ) {
        if (icon != null) Icon(icon, null, Modifier.size(18.dp), tint = ink)
        else Text(label, color = ink, fontSize = if (label.length > 1) 14.sp else 18.sp,
            fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
        if (locked) Box(Modifier.align(Alignment.BottomCenter).padding(bottom = 2.dp).size(18.dp, 2.dp)
            .background(ink, CircleShape))
    }
}

/** Tracks just the finger that started the gesture. A release may be the only
 * sample beyond the dead zone, but must never add a key to an existing drag. */
// Debug automation can inspect motion counts without recording terminal contents.
internal val TerminalJoystickProbe = SemanticsPropertyKey<TerminalJoystickDrag>("TerminalJoystickProbe")

internal class TerminalJoystickDrag(private val density: Float) {
    var touches = 0
        private set
    var sentKeys = 0
        private set
    var distanceDp = 0f
        private set

    var offset by mutableStateOf(Offset.Zero)
        private set
    var held by mutableStateOf<String?>(null)
        private set
    private var origin = Offset.Zero
    private var sent = false
    var pointer = -1
        private set

    fun begin(id: Int, x: Float, y: Float) {
        cancel()
        touches++
        distanceDp = 0f
        pointer = id
        origin = Offset(x, y)
    }

    fun sample(id: Int, x: Float, y: Float, release: Boolean = false): String? {
        if (pointer < 0 || id != pointer) return null
        try {
            if (release && sent) return null
            offset = Offset(x, y) - origin
            distanceDp = maxOf(distanceDp, offset.getDistance() / density)
            val direction = terminalDirection(offset.x / density, offset.y / density)
            if (held == direction) return null
            held = direction
            if (direction != null) {
                sent = true
                sentKeys++
            }
            return direction
        } finally {
            if (release) cancel()
        }
    }

    fun cancel() {
        pointer = -1
        offset = Offset.Zero
        held = null
        sent = false
    }
}

@OptIn(androidx.compose.ui.ExperimentalComposeUiApi::class)
@Composable
private fun TerminalJoystick(enabled: Boolean, send: (String) -> Unit) {
    val density = LocalDensity.current.density
    val drag = remember(enabled, density) { TerminalJoystickDrag(density) }
    val held = drag.held
    // `send` is the current TerminalKeys arrow callback. Invoke it directly
    // from the pointer reducer so a consumed parent event cannot replace the
    // callback with a stale composition snapshot.
    val emit = send
    val palette = LocalTerminalPalette.current
    LaunchedEffect(held, enabled) {
        val direction = held ?: return@LaunchedEffect
        if (!enabled) return@LaunchedEffect
        delay(400)
        while (true) {
            emit(direction)
            delay(terminalRepeatDelay(drag.offset.getDistance() / density))
        }
    }
    Box(
        Modifier.size(28.dp).background(palette.surface, CircleShape)
            .border(1.dp, palette.foreground.copy(alpha = .12f), CircleShape)
            .semantics {
                contentDescription = "Cursor joystick"
                if (BuildConfig.DEBUG) this[TerminalJoystickProbe] = drag
                if (!enabled) disabled()
                customActions = listOf("left", "right", "up", "down").map { direction ->
                    CustomAccessibilityAction("Move $direction") { if (enabled) send(direction); enabled }
                }
            }
            .pointerInput(enabled, drag) {
                if (!enabled) return@pointerInput
                awaitEachGesture {
                    // Own this fixed control before any scroll recognizer can take
                    // a short flick. The thumb may travel outside its visual circle.
                    // A parent pager or WebView may already have observed this
                    // pointer in its own pass. The joystick still owns the
                    // fixed key-bar control, so accept the initiating down and
                    // consume it here instead of waiting for an unconsumed one.
                    val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                    // Only the initiating finger drives this joystick. The reducer
                    // tracks one pointer, so a stable slot avoids narrowing a Long id.
                    val slot = 0
                    drag.begin(slot, down.position.x, down.position.y)
                    down.consume()
                    try {
                        while (true) {
                            val change = awaitPointerEvent(PointerEventPass.Initial).changes.firstOrNull { it.id == down.id } ?: break
                            // Preserve excursions that return inside the dead zone
                            // before Android delivers its next motion event.
                            for (sample in change.historical) {
                                drag.sample(slot, sample.position.x, sample.position.y)?.let(emit)
                            }
                            val position = change.position
                            drag.sample(slot, position.x, position.y, release = !change.pressed)?.let(emit)
                            change.consume()
                            if (!change.pressed) break
                        }
                    } finally {
                        drag.cancel()
                    }
                }
            },
        contentAlignment = Alignment.Center,
    ) {
        Box(Modifier.size(12.dp).graphicsLayer {
            val offset = drag.offset
            val factor = (14.dp.toPx() / offset.getDistance().coerceAtLeast(1f)).coerceAtMost(1f)
            translationX = offset.x * factor
            translationY = offset.y * factor
        }.background(palette.foreground, CircleShape))
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun TerminalKeySheet(
    revision: Int,
    custom: List<TerminalCustomKey>,
    close: () -> Unit,
    find: () -> Unit,
    select: () -> Unit,
    chat: (() -> Unit)?,
    files: () -> Unit,
    sizing: () -> Unit,
) {
    val prefs = LocalPrefs.current
    var edit by remember { mutableStateOf<Int?>(null) }
    fun save(items: List<TerminalCustomKey>) {
        val array = JSONArray()
        items.forEach { array.put(it.encode()) }
        prefs.edit().putString("terminalCustomKeys", array.toString()).apply()
    }
    ModalBottomSheet(onDismissRequest = close, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 16.dp)
            .padding(bottom = 24.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Customize Keys", Modifier.weight(1f), style = MaterialTheme.typography.titleLarge)
                TextButton(onClick = close) { Text("Done") }
            }
            SettingsGroup {
                SettingsItem("Find") { close(); find() }
                SettingsItem("Select text") { close(); select() }
                if (chat != null) SettingsItem("Switch Terminal and Chat") { close(); chat() }
                SettingsItem("Files and Links") { close(); files() }
                SettingsItem("Terminal Size") { close(); sizing() }
            }
            SettingsGroup("Custom keys") {
                custom.forEachIndexed { index, key ->
                    Row(Modifier.fillMaxWidth().padding(start = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text(key.title, Modifier.weight(1f).clickable { edit = index }.padding(vertical = 14.dp), maxLines = 1)
                        IconButton({ save(moveSettingsKey(custom, index, index - 1)) }, enabled = index > 0) {
                            Icon(Icons.Default.KeyboardArrowUp, "Move up")
                        }
                        IconButton({ save(moveSettingsKey(custom, index, index + 1)) }, enabled = index < custom.lastIndex) {
                            Icon(Icons.Default.KeyboardArrowDown, "Move down")
                        }
                        IconButton({ save(custom.filterIndexed { i, _ -> i != index }) }) {
                            Icon(Icons.Default.RemoveCircleOutline, "Remove custom key")
                        }
                    }
                }
                if (custom.size < 64) SettingsItem("New custom key", "+") { edit = custom.size }
            }
            CompositionLocalProvider(LocalSettingsRevision provides revision) { SettingsTerminal("key-bar", go = {}) }
        }
    }
    edit?.let { index ->
        var key by remember(index) { mutableStateOf(custom.getOrNull(index) ?: TerminalCustomKey("", "", false, false)) }
        AlertDialog(
            onDismissRequest = { edit = null },
            title = { Text(if (index < custom.size) "Edit custom key" else "New custom key") },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedTextField(key.title, { key = key.copy(title = it.take(24)) },
                        Modifier.testTag("terminal-custom-title"), singleLine = true, label = { Text("Label") })
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("Send keystrokes", Modifier.weight(1f))
                        Switch(key.keys, { key = key.copy(keys = it) })
                    }
                    OutlinedTextField(key.value, { key = key.copy(value = it.take(1024)) },
                        Modifier.testTag("terminal-custom-value"), maxLines = 4,
                        isError = key.keys && key.value.isNotBlank() && !key.valid(),
                        label = { Text(if (key.keys) "Keystrokes" else "Text") })
                    if (key.keys) Text("Up to 16 keystrokes, for example ctrl+b c or alt+left.")
                    else Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("Press Return after text", Modifier.weight(1f))
                        Switch(key.submit, { key = key.copy(submit = it) })
                    }
                    Text("Saved on this device. Keep passwords and tokens out of shortcuts.", fontSize = 13.sp)
                }
            },
            confirmButton = {
                TextButton(enabled = key.valid(), onClick = {
                    save(custom.toMutableList().apply { if (index in indices) set(index, key) else add(key) })
                    edit = null
                }) { Text("Save") }
            },
            dismissButton = { TextButton({ edit = null }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
        )
    }
}
