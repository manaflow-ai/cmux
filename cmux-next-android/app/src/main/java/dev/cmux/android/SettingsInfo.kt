package dev.cmux.android

import android.app.KeyguardManager
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.SharedPreferences
import android.net.Uri
import android.os.Build
import android.widget.Toast
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.*
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

@Composable
internal fun SettingsGeneral(longPress: Boolean, go: (String) -> Unit) {
    SettingsGroup("Workspaces") {
        SettingsToggle("Compact workspace list", "compactWorkspaceList", detail = "One line per workspace, as on the Mac.")
        SettingsToggle("Horizontal tabs", "horizontalTabs", true)
    }
    SettingsGroup("Touch") {
        SettingsToggle("Haptic feedback", "haptics", true)
        if (longPress) SettingsItem("Long-Press Menus") { go("long-press") }
    }
}

/** The stable item IDs are shared with CmuxMobileMenuCustomization. */
internal val settingsMenuGroups = mapOf(
    "Workspace rows" to mapOf(
        "workspaceRow.tabs" to "Tabs",
        "workspaceRow.sendMessage" to "Mention in Chief…",
        "workspaceRow.arrange" to "Pin, Appearance, Options, Group and Move",
        "workspaceRow.rename" to "Rename",
        "workspaceRow.duplicate" to "Duplicate Workspace",
        "workspaceRow.bulkClose" to "Close Other Workspaces and Others",
    ),
    "Home conversations" to mapOf(
        "homeRow.pin" to "Pin",
        "homeRow.read" to "Mark as Read or Unread",
        "homeRow.delete" to "Delete Conversation from List",
    ),
    "Tab actions" to mapOf("tab.Rename" to "Rename", "tab.Move" to "Move", "tab.Close" to "Close"),
)

internal fun settingsMenuShown(prefs: SharedPreferences, id: String): Boolean =
    !BuildConfig.DEBUG || !prefs.getBoolean("longPressMenusAvailable", false) || prefs.getBoolean("menu.$id", true)

@Composable
internal fun SettingsLongPress() {
    val prefs = settingsPrefs()
    settingsMenuGroups.forEach { (title, items) ->
        SettingsGroup(title) {
            items.forEach { (id, label) -> SettingsToggle(label, "menu.$id", true) }
        }
    }
    val keys = settingsMenuGroups.values.flatMap { it.keys }.map { "menu.$it" }
    val hidden = keys.filterNot { prefs.getBoolean(it, true) }
    SettingsGroup(footer = "Changes apply only on this device. The Mac’s menus stay as they are.") {
        SettingsItem("Show All Items", if (hidden.isEmpty()) "All shown" else null,
            onClick = if (hidden.isEmpty()) null else ({
                val edit = prefs.edit()
                hidden.forEach { edit.remove(it) }
                edit.apply()
            }))
    }
}

@Composable
internal fun SettingsComposer() {
    SettingsGroup(footer = "Send steers the running turn. With Queue, long press Send to queue a message for after the turn.") {
        SettingsToggle("Dismiss keyboard after sending", "dismissKeyboardAfterSend", true)
        SettingsChoice("Follow-up while running", "followUp", mapOf("queue" to "Queue", "steer" to "Steer"), "queue")
    }
}

@Composable
internal fun SettingsPrivacy(go: (String) -> Unit) {
    val demo = LocalDemo.current
    val context = LocalContext.current
    val secure = context.getSystemService(KeyguardManager::class.java)?.isDeviceSecure == true
    SettingsGroup("This device") {
        if (demo || !secure) {
            SettingsItem("Require device unlock", "Off",
                if (demo) "Unavailable in the demo." else "Set up a screen lock on this device first.")
        } else {
            SettingsToggle("Require device unlock", "lock", detail = "Use your fingerprint, face or screen lock to open cmux.")
        }
        SettingsItem("Folders on Macs") { go("folder-access") }
    }
}

@Composable
internal fun SettingsWebLink(title: String, destination: String, value: String? = null) {
    val context = LocalContext.current
    SettingsItem(title, value) {
        try {
            context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(destination)))
        } catch (_: ActivityNotFoundException) {
            Toast.makeText(context, "Install a browser to open this link.", Toast.LENGTH_SHORT).show()
        }
    }
}

