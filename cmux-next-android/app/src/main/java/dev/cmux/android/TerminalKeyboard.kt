package dev.cmux.android

import android.content.Context
import android.graphics.Rect
import android.text.InputType
import android.view.KeyEvent
import android.view.View
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import java.util.Base64

internal const val terminalShift = 1
internal const val terminalControl = 2
internal const val terminalOption = 4
internal const val terminalCommand = 8

/** The physical codes here belong to the bundled Ghostty VT ABI, not Android KeyEvent. */
private val terminalSpecialCodes = mapOf(
    "backspace" to 53, "enter" to 58, "tab" to 64, "delete" to 68, "end" to 69,
    "home" to 71, "insert" to 72, "pagedown" to 73, "pageup" to 74, "down" to 75,
    "left" to 76, "right" to 77, "up" to 78, "esc" to 120,
)

/** Key under a shifted character on the US layout used for custom shortcuts. */
private val terminalUnshifted = "!@#$%^&*()_+{}|:\"~<>?".zip("1234567890-=[]\\;'`,./").toMap()
internal fun terminalUnshiftedKey(char: Char): Char = terminalUnshifted[char] ?: char.lowercaseChar()

private fun terminalPhysical(text: String): Int = when (val char = text.singleOrNull()?.let(::terminalUnshiftedKey) ?: '\u0000') {
    in 'a'..'z' -> 20 + (char - 'a')
    in '0'..'9' -> 6 + (char - '0')
    '\u0060' -> 1
    '\\' -> 2
    '[' -> 3
    ']' -> 4
    ',' -> 5
    '=' -> 16
    '-' -> 46
    '.' -> 47
    '\'' -> 48
    ';' -> 49
    '/' -> 50
    ' ' -> 63
    else -> 0
}

private fun terminalPayload(bytes: ByteArray) = Base64.getEncoder().encodeToString(bytes)

/**
 * A physical press or an already committed text run. Every input goes through the
 * same ordered WebView queue, including plain text immediately before Return.
 */
internal data class TerminalStroke(val key: String = "", val text: String = "", val mods: Int = 0) {
    private val functionNumber get() = key.removePrefix("f").toIntOrNull()?.takeIf { key.startsWith('f') && it in 1..24 }
    val code: Int
        get() = terminalSpecialCodes[key] ?: functionNumber?.plus(120) ?: terminalPhysical(text)

    fun using(flags: Int): TerminalStroke {
        val combined = mods or flags
        if (combined == terminalCommand && key in listOf("backspace", "left", "right")) {
            val lineEdit = when (key) {
                "backspace" -> "u"
                "left" -> "a"
                else -> "e"
            }
            return TerminalStroke(text = lineEdit,
                mods = (combined or terminalControl) and terminalCommand.inv())
        }
        if (text.length > 1) return this
        return copy(
            mods = combined and terminalCommand.inv(),
            text = if (combined and terminalShift != 0) text.uppercase() else text,
        )
    }

    /** Only for detached input sinks or keys the bundled Ghostty ABI does not encode. */
    fun fallback(): ByteArray {
        val escape = "\u001b"
        val seq = when (key) {
            "enter" -> "\r"
            "esc" -> escape
            "tab" -> if (mods and terminalShift != 0) "$escape[Z" else "\t"
            "backspace" -> "\u007f"
            "up" -> "$escape[A"
            "down" -> "$escape[B"
            "left" -> "$escape[D"
            "right" -> "$escape[C"
            "home" -> "$escape[H"
            "end" -> "$escape[F"
            "insert" -> "$escape[2~"
            "delete" -> "$escape[3~"
            "pageup" -> "$escape[5~"
            "pagedown" -> "$escape[6~"
            "" -> {
                val c = text.singleOrNull()?.uppercaseChar()
                when {
                    c == null || mods and terminalControl == 0 -> text
                    c in '@'..'_' || c == ' ' -> (c.code and 31).toChar().toString()
                    c == '?' -> "\u007f"
                    else -> text
                }
            }
            else -> {
                val n = functionNumber ?: return byteArrayOf()
                when (n) {
                    in 1..4 -> escape + "O" + ('P' + (n - 1))
                    in 5..12 -> escape + "[" + listOf(15, 17, 18, 19, 20, 21, 23, 24)[n - 5] + "~"
                    in 13..16 -> escape + "[1;2" + ('P' + (n - 13))
                    else -> escape + "[" + listOf(15, 17, 18, 19, 20, 21, 23, 24)[n - 17] + ";2~"
                }
            }
        }
        return ((if (mods and terminalOption != 0) escape else "") + seq).encodeToByteArray()
    }

    fun asScript(): String {
        val plain = key.isEmpty() && (mods == 0 || text.length > 1)
        if (plain) return "input(decode('" + terminalPayload(text.encodeToByteArray()) + "'))"
        val unshifted = text.singleOrNull()?.let(::terminalUnshiftedKey)?.code ?: 0
        val typed = terminalPayload(text.encodeToByteArray())
        val otherwise = terminalPayload(fallback())
        return "terminalPress($code,$mods,$unshifted,'$typed','$otherwise')"
    }
}

