package dev.cmux.android

import android.content.SharedPreferences
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Check
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

internal val LocalSettingsRevision = compositionLocalOf { 0 }

@Composable
internal fun settingsPrefs(): SharedPreferences {
    LocalSettingsRevision.current
    return LocalPrefs.current
}

internal val ColorScheme.settingsCard: Color
    get() = if (background.luminance() < .5f) surface else background

@Composable
internal fun SettingsGroup(
    title: String? = null,
    footer: String? = null,
    content: @Composable ColumnScope.() -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    Column(Modifier.fillMaxWidth()) {
        if (!title.isNullOrBlank()) {
            Text(
                title, Modifier.padding(start = 20.dp, end = 20.dp, bottom = 10.dp).semantics { heading() },
                color = colors.onBackground, fontWeight = FontWeight.SemiBold, fontSize = 20.sp,
            )
        }
        Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(26.dp)).background(colors.settingsCard)) {
            content()
        }
        if (!footer.isNullOrBlank()) SettingsNote(footer)
    }
}

@Composable
internal fun SettingsNote(text: String) {
    Text(text, Modifier.padding(start = 20.dp, end = 20.dp, top = 7.dp),
        color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 13.sp, lineHeight = 17.sp)
}

@Composable
internal fun SettingsItem(
    title: String,
    value: String? = null,
    detail: String? = null,
    destructive: Boolean = false,
    onClick: (() -> Unit)? = null,
) {
    val colors = MaterialTheme.colorScheme
    val stackValue = LocalDensity.current.fontScale > 1.2f || (value?.length ?: 0) > 19
    val action = if (onClick == null) Modifier else Modifier.clickable(role = Role.Button, onClick = onClick)
    Row(
        Modifier.fillMaxWidth().then(action).heightIn(min = 52.dp).padding(horizontal = 20.dp, vertical = 11.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Column(Modifier.weight(1f)) {
            Text(title, color = if (destructive) colors.error else colors.onSurface, fontSize = 17.sp)
            if (stackValue && !value.isNullOrBlank()) Text(value, color = colors.onSurfaceVariant, fontSize = 15.sp)
            if (!detail.isNullOrBlank()) Text(detail, color = colors.onSurfaceVariant, fontSize = 13.sp, lineHeight = 17.sp)
        }
        if (!stackValue && !value.isNullOrBlank()) {
            Text(value, color = colors.onSurfaceVariant, fontSize = 17.sp, modifier = Modifier.widthIn(max = 150.dp))
        }
        if (onClick != null && !destructive) SettingsChevron()
    }
}

@Composable
internal fun SettingsChevron() {
    Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, Modifier.size(22.dp),
        tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = .54f))
}

@Composable
internal fun SettingsToggle(
    title: String,
    key: String,
    default: Boolean = false,
    detail: String? = null,
) {
    val prefs = settingsPrefs()
    val haptics = LocalHapticFeedback.current
    val colors = MaterialTheme.colorScheme
    val checked = prefs.getBoolean(key, default)
    Row(
        Modifier.fillMaxWidth().heightIn(min = 52.dp).toggleable(checked, role = Role.Switch) { enabled ->
            prefs.edit().putBoolean(key, enabled).apply()
            if (prefs.getBoolean("haptics", true)) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
        }.padding(horizontal = 20.dp, vertical = 9.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Column(Modifier.weight(1f)) {
            Text(title, color = colors.onSurface, fontSize = 17.sp)
            if (!detail.isNullOrBlank()) Text(detail, color = colors.onSurfaceVariant, fontSize = 13.sp, lineHeight = 17.sp)
        }
        Switch(checked, onCheckedChange = null, colors = SwitchDefaults.colors(
            checkedTrackColor = Color(0xff34c759), checkedThumbColor = Color.White,
            uncheckedTrackColor = colors.outlineVariant, uncheckedThumbColor = Color.White,
            uncheckedBorderColor = Color.Transparent,
        ))
    }
}

@Composable
internal fun SettingsChoice(title: String, key: String, choices: Map<String, String>, default: String) {
    val prefs = settingsPrefs()
    var expanded by remember { mutableStateOf(false) }
    val selection = prefs.getString(key, default)
    Box {
        SettingsItem(title, choices[selection] ?: choices[default]) { expanded = true }
        DropdownMenu(expanded, onDismissRequest = { expanded = false }) {
            choices.forEach { (choice, label) ->
                DropdownMenuItem(
                    text = { Text(label) },
                    leadingIcon = {
                        if (selection == choice) Icon(Icons.Default.Check, "Selected")
                        else Spacer(Modifier.size(24.dp))
                    },
                    onClick = {
                        prefs.edit().putString(key, choice).apply()
                        expanded = false
                    },
                )
            }
        }
    }
}
