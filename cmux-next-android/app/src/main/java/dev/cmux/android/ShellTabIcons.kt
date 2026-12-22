package dev.cmux.android

import android.content.SharedPreferences
import android.icu.lang.UCharacter
import android.icu.lang.UProperty
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp

/** Like ChiefTabMark.resolve, a missing, picture, or default C avatar is Home. */
internal fun chiefTabAvatar(avatar: String?, preview: String): String? = when (preview) {
    "unset" -> null
    "letter" -> "L"
    "letters" -> "AZ"
    "emoji" -> "🦊"
    "symbolic" -> "字"
    else -> chiefAvatar(avatar).takeUnless { it == "C" }
}

private fun String.isEmojiMark(): Boolean {
    var index = 0
    while (index < length) {
        val scalar = codePointAt(index)
        index += Character.charCount(scalar)
        if (UCharacter.hasBinaryProperty(scalar, UProperty.EMOJI_PRESENTATION)) return true
        if (UCharacter.hasBinaryProperty(scalar, UProperty.EMOJI) && index < length &&
            (codePointAt(index) == 0xfe0f || codePointAt(index) == 0x20e3 ||
                UCharacter.hasBinaryProperty(codePointAt(index), UProperty.EMOJI_MODIFIER))) return true
    }
    return false
}

@Composable
private fun tabSwitch(name: String, fallback: String): String {
    if (!BuildConfig.DEBUG) return fallback
    val prefs = LocalPrefs.current
    val key = "devswitch.$name"
    fun read() = prefs.getString(key, fallback) ?: fallback
    var value by remember(prefs, key) { mutableStateOf(read()) }
    DisposableEffect(prefs, key) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, changed ->
            if (changed == key || changed == null) value = read()
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        value = read()
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    return value
}

@Composable
internal fun ChiefTabGlyph(selected: Boolean, tint: Color) {
    val preview = tabSwitch("tabs.chiefMark", "live")
    val avatar = chiefTabAvatar(LocalChiefInbox.current?.session?.engine?.avatar, preview)
    val modifier = Modifier.size(24.dp)
    if (avatar == null) {
        Icon(if (selected) Icons.Filled.Home else Icons.Outlined.Home, null,
            modifier.testTag("shell.mark.home"), tint)
        return
    }
    val emoji = remember(avatar) { avatar.isEmojiMark() }
    val text = if (emoji) avatar else avatar.uppercase()
    val label = if (emoji) "emoji" else "text"
    val mark = when {
        emoji -> modifier
        selected -> modifier.background(tint, CircleShape)
        else -> modifier.border(1.6.dp, tint, CircleShape)
    }
    // A mark is artwork. Its size follows the fixed glyph, independent of label zoom.
    val side = if (emoji) 19.dp else if (text.codePointCount(0, text.length) > 1) 10.dp else 13.dp
    val size = with(LocalDensity.current) { side.toSp() }
    Box(mark.testTag("shell.mark.$label"), contentAlignment = Alignment.Center) {
        Text(text, modifier = Modifier.clearAndSetSemantics {}, fontSize = size, lineHeight = size,
            color = if (selected && !emoji) MaterialTheme.colorScheme.background else tint,
            fontWeight = FontWeight.SemiBold, maxLines = 1, softWrap = false)
    }
}

@Composable
internal fun WorkspacesTabGlyph(selected: Boolean, tint: Color) {
    val style = tabSwitch("tabs.workspacesIcon", "panes")
    val modifier = Modifier.size(24.dp).testTag("shell.workspaces.$style")
    val drawable = when (style) {
        "stack" -> if (selected) R.drawable.workspaces_stack_fill else R.drawable.workspaces_stack
        "sidebar" -> if (selected) R.drawable.workspaces_sidebar_fill else R.drawable.workspaces_sidebar
        "terminal", "windows", "rail", "layers" -> null
        // iOS draws this particular symbol filled for either selection.
        else -> R.drawable.workspaces_panes_fill
    }
    if (drawable != null) {
        Icon(painterResource(drawable), null, modifier, tint)
    } else {
        val icon = when (style) {
            "terminal" -> if (selected) Icons.Filled.Terminal else Icons.Outlined.Terminal
            "windows" -> if (selected) Icons.Filled.FilterNone else Icons.Outlined.FilterNone
            "rail" -> if (selected) Icons.Filled.ViewSidebar else Icons.Outlined.ViewSidebar
            else -> if (selected) Icons.Filled.Layers else Icons.Outlined.Layers
        }
        Icon(icon, null, modifier, tint)
    }
}
