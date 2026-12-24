package dev.cmux.android

import android.content.SharedPreferences
import kotlinx.coroutines.CancellationException
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner

/** Settings owns the explicit opt-in. A disabled switch removes the server registration. */
@Composable
internal fun FcmRegistrationEffect(enabled: Boolean, level: NoticeLevel, previews: Boolean, mutedMacs: List<String>) {
    val context = LocalContext.current.applicationContext
    val identity = LocalIdentity.current
    val demo = LocalDemo.current
    val controller = remember(identity, context) { FcmPushRegistrationController(context, identity) }
    LaunchedEffect(enabled, level, previews, mutedMacs, demo, controller) {
        if (demo) return@LaunchedEffect
        try {
            if (!enabled || !allowsFeedNotices(context)) controller.unregister()
            else controller.sync(FcmPreferences(level.fcmKinds(), mutedMacs, previews))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // A failed provider update must not break the authenticated app.
        }
    }
}

/** Keeps the opt-in registration alive from the authenticated shell, including launch and
 * account restoration. This observes only persisted preferences and never requests a runtime
 * permission; the Notifications screen owns that explicit user action. */
@Composable
internal fun FcmAppRegistrationEffect() {
    val context = LocalContext.current.applicationContext
    val prefs = LocalPrefs.current
    val lifecycle = LocalView.current.findViewTreeLifecycleOwner()?.lifecycle
    var allowed by remember(context) { mutableStateOf(allowsFeedNotices(context)) }
    fun selected() = prefs.getBoolean("notifications.remote", false) && prefs.getBoolean("notifications", true)
    var enabled by remember(prefs) { mutableStateOf(selected()) }
    var level by remember(prefs) { mutableStateOf(NoticeLevel.saved(prefs.getString(NOTICE_LEVEL, null))) }
    var previews by remember(prefs) { mutableStateOf(prefs.getBoolean(NOTICE_PREVIEWS, false)) }
    var mutedMacs by remember(prefs) { mutableStateOf(fcmMutedMacIds(prefs.all)) }
    DisposableEffect(prefs, lifecycle, context) {
        val lifecycleObserver = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) allowed = allowsFeedNotices(context)
        }
        lifecycle?.addObserver(lifecycleObserver)
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { changed, key ->
            if (key == null || key == "notifications.remote" || key == "notifications") enabled = selected()
            if (key == null || key == NOTICE_LEVEL) level = NoticeLevel.saved(changed.getString(NOTICE_LEVEL, null))
            if (key == null || key == NOTICE_PREVIEWS) previews = changed.getBoolean(NOTICE_PREVIEWS, false)
            if (key == null || key.startsWith("notifications.mac.")) mutedMacs = fcmMutedMacIds(changed.all)
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose {
            lifecycle?.removeObserver(lifecycleObserver)
            prefs.unregisterOnSharedPreferenceChangeListener(listener)
        }
    }
    // FcmRegistrationEffect checks allowsFeedNotices, but never launches the Android permission
    // prompt. The setting screen requests that permission only after the user taps Allow.
    // Include the platform permission state in the key. The effect never requests this
    // permission, but retries registration after the user grants it in Settings.
    if (allowed) FcmRegistrationEffect(enabled, level, previews, mutedMacs)
    else FcmRegistrationEffect(false, level, previews, mutedMacs)
}

internal fun NoticeLevel.fcmKinds() = when (this) {
    NoticeLevel.NEEDED -> listOf("question", "permission")
    NoticeLevel.FINISHED -> listOf("question", "permission", "completed", "chief")
    NoticeLevel.ALL -> listOf("question", "permission", "completed", "failed", "chief", "terminal")
}
