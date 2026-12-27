package dev.cmux.android

import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.annotation.StringRes
import androidx.compose.foundation.Image
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

internal enum class LauncherIcon(@StringRes val label: Int, val image: Int) {
    Automatic(R.string.ios_chief_mobile_chief_colors_automatic, R.mipmap.cmux_icon_automatic),
    Light(R.string.icon_light, R.mipmap.cmux_icon_light),
    Dark(R.string.icon_dark, R.mipmap.cmux_icon_dark),
    Mono(R.string.icon_mono, R.mipmap.cmux_icon_mono),
    Tinted(R.string.icon_tinted, R.mipmap.cmux_icon_tinted),
    TintedDark(R.string.icon_tinted_dark, R.mipmap.cmux_icon_tinteddark),
    Clear(R.string.icon_clear, R.mipmap.cmux_icon_clear),
    ClearDark(R.string.icon_clear_dark, R.mipmap.cmux_icon_cleardark);

    val alias get() = "dev.cmux.android.Launcher$name"
    val testId get() = "settings.appIcon.AppIcon" + if (this == Automatic) "" else "-$name"
}

/** Launcher aliases are installation-wide, independent of the signed-in account. */
internal object LauncherIcons {
    private val changes = Mutex()

    fun selected(context: Context): LauncherIcon {
        val manager = context.packageManager
        return LauncherIcon.entries.firstOrNull { icon ->
            when (manager.getComponentEnabledSetting(ComponentName(context, icon.alias))) {
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED -> true
                PackageManager.COMPONENT_ENABLED_STATE_DEFAULT -> icon == LauncherIcon.Automatic
                else -> false
            }
        } ?: LauncherIcon.Automatic
    }

    suspend fun change(context: Context, icon: LauncherIcon): LauncherIcon = withContext(Dispatchers.IO) {
        changes.withLock {
            val pm = context.packageManager
            val old = selected(context)
            val enabled = PackageManager.COMPONENT_ENABLED_STATE_ENABLED
            val disabled = PackageManager.COMPONENT_ENABLED_STATE_DISABLED
            val flags = PackageManager.DONT_KILL_APP
            fun component(choice: LauncherIcon) = ComponentName(context, choice.alias)
            fun set(choice: LauncherIcon, value: Int) = pm.setComponentEnabledSetting(component(choice), value, flags)
            if (Build.VERSION.SDK_INT >= 33) {
                pm.setComponentEnabledSettings(LauncherIcon.entries.map {
                    PackageManager.ComponentEnabledSetting(component(it), if (it == icon) enabled else disabled, flags)
                })
            } else {
                // Enable the new launcher first. Never leave a phone with no entry point.
                set(icon, enabled)
                try {
                    LauncherIcon.entries.filter { it != icon }.forEach { set(it, disabled) }
                } catch (e: RuntimeException) {
                    set(old, enabled)
                    if (old != icon) set(icon, disabled)
                    throw e
                }
            }
            selected(context)
        }
    }
}

@Composable
internal fun SettingsIconPicker() {
    val context = LocalContext.current.applicationContext
    val scope = rememberCoroutineScope()
    val feedback = LocalHapticFeedback.current
    val prefs = settingsPrefs()
    var selection by remember(context) { mutableStateOf(LauncherIcons.selected(context)) }
    var pending by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    val stacked = LocalDensity.current.fontScale >= 1.35f
    fun pick(icon: LauncherIcon) {
        if (pending || selection == icon) return
        if (prefs.getBoolean("haptics", true)) feedback.performHapticFeedback(HapticFeedbackType.TextHandleMove)
        selection = icon
        pending = true
        failed = false
        scope.launch {
            try {
                selection = LauncherIcons.change(context, icon)
                failed = selection != icon
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (_: RuntimeException) {
                selection = LauncherIcons.selected(context)
                failed = true
            } finally {
                pending = false
            }
        }
    }
    SettingsGroup(stringResource(R.string.ios_settings_mobile_settings_appicon_header), stringResource(R.string.icon_note)) {
        BoxWithConstraints(Modifier.fillMaxWidth().padding(vertical = 14.dp, horizontal = 16.dp)) {
            val columns = if (stacked) 1 else ((maxWidth + 14.dp) / 78.dp).toInt().coerceIn(1, 8)
            Column(Modifier.fillMaxWidth().selectableGroup(), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                LauncherIcon.entries.chunked(columns).forEach { row ->
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(14.dp)) {
                        row.forEach { icon ->
                            val chosen = selection == icon
                            val tile = Modifier.weight(1f).testTag(icon.testId)
                                .selectable(chosen, enabled = !pending, role = Role.RadioButton) { pick(icon) }
                            val color = if (chosen) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.onSurfaceVariant
                            val weight = if (chosen) FontWeight.SemiBold else FontWeight.Normal
                            if (stacked) {
                                Row(tile, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                                    LauncherPreview(icon, chosen)
                                    Text(stringResource(icon.label), color = color, fontSize = 17.sp, fontWeight = weight)
                                }
                            } else {
                                Column(tile, horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(5.dp)) {
                                    LauncherPreview(icon, chosen)
                                    Text(stringResource(icon.label), color = color, fontSize = 12.sp, lineHeight = 14.sp,
                                        fontWeight = weight, textAlign = TextAlign.Center)
                                }
                            }
                        }
                        repeat(columns - row.size) { Spacer(Modifier.weight(1f)) }
                    }
                }
            }
        }
    }
    if (failed) Text(stringResource(R.string.icon_failed), Modifier.padding(horizontal = 20.dp)
        .testTag("settings.appIcon.failure"), color = MaterialTheme.colorScheme.error)
}

@Composable
private fun LauncherPreview(icon: LauncherIcon, selected: Boolean) {
    val ring = if (selected) Modifier.border(2.dp, MaterialTheme.colorScheme.primary, RoundedCornerShape(28)) else Modifier
    Box(Modifier.size(70.dp).then(ring).padding(5.dp)) {
        Image(painterResource(icon.image), contentDescription = null, modifier = Modifier.fillMaxSize())
        if (icon == LauncherIcon.Automatic) {
            Image(painterResource(R.mipmap.cmux_icon_automatic_night), contentDescription = null,
                modifier = Modifier.fillMaxSize().drawWithContent { clipRect(left = size.width / 2f) { this@drawWithContent.drawContent() } })
        }
    }
}
