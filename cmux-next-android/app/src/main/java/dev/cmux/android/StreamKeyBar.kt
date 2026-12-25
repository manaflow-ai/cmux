package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp

@Composable
internal fun StreamKeyboard(onText: (String) -> Unit, onKey: (String) -> Unit, dismiss: () -> Unit, password: Boolean = false) {
    BackHandler(onBack = dismiss)
    val focus = remember { FocusRequester() }
    var text by remember { mutableStateOf("") }
    Row(Modifier.fillMaxWidth().padding(6.dp), verticalAlignment = Alignment.CenterVertically) {
        IconButton({ onKey("Tab") }) { Icon(Icons.Default.KeyboardTab, "Tab", tint = Color.White) }
        TextField(text, { text = it }, Modifier.weight(1f).focusRequester(focus),
            visualTransformation = if (password) androidx.compose.ui.text.input.PasswordVisualTransformation()
            else androidx.compose.ui.text.input.VisualTransformation.None,
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send,
                keyboardType = if (password) androidx.compose.ui.text.input.KeyboardType.Password
                else androidx.compose.ui.text.input.KeyboardType.Text),
            keyboardActions = KeyboardActions(onSend = {
                if (text.isEmpty()) onKey("Enter") else onText(text)
                text = ""
            }), singleLine = true)
        IconButton({ onKey("Backspace") }) { Icon(Icons.Default.Backspace, "Backspace", tint = Color.White) }
        IconButton(dismiss) { Icon(Icons.Default.KeyboardHide, "Hide keyboard", tint = Color.White) }
    }
    LaunchedEffect(focus) { focus.requestFocus() }
}


@Composable
internal fun StreamKeyBar(onKey: (String) -> Unit, paste: (String) -> Unit) {
    val prefs = LocalPrefs.current
    val clipboard = androidx.compose.ui.platform.LocalClipboardManager.current
    val style = if (BuildConfig.DEBUG) prefs.getString("devswitch.browser.keybar", "groups") else "groups"
    val groups = listOf(
        listOf("Escape" to Icons.Default.KeyboardReturn, "Tab" to Icons.Default.KeyboardTab),
        listOf("ArrowLeft" to Icons.Default.ArrowBack, "ArrowUp" to Icons.Default.ArrowUpward,
            "ArrowDown" to Icons.Default.ArrowDownward, "ArrowRight" to Icons.Default.ArrowForward),
        listOf("SelectAll" to Icons.Default.SelectAll, "Copy" to Icons.Default.ContentCopy,
            "Cut" to Icons.Default.ContentCut, "Paste" to Icons.Default.ContentPaste, "Undo" to Icons.Default.Undo),
    )
    val buttons = when (style) {
        "capsule" -> listOf(groups.flatten())
        "caps" -> groups.flatten().map { listOf(it) }
        else -> groups
    }
    val scroll = rememberScrollState()
    Row(Modifier.browserKeyFade(scroll).horizontalScroll(scroll).padding(horizontal = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        buttons.forEach { row ->
            Row(Modifier.background(Color(0xFF242426), RoundedCornerShape(if (style == "caps") 9.dp else 24.dp))) {
                row.forEach { (name, icon) ->
                    IconButton({
                        if (name == "Paste") clipboard.getText()?.text?.let(paste) else onKey(name)
                    }, Modifier.size(40.dp, 44.dp)) { Icon(icon, name, tint = Color.White, modifier = Modifier.size(18.dp)) }
                }
            }
        }
    }
}