@Composable
internal fun SettingsInfo(page: String, go: (String) -> Unit) {
    val clipboard = LocalClipboardManager.current
    val context = LocalContext.current
    val colors = MaterialTheme.colorScheme
    val prefs = settingsPrefs()
    val demo = LocalDemo.current
    val version = "cmux ${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})"
    // Only allowlisted build and configuration details. No logs, device identifiers or account data.
    val report = buildString {
        appendLine(version)
        appendLine("Android API ${Build.VERSION.SDK_INT}")
        appendLine(if (demo) "Demo" else "Live")
        appendLine("Connection " + when (prefs.getString("transport", "builtin")) {
            "tailscale" -> "Tailscale"
            "webrtc" -> "WebRTC"
            else -> "Built-in"
        })
        appendLine("Font size ${prefs.getInt("terminalFontSize", 12)}")
    }
    when (page) {
        "about" -> {
            Column(
                Modifier.fillMaxWidth().padding(vertical = 12.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Image(painterResource(R.drawable.launch_mark), null, Modifier.size(76.dp))
                Text("cmux", fontWeight = FontWeight.SemiBold, fontSize = 22.sp, color = colors.onBackground)
                Text(version, color = colors.onSurfaceVariant, fontSize = 13.sp)
            }
            SettingsGroup("Community") {
                SettingsWebLink("Join the cmux Discord", "https://discord.gg/xsgFEVrWCZ")
                SettingsWebLink("Follow @cmux on X", "https://x.com/cmux")
                SettingsWebLink("cmux on GitHub", "https://github.com/manaflow-ai/cmux")
            }
            SettingsGroup("Legal") {
                SettingsWebLink("Terms of Use", "https://cmux.com/terms-of-service")
                SettingsWebLink("Privacy Policy", "https://cmux.com/privacy-policy")
                SettingsItem("Acknowledgements") { go("acknowledgements") }
            }
        }
        "help" -> {
            var copied by remember { mutableStateOf(false) }
            SettingsGroup {
                SettingsWebLink("Help center", "https://cmux.com/next/docs")
                SettingsWebLink("Troubleshooting and Support", "https://cmux.com/support")
                SettingsWebLink("Send feedback", "https://github.com/manaflow-ai/cmux/issues/new")
            }
            SettingsGroup(
                "Diagnostics",
                "The report contains the app version, Android version, connection preference and font size. " +
                    "Messages, terminal output, files and account details are excluded.",
            ) {
                SettingsItem("Copy diagnostics", if (copied) "Copied" else null) {
                    clipboard.setText(AnnotatedString(report))
                    copied = true
                }
                SettingsItem(stringResource(R.string.ios_settings_mobile_diagnostics_share)) {
                    val intent = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, report)
                    context.startActivity(Intent.createChooser(intent, context.getString(R.string.ios_settings_mobile_diagnostics_share)))
                }
            }
            if (!demo) {
                TelemetryControls()
                ServiceDiagnosticControls()
            }
        }
        "acknowledgements" -> {
            SettingsGroup("Android") {
                SettingsWebLink("Jetpack Compose", "https://github.com/androidx/androidx", "Apache 2.0")
                SettingsWebLink("Kotlin", "https://github.com/JetBrains/kotlin", "Apache 2.0")
                SettingsWebLink("Material Icons", "https://github.com/google/material-design-icons", "Apache 2.0")
            }
            SettingsGroup(stringResource(R.string.ios_settings_mobile_settings_connection)) {
                SettingsWebLink("UniFFI", "https://github.com/mozilla/uniffi-rs", "MPL 2.0")
                SettingsWebLink("Tokio", "https://github.com/tokio-rs/tokio", "MIT")
                SettingsWebLink("Serde", "https://github.com/serde-rs/serde", "MIT or Apache 2.0")
                SettingsWebLink("WebRTC", "https://github.com/webrtc-rs/webrtc", "MIT or Apache 2.0")
                SettingsWebLink("BoringTun", "https://github.com/cloudflare/boringtun", "BSD 3-Clause")
                SettingsWebLink("smoltcp", "https://github.com/smoltcp-rs/smoltcp", "0BSD")
                SettingsWebLink("rustls", "https://github.com/rustls/rustls", "Apache 2.0, ISC or MIT")
                SettingsWebLink("reqwest", "https://github.com/seanmonstar/reqwest", "MIT or Apache 2.0")
            }
        }
    }
}
