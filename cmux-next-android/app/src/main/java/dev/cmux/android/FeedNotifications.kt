package dev.cmux.android

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.Intent
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.material.icons.filled.Check
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner

@Composable
internal fun FeedNotifications(start: String, back: () -> Unit, open: (String) -> Unit) {
    val context = LocalContext.current
    val lifecycle = LocalView.current.findViewTreeLifecycleOwner()?.lifecycle
    val prefs = LocalPrefs.current
    val demo = LocalDemo.current
    val palette = MaterialTheme.colorScheme
    val dark = palette.background.luminance() < .5f
    val source = workspaceSource()
    var enabled by remember(start, demo) {
        mutableStateOf(if (demo) start != "feed-notifications-off" && prefs.getBoolean("notifications", true)
        else allowsFeedNotices(context))
    }
    var level by remember(prefs) { mutableStateOf(NoticeLevel.saved(prefs.getString(NOTICE_LEVEL, null))) }
    var previews by remember(prefs) { mutableStateOf(prefs.getBoolean(NOTICE_PREVIEWS, false)) }
    var remote by remember(prefs) { mutableStateOf(prefs.getBoolean("notifications.remote", false)) }
    var failed by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    val request = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
        prefs.edit().putBoolean("askedNotifications", true).apply()
        enabled = it && allowsFeedNotices(context)
        busy = false
    }
    val manage = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        enabled = allowsFeedNotices(context)
        busy = false
    }
    DisposableEffect(lifecycle, demo) {
        val observer = LifecycleEventObserver { _, event ->
            if (!demo && event == Lifecycle.Event.ON_RESUME) enabled = allowsFeedNotices(context)
        }
        lifecycle?.addObserver(observer)
        onDispose { lifecycle?.removeObserver(observer) }
    }
    fun changePermission() {
        if (busy) return
        if (demo) {
            enabled = !enabled
            prefs.edit().putBoolean("notifications", enabled).apply()
            return
        }
        busy = true
        failed = false
        if (!enabled && Build.VERSION.SDK_INT >= 33 && !prefs.getBoolean("askedNotifications", false)) {
            request.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            val settings = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
            try {
                manage.launch(settings)
            } catch (_: ActivityNotFoundException) {
                failed = true
                busy = false
            }
        }
    }
    Column(
        Modifier.fillMaxSize().background(if (dark) palette.background else palette.surface)
            .testTag("settings.notifications"),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Box(Modifier.widthIn(max = 720.dp).fillMaxWidth().heightIn(min = 56.dp).padding(horizontal = 16.dp)) {
            IconButton(
                back, Modifier.align(Alignment.CenterStart).size(44.dp).clip(CircleShape)
                    .background(palette.surface).border(.5.dp, palette.outlineVariant, CircleShape),
            ) {
                Icon(Icons.AutoMirrored.Filled.KeyboardArrowLeft, "Back", Modifier.size(32.dp), tint = palette.onBackground)
            }
            Text("Notifications", Modifier.align(Alignment.Center).padding(horizontal = 50.dp).semantics { heading() },
                color = palette.onBackground, fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
        }
        Column(
            Modifier.widthIn(max = 720.dp).fillMaxWidth().verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp).padding(top = 14.dp, bottom = 32.dp),
            verticalArrangement = Arrangement.spacedBy(28.dp),
        ) {
            SettingsGroup(footer = when {
                failed -> "Open Android Settings to change notification permissions."
                demo -> "Changes apply only to this demo."
                else -> "Alerts require a live connection to your Mac."
            }) {
                Box(Modifier.testTag("settings.notifications.allow")) {
                    SettingsItem("Allow notifications", if (enabled) "On" else "Off", onClick = ::changePermission)
                }
            }
            Column(
                Modifier.alpha(if (enabled) 1f else .45f),
                verticalArrangement = Arrangement.spacedBy(28.dp),
            ) {
                SettingsGroup("Notify me", if (!enabled && !demo) "Enable notifications in Android Settings." else null) {
                    Column(Modifier.selectableGroup()) {
                        for ((index, choice) in NoticeLevel.entries.withIndex()) {
                            if (index != 0) NoticeDivider()
                            Row(
                                Modifier.fillMaxWidth().testTag("settings.notifications.level." + choice.key)
                                    .selectable(choice == level, enabled, Role.RadioButton) {
                                        prefs.edit().putString(NOTICE_LEVEL, choice.key).apply()
                                        level = choice
                                    }.padding(horizontal = 20.dp, vertical = 12.dp),
                                horizontalArrangement = Arrangement.spacedBy(12.dp),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Column(Modifier.weight(1f)) {
                                    Text(choice.title, color = palette.onSurface, fontSize = 17.sp)
                                    Text(choice.detail, color = palette.onSurfaceVariant, fontSize = 13.sp, lineHeight = 17.sp)
                                }
                                if (choice == level) Icon(Icons.Default.Check, null, tint = palette.primary)
                            }
                        }
                    }
                }
                if (source.macs.isNotEmpty()) {
                    SettingsGroup("Macs") {
                        source.macs.forEachIndexed { index, mac ->
                            if (index != 0) NoticeDivider()
                            val key = noticeMacKey(mac.id)
                            var on by remember(prefs, key) { mutableStateOf(prefs.getBoolean(key, true)) }
                            NoticeToggle(mac.name, on, enabled, "settings.notifications.mac." + mac.id) {
                                on = it
                                prefs.edit().putBoolean(key, it).apply()
                            }
                        }
                    }
                } else if (!demo && !source.loading && source.failed) {
                    SettingsGroup("Macs") {
                        SettingsItem("Review devices", detail = "Couldn’t load your Macs.") { open("settings-devices") }
                    }
                }
                NoticeToggle("Receive alerts when cmux is closed", remote, enabled && FcmRuntime.enabled,
                    "settings.notifications.remote") {
                    remote = it
                    prefs.edit().putBoolean("notifications.remote", it).apply()
                }
                BackgroundNoticeSetting(enabled)
                SettingsGroup(footer = if (previews) "Notifications include recent output when your device is unlocked."
                else "Notifications hide questions and recent output.") {
                    NoticeToggle("Show previews", previews, enabled, "settings.notifications.previews") {
                        previews = it
                        prefs.edit().putBoolean(NOTICE_PREVIEWS, it).apply()
                    }
                }
            }
        }
    }
}

