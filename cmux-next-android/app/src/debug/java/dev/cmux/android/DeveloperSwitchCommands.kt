package dev.cmux.android

import android.Manifest
import android.app.Activity
import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.SharedPreferences
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.ui.platform.LocalContext
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner

/**
 * scripts/switch.sh addresses the running, unlocked debug build without opening a URL
 * or copying the preferences file. Only the shell and other DUMP holders can send.
 * AppRoot leaves composition when locked, and owns the active demo or live store.
 */
@Composable
internal fun DeveloperSwitchCommands(prefs: SharedPreferences, demo: Boolean) {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(context, lifecycle, prefs, demo) {
        val action = "${context.packageName}.DEBUG_SWITCH"
        val available = developerVariants.filter { it.availableIn(demo) }
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                if (!isOrderedBroadcast || intent.action != action || intent.`package` != context.packageName ||
                    !lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) ||
                    context.getSystemService(KeyguardManager::class.java)?.isDeviceLocked != false ||
                    (prefs as? AccountPreferenceLease)?.current == false) return

                val command = intent.getStringExtra("command")
                val name = intent.getStringExtra("name")
                val value = intent.getStringExtra("value")
                // A missing or malformed name must never turn a single reset into a reset of all switches.
                val targets = when (command) {
                    "list", "reset-all" -> {
                        if (intent.hasExtra("name")) return
                        available
                    }
                    "get", "set", "reset" -> listOf(available.singleOrNull { it.name == name } ?: return)
                    else -> return
                }
                if (command == "set") {
                    if (value == null || value !in targets.single().options) return
                } else if (intent.hasExtra("value")) return
                if (command == "set" || command == "reset" || command == "reset-all") {
                    val editor = prefs.edit()
                    targets.forEach { editor.change(it, value) }
                    editor.apply()
                }
                // Echo the effective values only. An obsolete or malformed stored value is never sent.
                val values = targets.joinToString(",") { entry ->
                    val stored = try {
                        prefs.getString(entry.key, null)
                    } catch (_: ClassCastException) {
                        null
                    }
                    "${entry.name}=${entry.selected(stored)}"
                }
                if ((prefs as? AccountPreferenceLease)?.current == false) return
                val store = if (demo) "demo" else "live"
                setResult(Activity.RESULT_OK, "cmux.switch.v1:$store:$values", null)
            }
        }
        ContextCompat.registerReceiver(
            context, receiver, IntentFilter(action), Manifest.permission.DUMP, null, ContextCompat.RECEIVER_EXPORTED,
        )
        onDispose { context.unregisterReceiver(receiver) }
    }
}