internal fun terminalPasteScript(text: String): String =
    "terminalPaste('" + terminalPayload(text.encodeToByteArray()) + "')"

/**
 * The pinned WebAssembly build exposes setopt rather than set_from_terminal.
 * DEC private modes use the third argument 0. The encoder reads borrowed text
 * until encode returns, then the temporary allocation can be released.
 */
internal val terminalKeyboardJS = """
function terminalPress(code,mods,cp,text,fallback) {
  let encoded;
  let slot=0, output=0, event=0, encoder=0;
  try {
    if(!g || !t || !code)throw Error();
    slot=g.ghostty_wasm_alloc_opaque();
    output=g.ghostty_wasm_alloc_u8_array(272);
    if(!slot || !output)throw Error();
    const read=()=>new DataView(g.memory.buffer).getUint32(slot,true);
    const write=value=>new DataView(g.memory.buffer).setUint32(slot,value,true);
    if(g.ghostty_key_encoder_new(0,slot)!==0)throw Error();
    encoder=read();
    if(g.ghostty_key_event_new(0,slot)!==0)throw Error();
    event=read();
    write(g.ghostty_terminal_get_mode(t,1,0));
    g.ghostty_key_encoder_setopt(encoder,0,slot);
    write(1);
    g.ghostty_key_encoder_setopt(encoder,3,slot);
    g.ghostty_key_event_set_action(event,1);
    g.ghostty_key_event_set_key(event,code);
    g.ghostty_key_event_set_mods(event,mods);
    g.ghostty_key_event_set_unshifted_codepoint(event,cp);
    const bytes=decode(text);
    if(bytes.length>16)throw Error();
    new Uint8Array(g.memory.buffer,output+256,bytes.length).set(bytes);
    g.ghostty_key_event_set_utf8(event,output+256,bytes.length);
    if(g.ghostty_key_encoder_encode(encoder,event,output,256,slot)!==0 || read()>256 || !read())throw Error();
    encoded=new Uint8Array(g.memory.buffer,output,read()).slice();
  } catch(e) {
    encoded=decode(fallback);
  } finally {
    if(event)g.ghostty_key_event_free(event);
    if(encoder)g.ghostty_key_encoder_free(encoder);
    if(output)g.ghostty_wasm_free_u8_array(output,272);
    if(slot)g.ghostty_wasm_free_opaque(slot);
  }
  input(encoded);
}
function terminalPaste(text) {
  const bytes=decode(text);
  if(!g || !t || !g.ghostty_terminal_get_mode(t,2004,0)) {
    input(bytes);
    return;
  }
  const value=new Uint8Array(bytes.length+12);
  value.set([27,91,50,48,48,126]);
  value.set(bytes,6);
  value.set([27,91,50,48,49,126],bytes.length+6);
  input(value);
}
""".trimIndent()

internal fun terminalTyped(text: String) = when (text) {
    "\r", "\n", "\r\n" -> TerminalStroke("enter")
    "\t" -> TerminalStroke("tab")
    else -> TerminalStroke(text = text.replace("\r\n", "\r").replace('\n', '\r'))
}

private fun terminalHardwareKey(key: Int): String? = when (key) {
    KeyEvent.KEYCODE_DPAD_UP -> "up"
    KeyEvent.KEYCODE_DPAD_DOWN -> "down"
    KeyEvent.KEYCODE_DPAD_LEFT -> "left"
    KeyEvent.KEYCODE_DPAD_RIGHT -> "right"
    KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER -> "enter"
    KeyEvent.KEYCODE_ESCAPE -> "esc"
    KeyEvent.KEYCODE_TAB -> "tab"
    KeyEvent.KEYCODE_DEL -> "backspace"
    KeyEvent.KEYCODE_FORWARD_DEL -> "delete"
    KeyEvent.KEYCODE_INSERT -> "insert"
    KeyEvent.KEYCODE_MOVE_HOME -> "home"
    KeyEvent.KEYCODE_MOVE_END -> "end"
    KeyEvent.KEYCODE_PAGE_UP -> "pageup"
    KeyEvent.KEYCODE_PAGE_DOWN -> "pagedown"
    in KeyEvent.KEYCODE_F1..KeyEvent.KEYCODE_F12 -> "f" + (key - KeyEvent.KEYCODE_F1 + 1)
    else -> null
}

/** Only the active IME connection may complete a composition. No editable history is retained. */
internal class TerminalComposition(private val submit: (TerminalStroke) -> Unit) {
    var marked = ""
        private set
    fun mark(value: String) { marked = value }
    fun commit(value: String) {
        marked = ""
        if (value.isNotEmpty()) submit(terminalTyped(value))
    }
    fun finish() = commit(marked)
    fun erase(before: Int, after: Int) {
        if (marked.isNotEmpty()) {
            val count = before.coerceIn(0, marked.codePointCount(0, marked.length))
            marked = marked.substring(0, marked.offsetByCodePoints(marked.length, -count))
            return
        }
        repeat(before.coerceIn(0, 256)) { submit(TerminalStroke("backspace")) }
        repeat(after.coerceIn(0, 256)) { submit(TerminalStroke("delete")) }
    }
}