@Composable
private fun BackgroundNoticeSetting(enabled: Boolean) {
    val context = LocalContext.current
    val lifecycle = LocalView.current.findViewTreeLifecycleOwner()?.lifecycle
    val prefs = LocalPrefs.current
    val demo = LocalDemo.current
    val live = LocalLive.current
    val team by live.teamId.collectAsState()
    val mac by live.macId.collectAsState()
    val status by live.status.collectAsState()
    val target = team?.let { teamId -> mac?.let { NoticeTarget(teamId, it) } }
    val active = !demo && requestedNotifications(live)
    var failed by remember(target, enabled) { mutableStateOf(false) }
    var muted by remember(prefs, mac) { mutableStateOf(!prefs.getBoolean(noticeMacKey(mac.orEmpty()), true)) }
    DisposableEffect(prefs, mac) {
        val key = noticeMacKey(mac.orEmpty())
        val changes = android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, changed ->
            if (changed == null || changed == key) muted = !prefs.getBoolean(key, true)
        }
        prefs.registerOnSharedPreferenceChangeListener(changes)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(changes) }
    }
    val reason = when {
        demo -> "Background alerts require a connected Mac outside the demo."
        !enabled -> "Allow notifications first."
        prefs.getBoolean("lock", false) -> "App lock closes the connection when cmux is in the background."
        target == null || !target.matches(team, mac, status) -> "Connect to a Mac to receive background alerts."
        muted -> "Turn on notifications for the selected Mac first."
        else -> null
    }
    SettingsGroup(footer = reason ?: if (failed) "Couldn’t start. Check Android notification settings and try again."
        else "Keep this connection open for terminal alerts while away. Tap Stop to disconnect. This uses battery.") {
        NoticeToggle("Receive alerts in background", active, active || reason == null,
            "settings.notifications.background") { requested ->
            failed = false
            if (!requested) stopFeedNotificationService(context, live)
            else if (!demo && target != null && reason == null) {
                failed = !startFeedNotificationService(context, lifecycle, live, prefs, target)
            }
        }
    }
}

@Composable
private fun NoticeDivider() {
    HorizontalDivider(Modifier.padding(start = 20.dp), thickness = .5.dp, color = MaterialTheme.colorScheme.outlineVariant)
}

@Composable
private fun NoticeToggle(title: String, checked: Boolean, enabled: Boolean, tag: String, update: (Boolean) -> Unit) {
    Row(
        Modifier.fillMaxWidth().heightIn(min = 52.dp).testTag(tag)
            .toggleable(checked, enabled, Role.Switch, update).padding(horizontal = 20.dp, vertical = 9.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Text(title, Modifier.weight(1f), color = MaterialTheme.colorScheme.onSurface, fontSize = 17.sp)
        Switch(checked, onCheckedChange = null, enabled = enabled, colors = SwitchDefaults.colors(
            checkedTrackColor = Color(0xff34c759), checkedThumbColor = Color.White,
            uncheckedTrackColor = MaterialTheme.colorScheme.outlineVariant, uncheckedThumbColor = Color.White,
            uncheckedBorderColor = Color.Transparent,
        ))
    }
}
