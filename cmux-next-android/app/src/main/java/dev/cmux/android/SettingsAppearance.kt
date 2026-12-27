package dev.cmux.android

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Devices
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

@Composable
internal fun SettingsAppearance(matchMac: Boolean, go: (String) -> Unit) {
    val prefs = settingsPrefs()
    val colors = MaterialTheme.colorScheme
    val selection = LocalAppearanceSelection.current
    val appearance = selection?.value ?: prefs.getString("appearance", "system")
    val haptic = LocalHapticFeedback.current
    SettingsGroup("Theme") {
        Row(
            Modifier.fillMaxWidth().selectableGroup().padding(horizontal = 11.dp, vertical = 9.dp),
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            listOf("Light", "Dark", "System").forEach { title ->
                val mode = title.lowercase()
                val selected = mode == appearance
                Column(
                    Modifier.weight(1f).testTag("settings.appearance.$mode")
                        .selectable(selected, role = Role.RadioButton) {
                            selection?.value = mode
                            prefs.edit().putString("appearance", mode).apply()
                            if (prefs.getBoolean("haptics", true)) {
                                haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            }
                        },
                    horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    val frame = if (selected) Modifier.border(2.dp, colors.onSurface, RoundedCornerShape(19.dp)) else Modifier
                    Box(frame.padding(5.dp)) { AppearanceWindow(mode) }
                    Text(title, Modifier.padding(vertical = 4.dp),
                        color = if (selected) colors.onSurface else colors.onSurfaceVariant,
                        fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal, fontSize = 13.sp)
                }
            }
        }
    }
    SettingsIconPicker()
    SettingsGroup("Color") {
        if (matchMac) SettingsToggle("Match Mac theme", "matchMacTheme", true)
        val accent = settingsAccent(prefs.getInt("accent", 0), true)
        val name = settingsSwatches.firstOrNull { it.dark == accent }?.label
        SettingsItem("Accent color", name ?: "Match Mac") { go("accent") }
    }
}

/** Miniature app windows rendered at the available width, including wide screens. */
@Composable
private fun AppearanceWindow(mode: String) {
    val system = mode == "system"
    val shape = RoundedCornerShape(20)
    Canvas(
        Modifier.fillMaxWidth().aspectRatio(1.61f).clip(shape)
            .background(Brush.verticalGradient(listOf(Color(0xffc8d2e4), Color(0xff555d77))))
            .border(.5.dp, Color.Gray.copy(alpha = .4f), shape),
    ) {
        val width = size.width
        val height = size.height
        fun window(x: Float, y: Float, scale: Float, dark: Boolean) {
            val w = scale * width
            val h = scale * height
            val background = if (dark) Color(0xff0b0b0d) else Color.White
            val ink = if (dark) Color.White else Color.Black
            fun rect(left: Float, top: Float, right: Float, bottom: Float, color: Color, radius: Float = 0f) {
                drawRoundRect(color, Offset(x + w * left, y + h * top), Size(w * (right-left), h * (bottom-top)),
                    CornerRadius(radius * w))
            }
            rect(0f, 0f, 1f, 1f, background, .075f)
            rect(0f, 0f, 1f, .21f, ink.copy(alpha = .068f), .055f)
            rect(0f, .21f, .29f, 1f, ink.copy(alpha = .035f), .04f)
            rect(.33f, .058f, .56f, .158f, if (dark) Color.Black else Color.White, .02f)
            rect(.385f, .09f, .505f, .125f, ink.copy(alpha = .33f), .01f)
            val dots = listOf(Color(0xffff6058), Color(0xffffbd2e), Color(0xff28c840))
            val marks = listOf(Color(0xff31d158), Color(0xffffa127), Color(0xff3dc7f5))
            repeat(3) { i ->
                val contentY = y + h * (.332f + .14f * i)
                val gray = ink.copy(alpha = if (dark) .28f else .16f)
                drawCircle(if (system) dots[i] else gray, .022f*w, Offset(x + w*(.075f + i*.073f), y + .11f*h))
                drawCircle(if (system) marks[i] else gray, .02f*w, Offset(x + w*.07f, contentY))
                rect(.117f, .315f + .14f * i, .24f, .348f + .14f * i, gray, .015f)
            }
            val chevron = if (system) Color(0xff2698fc) else ink.copy(alpha = .4f)
            drawLine(chevron, Offset(x + w*.35f, y + h*.31f), Offset(x + w*.38f, y + h*.34f), w*.012f)
            drawLine(chevron, Offset(x + w*.38f, y + h*.34f), Offset(x + w*.35f, y + h*.37f), w*.012f)
            rect(.415f, .32f, .61f, .356f, ink.copy(alpha = .7f), .012f)
            rect(.35f, .46f, .62f, .50f, ink.copy(alpha = .34f), .012f)
            rect(.35f, .56f, .53f, .60f, ink.copy(alpha = .26f), .012f)
        }
        if (system) {
            window(width * .04f, height * .06f, .69f, false)
            window(width * .265f, height * .28f, .70f, true)
        } else window(0f, 0f, 1f, mode == "dark")
    }
}

@Composable
internal fun SettingsAccents() {
    val prefs = settingsPrefs()
    val colors = MaterialTheme.colorScheme
    val selection = settingsAccent(prefs.getInt("accent", 0), true)
    val haptic = LocalHapticFeedback.current
    SettingsGroup(footer = "Colors Send, armed keys, the Unlock button and other highlights.") {
        Column(Modifier.selectableGroup()) {
            (listOf(SettingsSwatch("Match Mac", 0, 0)) + settingsSwatches).forEach { swatch ->
                val selected = swatch.dark == selection
                Row(
                    Modifier.fillMaxWidth().selectable(selected, role = Role.RadioButton) {
                        val edit = prefs.edit()
                        if (swatch.dark == 0) edit.remove("accent") else edit.putInt("accent", swatch.dark)
                        edit.apply()
                        if (prefs.getBoolean("haptics", true)) haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                    }.padding(horizontal = 20.dp, vertical = 14.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(16.dp),
                ) {
                    if (swatch.dark == 0) Icon(Icons.Default.Devices, null, Modifier.size(22.dp), tint = colors.onSurface)
                    else Box(Modifier.size(22.dp).background(Color(settingsAccent(swatch.dark, colors.background.luminance() < .5f)), CircleShape)
                        .border(.5.dp, colors.outlineVariant, CircleShape))
                    Text(swatch.label, Modifier.weight(1f), fontSize = 17.sp, color = colors.onSurface)
                    if (selected) Icon(Icons.Default.Check, null, tint = colors.onSurface)
                }
            }
        }
    }
}