internal class TerminalInputView(context: Context) : View(context) {
    var stroke: (TerminalStroke) -> Unit = {}
    var paste: () -> Unit = {}
    var mark: (String) -> Unit = {}
    var lost: () -> Unit = {}
    private var generation = 0

    init {
        isFocusableInTouchMode = true
        isSaveEnabled = false
        importantForAutofill = IMPORTANT_FOR_AUTOFILL_NO
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
    }

    fun show() {
        if (isEnabled && requestFocus()) {
            post {
                if (isEnabled && hasFocus()) context.getSystemService(InputMethodManager::class.java)
                    ?.showSoftInput(this, InputMethodManager.SHOW_IMPLICIT)
            }
        }
    }

    fun hide() {
        if (!hasFocus()) return
        context.getSystemService(InputMethodManager::class.java)?.hideSoftInputFromWindow(windowToken, 0)
        clearFocus()
    }

    override fun onFocusChanged(gainFocus: Boolean, direction: Int, previous: Rect?) {
        super.onFocusChanged(gainFocus, direction, previous)
        if (!gainFocus) {
            generation++
            mark("")
            lost()
        }
    }

    override fun onCheckIsTextEditor() = true

    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection {
        outAttrs.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS or
            InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD
        outAttrs.imeOptions = EditorInfo.IME_ACTION_NONE or EditorInfo.IME_FLAG_NO_EXTRACT_UI or
            EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING or EditorInfo.IME_FLAG_NO_FULLSCREEN
        outAttrs.initialSelStart = 0
        outAttrs.initialSelEnd = 0
        val id = ++generation
        return object : BaseInputConnection(this, true) {
            val composition = TerminalComposition { stroke(it) }

            private fun update(change: () -> Unit): Boolean {
                if (generation != id || !hasFocus() || !isEnabled) return false
                change()
                mark(composition.marked)
                return true
            }

            override fun setComposingText(text: CharSequence?, newCursorPosition: Int) =
                update { composition.mark(text?.toString().orEmpty()) }

            override fun finishComposingText() = update { composition.finish() }

            override fun commitText(text: CharSequence?, newCursorPosition: Int) =
                update { composition.commit(text?.toString().orEmpty()) }

            override fun deleteSurroundingText(beforeLength: Int, afterLength: Int) =
                update { composition.erase(beforeLength, afterLength) }

            override fun deleteSurroundingTextInCodePoints(beforeLength: Int, afterLength: Int) =
                update { composition.erase(beforeLength, afterLength) }

            override fun performEditorAction(actionCode: Int) = update {
                composition.finish()
                stroke(TerminalStroke("enter"))
            }

            override fun sendKeyEvent(event: KeyEvent) = update {
                if (event.action == KeyEvent.ACTION_DOWN && event.keyCode == KeyEvent.KEYCODE_DEL &&
                    composition.marked.isNotEmpty()) {
                    composition.erase(1, 0)
                } else {
                    if (event.action == KeyEvent.ACTION_DOWN) composition.finish()
                    this@TerminalInputView.dispatchKeyEvent(event)
                }
            }

            override fun performContextMenuAction(id: Int): Boolean = when (id) {
                android.R.id.paste, android.R.id.pasteAsPlainText -> update { paste() }
                else -> false
            }
        }
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        if (!isEnabled) return false
        if (keyCode == KeyEvent.KEYCODE_PASTE || keyCode == KeyEvent.KEYCODE_INSERT && event.isShiftPressed ||
            keyCode == KeyEvent.KEYCODE_V && (event.isMetaPressed || event.isShiftPressed && event.isCtrlPressed)) {
            if (event.repeatCount == 0) paste()
            return true
        }
        var mods = 0
        if (event.isCtrlPressed) mods = mods or terminalControl
        if (event.isAltPressed) mods = mods or terminalOption
        if (event.isMetaPressed) mods = mods or terminalCommand
        if (event.isShiftPressed) mods = mods or terminalShift
        val special = terminalHardwareKey(keyCode)
        if (special != null) {
            val exactCommandLineEdit = event.isMetaPressed && !event.isShiftPressed &&
                !event.isCtrlPressed && !event.isAltPressed &&
                keyCode in setOf(KeyEvent.KEYCODE_DEL, KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_DPAD_RIGHT)
            if (event.isMetaPressed && !exactCommandLineEdit) return super.onKeyDown(keyCode, event)
            stroke(TerminalStroke(special, mods = mods))
            return true
        }
        if (event.isMetaPressed || KeyEvent.isModifierKey(keyCode)) return super.onKeyDown(keyCode, event)
        val scalar = event.getUnicodeChar(event.metaState and
            (KeyEvent.META_SHIFT_MASK or KeyEvent.META_CAPS_LOCK_ON or KeyEvent.META_NUM_LOCK_ON))
        if (scalar <= 0 || !Character.isValidCodePoint(scalar)) return super.onKeyDown(keyCode, event)
        stroke(TerminalStroke(text = String(Character.toChars(scalar)), mods = mods))
        return true
    }
}
