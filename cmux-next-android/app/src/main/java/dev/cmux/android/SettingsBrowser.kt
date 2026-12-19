package dev.cmux.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.res.stringResource
import kotlinx.coroutines.launch
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.withContext
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

@Composable
internal fun SettingsBrowser(selectMac: (IdentityMac) -> Unit) {
    val prefs = settingsPrefs()
    val colors = MaterialTheme.colorScheme
    val identity = LocalIdentity.current
    val demo = LocalDemo.current
    val placement = prefs.getString("browserOpenDefault", DEFAULT_BROWSER_OPEN_PLACEMENT)
    val options = listOf(
        Triple("automatic", "Automatic", "Public web pages and HTML files open here. Signed-in sites and private hosts stream from your Mac."),
        Triple("phone", "Always on Android", "Open every page this device can load here. Mac-only pages still stream."),
        Triple("stream", "Always Stream from Mac", "Every page shows the Mac’s browser."),
    )
    SettingsGroup("Open New Pages", "Affects new tabs. Use a tab’s menu to change where it opens.") {
        Column(Modifier.selectableGroup()) {
            options.forEach { (key, label, detail) ->
                Row(
                    Modifier.fillMaxWidth().selectable(placement == key, role = Role.RadioButton) {
                        prefs.edit().putString("browserOpenDefault", key).apply()
                    }.padding(vertical = 12.dp, horizontal = 20.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Column(Modifier.weight(1f)) {
                        Text(label, fontSize = 17.sp, color = colors.onSurface)
                        Text(detail, fontSize = 13.sp, lineHeight = 17.sp, color = colors.onSurfaceVariant)
                    }
                    if (placement == key) Icon(Icons.Default.Check, null, tint = colors.onSurface)
                }
            }
        }
    }
    SettingsGroup("Search") {
        SettingsChoice("Search engine", "browserSearchEngine",
            listOf("Google", "DuckDuckGo", "Bing").associateWith { it }, "Google")
    }
    if (placement == "automatic") SettingsGroup("How Automatic Decides") {
        SettingsItem("Public web pages", "Android", "example.com")
        SettingsItem("HTML files on the Mac", "Android", "report.html")
        SettingsItem("The Mac’s localhost", "Preview", "Specify a port, such as localhost:3000.")
        SettingsItem("Private hosts", "Stream")
        SettingsItem("Signed-in sites", "Stream")
    }
    var macs by remember { mutableStateOf<List<IdentityMac>?>(null) }
    var failed by remember { mutableStateOf(false) }
    var retry by remember { mutableIntStateOf(0) }
    LaunchedEffect(demo, retry) {
        failed = false
        try { macs = if (demo) demoSettingsMacs(prefs) else identity.macs() }
        catch (_: IdentityError) { failed = true }
    }
    val labels = remember(macs) { deviceLabels(macs.orEmpty().map { it.asSettingsDevice() }) }
    SettingsGroup("Sign-ins from Macs", "Pages from a Mac can bring their cookies and site data to this device until they expire. Each Mac has its own permission.") {
        when {
            failed -> SettingsItem("Couldn’t load your Macs.", "Retry") { retry++ }
            macs == null -> LinearProgressIndicator(Modifier.fillMaxWidth())
            macs.isNullOrEmpty() -> SettingsItem("No Macs.")
            else -> macs.orEmpty().forEach { mac ->
                val choice = prefs.getString("browserSignIns.${mac.id}", "ask")
                val label = labels[mac.id] ?: mac.name
                SettingsItem(label, browserChoices[choice] ?: "Ask") { selectMac(mac.copy(name = label)) }
            }
        }
    }
    if (!macs.isNullOrEmpty()) {
        ClearBrowserData(macs.orEmpty().map { it.id }, all = true)
    }
}

private val browserChoices = mapOf("ask" to "Ask", "allow" to "Always Allow", "deny" to "Never Allow")

@Composable
internal fun SettingsBrowserSignIns(macId: String) {
    val prefs = settingsPrefs()
    val key = "browserSignIns.$macId"
    val selection = prefs.getString(key, "ask").takeIf { it in browserChoices } ?: "ask"
    val colors = MaterialTheme.colorScheme
    ClearBrowserData(listOf(macId), all = false) { busy, clear ->
        SettingsGroup(
            "Bring Sign-ins to This Device",
            "On the Mac, turn on Share Cookies and Site Data in cmux Settings → Mobile.",
        ) {
            Column(Modifier.selectableGroup()) {
                browserChoices.forEach { (value, label) ->
                    val selected = selection == value
                    val detail = when (value) {
                        "ask" -> "Each page from this Mac asks before it brings your sign-in."
                        "allow" -> "Pages from this Mac open signed in, without asking."
                        else -> "Pages from this Mac open without its sign-ins. Previously shared site data is removed."
                    }
                    Row(
                        Modifier.fillMaxWidth().testTag("settings.browser.signIns.choice.$value")
                            .selectable(selected, enabled = !busy, role = Role.RadioButton) {
                                // Revoke first. Even if the WebView is still in use, no new import may start.
                                prefs.edit().putString(key, value).apply()
                                if (value == "deny") clear()
                            }.padding(vertical = 12.dp, horizontal = 20.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        Column(Modifier.weight(1f)) {
                            Text(label, fontSize = 17.sp, color = colors.onSurface)
                            Text(detail, fontSize = 13.sp, lineHeight = 17.sp, color = colors.onSurfaceVariant)
                        }
                        if (selected) Icon(Icons.Default.Check, null, tint = colors.primary)
                    }
                }
            }
        }
    }
}

@Composable
private fun ClearBrowserData(
    macIds: List<String>,
    all: Boolean,
    choices: @Composable (busy: Boolean, clear: () -> Unit) -> Unit = { _, _ -> },
) {
    val demo = LocalDemo.current
    val context = LocalContext.current.applicationContext
    val scope = rememberCoroutineScope()
    var prompt by remember { mutableStateOf(false) }
    var feedback by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    val title = if (all) "Remove All Sign-ins from Macs" else "Remove Sign-ins"
    fun clear() {
        if (busy) return
        prompt = false
        feedback = null
        if (demo) {
            feedback = "The demo has no saved browser data."
            return
        }
        busy = true
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            try {
                // Finish an explicitly requested removal even when the user immediately navigates back.
                val removed = withContext(NonCancellable) { clearBrowserSignIns(context, macIds) }
                feedback = if (removed) "Site data removed."
                    else "Couldn’t clear site data. Close browser tabs and check for a WebView update."
            } finally { busy = false }
        }
    }
    choices(busy, ::clear)
    SettingsGroup(footer = feedback ?: "Removes cookies and site data from this device. Your Macs keep their own.") {
        if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
        SettingsItem(title, destructive = true, onClick = if (busy) null else ({ prompt = true }))
    }
    if (prompt) AlertDialog(
        onDismissRequest = { prompt = false }, title = { Text("$title?") },
        text = { Text("Remove cookies and site data kept on this device. Your Macs keep their own.") },
        confirmButton = {
            TextButton(onClick = ::clear) { Text("Remove", color = MaterialTheme.colorScheme.error) }
        },
        dismissButton = { TextButton(onClick = { prompt = false }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
    )
}
