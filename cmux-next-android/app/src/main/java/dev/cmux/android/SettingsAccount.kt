package dev.cmux.android

import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.SharedPreferences
import android.icu.text.BreakIterator
import android.net.Uri
import android.text.format.DateUtils
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import java.time.Instant
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.tailscaleConnected

@Composable
internal fun SettingsAccount(
    page: String, go: (String) -> Unit, open: (String) -> Unit, billingScene: String? = null,
    transportScene: String? = null,
) {
    when (page) {
        "account" -> AccountProfile(open)
        "team" -> TeamProfile()
        "devices" -> DeviceDirectory(open)
        "transport" -> ConnectionPreferences(transportScene)
        "folder-access" -> MacFolderPreferences()
        "billing" -> if (LocalDemo.current && BuildConfig.DEBUG) DemoPlans(billingScene) else LaunchedEffect(Unit) { go("back") }
    }
}

/** Dialog state is ephemeral. Leaving the page must cancel any pending confirmation. */
@Composable
private fun ConfirmRemoval(
    title: String, message: String, button: String, dismiss: () -> Unit,
    manage: (() -> Unit)? = null, confirm: () -> Unit,
) {
    AlertDialog(
        onDismissRequest = dismiss,
        title = { Text(title) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                Text(message)
                if (manage != null) TextButton(onClick = manage) { Text(stringResource(R.string.ios_settings_mobile_account_deleteappstore_manage)) }
            }
        },
        dismissButton = { TextButton(onClick = dismiss) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
        confirmButton = {
            TextButton(onClick = confirm) { Text(button, color = MaterialTheme.colorScheme.error) }
        },
    )
}

@Composable
private fun RetryRow(error: String, retry: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().padding(start = 20.dp, end = 10.dp, top = 8.dp, bottom = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(error, Modifier.weight(1f), color = MaterialTheme.colorScheme.error, fontSize = 15.sp)
        TextButton(onClick = retry) { Text(stringResource(R.string.ios_design_recovery_retry)) }
    }
}

@Composable
private fun ErrorNotice(message: String?, clear: () -> Unit) {
    if (message != null) AlertDialog(
        onDismissRequest = clear, text = { Text(message) },
        confirmButton = { TextButton(onClick = clear) { Text("OK") } },
    )
}

internal fun accountDeletionMessage(warning: String) = listOf(
    "Deleting your cmux account signs you out everywhere, removes your Macs and phones from cmux and permanently deletes your account and data across all cmux apps. This can’t be undone.",
    warning.trim(),
).filter { it.isNotBlank() }.joinToString("\n\n")

@Composable
private fun AccountProfile(open: (String) -> Unit) {
    val identity = LocalIdentity.current
    val demo = LocalDemo.current
    val context = LocalContext.current
    val lease = LocalLaunchPrefs.current as? AccountPreferenceLease
    val scope = rememberCoroutineScope()
    var email by remember { mutableStateOf("") }
    var name by remember { mutableStateOf("") }
    var methods by remember { mutableStateOf<List<String>?>(null) }
    var retry by remember { mutableIntStateOf(0) }
    var loadError by remember { mutableStateOf<String?>(null) }
    var actionError by remember { mutableStateOf<String?>(null) }
    var confirmSignOut by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var warning by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(demo, retry) {
        loadError = null
        try {
            email = if (demo) "aziz@example.com" else identity.accountEmail().orEmpty()
            name = if (demo) "Aziz Albahar" else identity.accountName() ?: email.substringBefore("@")
            methods = if (demo) listOf("Email code · $email") else identity.signInMethods()
        } catch (e: IdentityError) {
            loadError = e.message
        }
    }

    Column(
        Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Box(
            Modifier.size(64.dp).background(Color(0xff87878f), RoundedCornerShape(17.dp)),
            contentAlignment = Alignment.Center,
        ) {
            Text(name.split(' ').take(2).joinToString("") { it.take(1).uppercase() }, fontSize = 24.sp, color = Color.White)
        }
        Text(name, fontWeight = FontWeight.SemiBold, fontSize = 22.sp, color = MaterialTheme.colorScheme.onBackground)
        if (email.isNotEmpty() && email != name) Text(email, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
    SettingsGroup("Sign-in methods") {
        when {
            loadError != null -> RetryRow(loadError.orEmpty()) { retry++ }
            methods == null -> SettingsItem("Loading…")
            methods.isNullOrEmpty() -> SettingsItem("No sign-in methods are linked.")
            else -> methods.orEmpty().forEach { method ->
                SettingsItem(method.substringBefore(" · "), method.substringAfter(" · ", ""))
            }
        }
    }
    SettingsGroup {
        SettingsItem("Sign out", destructive = true, onClick = if (busy) null else ({ confirmSignOut = true }))
    }
    SettingsGroup(footer = "Permanently deletes your account and data across all cmux apps.") {
        if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
        SettingsItem("Delete Account", destructive = true, onClick = if (busy) null else ({
            busy = true
            scope.launch {
                try {
                    warning = if (demo) "Demo only. No account will be deleted." else identity.deletionWarning()
                } catch (e: IdentityError) {
                    actionError = e.message
                } finally {
                    busy = false
                }
            }
        }))
    }
    if (confirmSignOut) ConfirmRemoval(
        "Sign out of cmux?", "Your Macs will remember this phone.", "Sign out",
        dismiss = { confirmSignOut = false },
    ) {
        confirmSignOut = false
        open("signout")
    }
    warning?.let { additional ->
        ConfirmRemoval(
            "Delete your cmux account?", accountDeletionMessage(additional), "Delete Account",
            dismiss = { warning = null },
            manage = if (demo || additional.isBlank()) null else ({
                warning = null
                try {
                    context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://apps.apple.com/account/subscriptions")))
                } catch (_: ActivityNotFoundException) {
                    actionError = "Open the App Store to manage your subscription."
                }
            }),
        ) {
            if (warning != null && !busy) {
                warning = null
                if (demo) {
                    actionError = "Account deletion is unavailable in the demo."
                } else {
                    busy = true
                    scope.launch {
                        try {
                            // IdentityService publishes expiry only for the deleted account.
                            // Never clear a different login from this screen's late callback.
                            identity.deleteAccount(lease)
                        } catch (e: IdentityError) {
                            actionError = e.message
                        } finally {
                            busy = false
                        }
                    }
                }
            }
        }
    }
    ErrorNotice(actionError) { actionError = null }
}

private val badgeColors = listOf(
    "#FF453A", "#FF9F0A", "#FFD60A", "#30D158", "#63E6E2", "#40CBE0", "#64D2FF",
    "#0A84FF", "#5E5CE6", "#BF5AF2", "#FF375F", "#AC8E68", "#8E8E93",
)
private val hexColor = Regex("#[A-Fa-f0-9]{6}")

internal data class TeamBadgeStyle(val color: String, val glyph: String?, val transparent: Boolean) {
    fun asPatch(): JSONObject = JSONObject()
        .put("color", color)
        .put("emoji", glyph ?: JSONObject.NULL)
        .put("transparent", !glyph.isNullOrBlank() && transparent)

    fun save(prefs: SharedPreferences, id: String) {
        prefs.edit().putString("teamColor.$id", color)
            .putString("teamEmoji.$id", glyph)
            .putBoolean("teamTransparent.$id", !glyph.isNullOrBlank() && transparent)
            .apply()
    }

    companion object {
        fun read(prefs: SharedPreferences, id: String): TeamBadgeStyle {
            val fallback = when {
                id.startsWith("personal-") -> "#30D158"
                id == "fleet" -> "#FF375F"
                else -> "#BF5AF2"
            }
            return TeamBadgeStyle(
                prefs.getString("teamColor.$id", null)?.takeIf { hexColor.matches(it) } ?: fallback,
                prefs.getString("teamEmoji.$id", null),
                prefs.getBoolean("teamTransparent.$id", false),
            )
        }
    }
}

@Composable
private fun TeamProfile() {
    val prefs = settingsPrefs()
    val demo = LocalDemo.current
    val identity = LocalIdentity.current
    val selected = if (demo) prefs.getString("activeTeam", "demo") ?: "demo" else null
    val scope = rememberCoroutineScope()
    var team by remember(selected) { mutableStateOf<IdentityTeam?>(null) }
    var members by remember(selected) { mutableStateOf<List<IdentityMember>?>(null) }
    var retry by remember { mutableIntStateOf(0) }
    var loadingError by remember { mutableStateOf<String?>(null) }
    var editing by remember { mutableStateOf(false) }
    var inviting by remember { mutableStateOf(false) }
    var saving by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var notice by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(demo, selected, retry) {
        loadingError = null
        try {
            val active = if (demo) IdentityTeam(selected ?: "demo", settingsDemoTeam(prefs), true)
                else identity.teams().firstOrNull { it.selected } ?: throw IdentityError("Select a team.")
            team = active
            if (!demo) {
                val style = identity.teamPrefs(active.id)
                val color = style.text("color")
                if (color != null && hexColor.matches(color)) {
                    TeamBadgeStyle(color, style.opt("emoji") as? String, style.optBoolean("transparent"))
                        .save(prefs, active.id)
                }
            }
            members = if (demo) buildList {
                add(IdentityMember("demo", "Aziz Albahar", true))
                if (active.id == "demo") {
                    add(IdentityMember("demo-2", "Lawrence Chen", false))
                    add(IdentityMember("demo-3", "Austin Wang", false))
                }
            } else identity.teamMembers(active.id)
        } catch (e: IdentityError) {
            loadingError = e.message
        }
    }
    team?.let { current ->
        val style = TeamBadgeStyle.read(prefs, current.id)
        SettingsGroup(footer = "Only you see these changes.") {
            Row(
                Modifier.fillMaxWidth().clickable(enabled = members != null && !saving) { editing = true }
                    .padding(horizontal = 20.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                TeamBadgePreview(current.name, style, 30)
                Text("Color and icon", Modifier.weight(1f), fontSize = 17.sp, color = MaterialTheme.colorScheme.onSurface)
                SettingsChevron()
            }
        }
        if (editing) TeamBadgeEditor(current.name, style, saving, { editing = false }) { draft ->
            saving = true
            scope.launch {
                try {
                    if (!demo) identity.setTeamPrefs(current.id, draft.asPatch())
                    draft.save(prefs, current.id)
                    editing = false
                } catch (e: IdentityError) {
                    error = e.message
                } finally {
                    saving = false
                }
            }
        }
    }
    SettingsGroup("Members") {
        when {
            loadingError != null -> RetryRow(loadingError.orEmpty()) { retry++ }
            members == null -> SettingsItem("Loading members…")
            members.isNullOrEmpty() -> SettingsItem("No members.")
            else -> members.orEmpty().forEach { SettingsItem(it.name, if (it.isYou) "You" else null) }
        }
    }
    team?.takeUnless { it.id.startsWith("personal-") }?.let { current ->
        SettingsGroup {
            SettingsItem("Invite to team") { inviting = true }
        }
        if (inviting) {
            var address by remember { mutableStateOf("") }
            AlertDialog(
                onDismissRequest = { if (!saving) inviting = false },
                title = { Text("Invite to " + current.name) },
                text = {
                    OutlinedTextField(
                        address, { address = it.take(320) }, singleLine = true,
                        label = { Text("Email address") }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email),
                    )
                },
                confirmButton = {
                    TextButton(enabled = !saving && address.isNotBlank(), onClick = {
                        saving = true
                        scope.launch {
                            try {
                                if (demo) notice = "Demo only. No invitation was sent."
                                else {
                                    identity.inviteLink(current.id, address)
                                    notice = "Invitation sent."
                                }
                                inviting = false
                            } catch (e: IdentityError) {
                                error = e.message
                            } finally {
                                saving = false
                            }
                        }
                    }) { Text("Send invitation") }
                },
                dismissButton = { TextButton(enabled = !saving, onClick = { inviting = false }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
            )
        }
    }
    ErrorNotice(error) { error = null }
    ErrorNotice(notice) { notice = null }
}

@Composable
private fun TeamBadgePreview(name: String, style: TeamBadgeStyle, side: Int) {
    val fill = if (style.transparent && !style.glyph.isNullOrBlank()) Color.Transparent
        else Color(android.graphics.Color.parseColor(style.color))
    Box(
        Modifier.size(side.dp).background(fill, RoundedCornerShape(24)),
        contentAlignment = Alignment.Center,
    ) {
        Text(style.glyph ?: name.take(1).uppercase(), color = Color.White, fontSize = (side / 2).sp, maxLines = 1)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun TeamBadgeEditor(
    name: String, style: TeamBadgeStyle, saving: Boolean, close: () -> Unit, save: (TeamBadgeStyle) -> Unit,
) {
    var color by remember { mutableStateOf(style.color) }
    var transparent by remember { mutableStateOf(style.transparent) }
    var mode by remember { mutableStateOf(when (style.glyph) { null -> "Automatic"; "" -> "None"; else -> "Custom" }) }
    var custom by remember { mutableStateOf(style.glyph.orEmpty()) }
    val glyph = when (mode) { "Automatic" -> null; "Custom" -> custom; else -> "" }
    val draft = TeamBadgeStyle(color, glyph, transparent && !glyph.isNullOrBlank())
    ModalBottomSheet(onDismissRequest = { if (!saving) close() }) {
        Column(
            Modifier.fillMaxWidth().imePadding().verticalScroll(rememberScrollState()).padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                IconButton(enabled = !saving, onClick = close) { Icon(Icons.Default.Close, "Close") }
                Text("Team appearance", fontSize = 18.sp, fontWeight = FontWeight.SemiBold)
            }
            Box(Modifier.align(Alignment.CenterHorizontally)) { TeamBadgePreview(name, draft, 72) }
            Text("Color", fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
            (badgeColors + "").chunked(7).forEach { line ->
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    line.forEach { hex ->
                        val empty = hex.isEmpty()
                        val checked = if (empty) draft.transparent else hex == color && !draft.transparent
                        Box(
                            Modifier.weight(1f).aspectRatio(1f).padding(4.dp)
                                .border(if (checked) 2.dp else 0.dp, if (checked) MaterialTheme.colorScheme.onSurface else Color.Transparent, CircleShape)
                                .padding(4.dp).clip(CircleShape)
                                .background(if (empty) MaterialTheme.colorScheme.surfaceVariant else Color(android.graphics.Color.parseColor(hex)))
                                .semantics { contentDescription = if (empty) "Transparent" else hex }
                                .selectable(checked, enabled = !empty || !glyph.isNullOrBlank()) {
                                    transparent = empty
                                    if (!empty) color = hex
                                },
                            contentAlignment = Alignment.Center,
                        ) {
                            if (empty) Icon(Icons.Default.Block, null)
                        }
                    }
                }
            }
            Text("Icon", fontSize = 20.sp, fontWeight = FontWeight.SemiBold)
            listOf("Automatic", "Custom", "None").forEach { label ->
                Row(Modifier.fillMaxWidth().selectable(mode == label) { mode = label }.padding(vertical = 8.dp)) {
                    Text(label, Modifier.weight(1f))
                    if (mode == label) Icon(Icons.Default.Check, "Selected")
                }
            }
            if (mode == "Custom") OutlinedTextField(
                custom, { value ->
                    val trimmed = value.trim().take(128)
                    val iterator = BreakIterator.getCharacterInstance().apply { setText(trimmed) }
                    custom = trimmed.take(iterator.next().coerceAtLeast(0))
                }, label = { Text("One character") }, singleLine = true, modifier = Modifier.fillMaxWidth(),
            )
            Button(
                enabled = !saving && (mode != "Custom" || custom.isNotBlank()),
                modifier = Modifier.fillMaxWidth(), onClick = { save(draft) },
            ) { Text(if (saving) "Saving…" else "Done") }
        }
    }
}

/** Matches the iOS demo roster, including two Macs with the same display name. */
internal fun demoSettingsMacs(prefs: SharedPreferences): List<IdentityMac> {
    val removed = prefs.getStringSet("removedDemoMacs", emptySet()).orEmpty()
    val now = Instant.now()
    return buildList {
        add(IdentityMac("studio", "Aziz’s Mac Studio", true, "demo"))
        add(IdentityMac("book", "MacBook Pro", false, "demo", now.minusSeconds(7200).toString(), "sleep"))
        add(IdentityMac("mbp-home", "Home MacBook", false, "personal-demo", offlineReason = "signed_out"))
        add(IdentityMac("8c41e0d2-3f2a", "Aziz’s MacBook Pro", true, "personal-demo"))
        add(IdentityMac("5b97a6f1-91c7", "Aziz’s MacBook Pro", false, "personal-demo", now.minusSeconds(259200).toString()))
        for (index in 1..8) add(IdentityMac("mini-$index", "mini $index", index % 3 != 0, "fleet"))
    }.filterNot { it.id in removed }
}

internal fun deviceLabels(devices: List<IdentityDevice>): Map<String, String> {
    val byName = devices.distinctBy { it.id }.groupBy { it.name.trim().lowercase() }
    return buildMap {
        for (sameName in byName.values) {
            if (sameName.size == 1) {
                val single = sameName.first()
                put(single.id, single.name)
                continue
            }
            val ids = sameName.map { d -> d.id.uppercase().filter { it.isLetterOrDigit() }.ifEmpty { d.id } }
            var length = 4
            val longest = ids.maxOf { it.length }
            while (length < longest && ids.map { it.takeLast(length) }.distinct().size != ids.size) length++
            val suffixes = ids.map { it.takeLast(length) }
            val collision = suffixes.distinct().size != suffixes.size
            sameName.forEachIndexed { index, device ->
                put(device.id, device.name.trim() + " " + if (collision) device.id else suffixes[index])
            }
        }
    }
}

internal fun IdentityMac.asSettingsDevice() = IdentityDevice(
    listOf(id), name, "mac", online, teamId, false, lastSeen, null, false, offlineReason,
)

internal fun IdentityDevice.settingsSubtitle(status: LiveStatus?): String {
    if (kind == "phone") return (if (isThisDevice) "This phone · " else "") +
        if (receivesNotifications) "Notifications on" else "Notifications off"
    when (status) {
        LiveStatus.CONNECTED -> return "Connected"
        LiveStatus.CONNECTING -> return "Connecting…"
        LiveStatus.FAILED -> if (online == true || offlineReason == null) return "Connection failed"
        else -> Unit
    }
    if (online == true) return "Online"
    if (offlineReason != null) return workspaceMacReason(name, offlineReason).detail
    val date = lastSeenAt?.let { runCatching { Instant.parse(it).toEpochMilli() }.getOrNull() }
    return if (date == null) "Offline" else "Offline · Last seen " +
        DateUtils.getRelativeTimeSpanString(date, System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS)
}

@Composable
private fun DeviceDirectory(open: (String) -> Unit) {
    val demo = LocalDemo.current
    val identity = LocalIdentity.current
    val prefs = settingsPrefs()
    val scope = rememberCoroutineScope()
    val live = LocalLive.current
    val statuses by live.status.collectAsState()
    val macs by live.macs.collectAsState()
    var devices by remember { mutableStateOf<List<IdentityDevice>?>(null) }
    var reload by remember { mutableIntStateOf(0) }
    var loadError by remember { mutableStateOf<String?>(null) }
    var removing by remember { mutableStateOf(false) }
    var pending by remember { mutableStateOf<IdentityDevice?>(null) }
    var resetPhone by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var editing by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(demo, reload) {
        loadError = null
        try {
            devices = if (demo) demoSettingsMacs(prefs).map { it.asSettingsDevice() } else identity.devices()
        } catch (e: IdentityError) {
            loadError = e.message
        }
    }
    val computers = devices.orEmpty().filter { it.kind == "mac" }
    val phones = devices.orEmpty().filter { it.kind == "phone" }
    val names = remember(devices) { deviceLabels(computers) + deviceLabels(phones) }
    val showMenus = BuildConfig.DEBUG && prefs.getBoolean("longPressMenusAvailable", false)
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
        TextButton(enabled = !removing, onClick = { reload++ }) { Text("Refresh") }
        TextButton(enabled = !removing, onClick = { editing = !editing }) { Text(if (editing) "Done" else "Edit") }
    }
    if (removing) LinearProgressIndicator(Modifier.fillMaxWidth())
    SettingsGroup("Macs", if (demo) null else "Removed Macs can return when you sign in again.") {
        if (loadError != null) RetryRow(loadError.orEmpty()) { reload++ }
        else if (devices == null) SettingsItem("Loading…")
        else if (computers.isEmpty()) SettingsItem(stringResource(R.string.ios_settings_mobile_devices_empty))
        computers.forEach { device ->
            key(device.id) {
                val current = macs.firstOrNull { it.id in device.ids }
                val row = if (current != null && !demo) device.copy(
                    online = current.online, lastSeenAt = current.lastSeen ?: device.lastSeenAt,
                    offlineReason = if (current.online) null else current.offlineReason ?: device.offlineReason,
                ) else device
                DeviceActionRow(
                    names[device.id] ?: device.name, row.settingsSubtitle(if (demo) null else statuses[device.id]),
                    device, !removing, editing, showMenus,
                    remove = { pending = device },
                    reconnect = if (demo) null else live::refresh,
                )
            }
        }
        if (!demo) {
            ScannerItems()
            SettingsItem("Pair a Mac") { open("pair") }
        }
    }
    if (phones.isNotEmpty()) SettingsGroup("Phones", "Remove this phone with the button below.") {
        phones.forEach { device ->
            key(device.id) {
                DeviceActionRow(
                    names[device.id] ?: device.name, device.settingsSubtitle(null), device,
                    !device.isThisDevice && !removing, editing, showMenus, remove = { pending = device },
                )
            }
        }
    }
    if (!demo) SettingsGroup(footer = "Removal resets Mac approval. Signing out keeps it.") {
        SettingsItem(
            "Remove This Phone from My Macs", destructive = true,
            onClick = if (removing) null else ({ resetPhone = true }),
        )
    }
    pending?.takeUnless { it.isThisDevice }?.let { device ->
        ConfirmRemoval(
            "Remove " + (names[device.id] ?: device.name) + "?",
            when {
                demo -> "Removes this Mac from the demo on this phone only."
                device.kind == "phone" -> "Stops notifications until it signs in again. To revoke access, remove it from each Mac too."
                else -> "Removes this Mac from your account and disconnects it. Older versions of cmux may register it again."
            }, "Remove", dismiss = { pending = null },
        ) {
            if (pending == device && !removing) {
                pending = null
                removing = true
                scope.launch {
                    try {
                        if (demo) {
                            val removed = prefs.getStringSet("removedDemoMacs", emptySet()).orEmpty()
                            prefs.edit().putStringSet("removedDemoMacs", removed + device.id).apply()
                        } else {
                            for (id in device.ids) identity.unpair(id)
                        }
                        devices = devices?.filterNot { it.id == device.id }
                        if (!demo) live.refresh()
                    } catch (e: IdentityError) {
                        error = e.message
                        reload++
                    } finally {
                        removing = false
                    }
                }
            }
        }
    }
    if (resetPhone && !demo) ConfirmRemoval(
        "Remove this phone from your Macs?",
        "Your Macs must approve this phone again. You stay signed in.", "Remove",
        dismiss = { resetPhone = false },
    ) {
        if (resetPhone && !removing) {
            resetPhone = false
            removing = true
            scope.launch {
                try {
                    identity.removeThisPhoneFromMacs()
                    reload++
                } catch (e: IdentityError) {
                    error = e.message
                } finally {
                    removing = false
                }
            }
        }
    }
    ErrorNotice(error) { error = null }
}

@OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
private fun DeviceActionRow(
    label: String, status: String, device: IdentityDevice, removable: Boolean, editing: Boolean,
    menus: Boolean, remove: () -> Unit, reconnect: (() -> Unit)? = null,
) {
    var actions by remember { mutableStateOf(false) }
    var menu by remember { mutableStateOf(false) }
    val colors = MaterialTheme.colorScheme
    val gesture = if (!removable) Modifier else Modifier.pointerInput(device.id) {
        var drag = 0f
        detectHorizontalDragGestures(
            onDragStart = { drag = 0f },
            onHorizontalDrag = { change, dx -> drag += dx; change.consume() },
            onDragEnd = {
                if (drag < -36.dp.toPx()) actions = true
                if (drag > 24.dp.toPx()) actions = false
            },
        )
    }.combinedClickable(
        onClick = { actions = !actions },
        onLongClick = if (menus) ({ menu = true }) else null,
    ).semantics {
        customActions = listOf(CustomAccessibilityAction("Remove $label") { remove(); true })
    }
    Column(Modifier.fillMaxWidth().testTag("settings.device." + device.id)) {
        Row(
            Modifier.fillMaxWidth().then(gesture).padding(horizontal = 20.dp, vertical = 12.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Icon(if (device.kind == "mac") Icons.Default.LaptopMac else Icons.Default.PhoneAndroid, null, tint = colors.onSurface)
            Column(Modifier.weight(1f)) {
                Text(label, fontSize = 17.sp, color = colors.onSurface)
                Text(status, fontSize = 13.sp, color = colors.onSurfaceVariant)
            }
            if (removable && (editing || actions)) IconButton(onClick = remove) {
                Icon(Icons.Default.Delete, "Remove $label", tint = colors.error)
            }
        }
        if (actions && reconnect != null && !editing && removable) {
            TextButton(onClick = { actions = false; reconnect() }, modifier = Modifier.padding(start = 12.dp)) {
                Text("Reconnect")
            }
        }
        DropdownMenu(menu && removable, onDismissRequest = { menu = false }) {
            DropdownMenuItem(
                text = { Text(if (device.kind == "mac") "Remove Mac" else "Remove phone", color = colors.error) },
                onClick = { menu = false; remove() },
            )
        }
    }
}

@Composable
private fun ScannerItems() {
    val context = LocalContext.current
    var scanning by remember { mutableStateOf(false) }
    var manual by remember { mutableStateOf(false) }
    var invite by remember { mutableStateOf<IdentityInvite?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    val unavailable = "The camera scanner is unavailable. Enter the machine invite code instead."
    val invalid = "That’s not a machine invite. Open Pair Another Machine on your Mac."
    SettingsItem(
        if (scanning) "Scanning…" else "Scan QR on your Mac",
        onClick = if (scanning) null else ({
            scanning = true
            try {
                val options = GmsBarcodeScannerOptions.Builder().setBarcodeFormats(Barcode.FORMAT_QR_CODE).build()
                GmsBarcodeScanning.getClient(context, options).startScan().addOnCompleteListener { task ->
                    scanning = false
                    when {
                        task.isCanceled -> Unit
                        !task.isSuccessful -> error = unavailable
                        else -> {
                            invite = task.result?.rawValue?.let { IdentityInvite.from(it) }
                            if (invite == null) error = invalid
                        }
                    }
                }
            } catch (_: RuntimeException) {
                scanning = false
                error = unavailable
            }
        }),
    )
    SettingsItem("Enter machine invite code") { manual = true }
    if (manual) {
        var input by remember { mutableStateOf("") }
        var failed by remember { mutableStateOf(false) }
        AlertDialog(
            properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
            onDismissRequest = { manual = false }, title = { Text("Pair Another Machine") },
            text = {
                OutlinedTextField(
                    input, { input = it.take(4096); failed = false }, singleLine = true,
                    label = { Text("Invite code or link") },
                    visualTransformation = PasswordVisualTransformation(),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                    isError = failed, supportingText = { if (failed) Text(invalid) },
                )
            },
            confirmButton = {
                TextButton(enabled = input.isNotBlank(), onClick = {
                    invite = IdentityInvite.from(input)
                    failed = invite == null
                    if (!failed) manual = false
                }) { Text("Continue") }
            },
            dismissButton = { TextButton(onClick = { manual = false }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
        )
    }
    invite?.let { MachineInviteDialog(it) { invite = null } }
    ErrorNotice(error) { error = null }
}

@Composable
private fun ChoiceRow(title: String, selected: Boolean, description: String? = null, select: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Row(
        Modifier.fillMaxWidth().selectable(selected, role = Role.RadioButton, onClick = select)
            .heightIn(min = 52.dp).padding(horizontal = 20.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Column(Modifier.weight(1f)) {
            Text(title, color = colors.onSurface, fontSize = 17.sp)
            if (description != null) Text(description, color = colors.onSurfaceVariant, fontSize = 13.sp, lineHeight = 17.sp)
        }
        if (selected) Icon(Icons.Default.Check, null, tint = colors.primary)
    }
}

@Composable
private fun ConnectionPreferences(scene: String?) {
    val prefs = settingsPrefs()
    val demo = LocalDemo.current
    val live = LocalLive.current
    val identity = LocalIdentity.current
    val macs by live.macs.collectAsState()
    val statuses by live.status.collectAsState()
    val webRTC = BuildConfig.DEBUG && prefs.getString("devswitch.features.webrtcTransport", "off") == "on"
    val mode = prefs.getString("transport", "builtin")
    var expanded by rememberSaveable { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val context = LocalContext.current

    // A transport switch takes effect on active links, not just on next launch.
    DisposableEffect(live, demo, prefs) {
        val keys = setOf("tailscaleFallback", "relayOnly", "blockUDP")
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (!demo && key != null && key in keys) live.refresh()
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    LaunchedEffect(webRTC) {
        if (!webRTC && mode == "webrtc") prefs.edit().putString("transport", "builtin").apply()
    }
    SettingsGroup(footer = "Switching reconnects to your Macs.") {
        ChoiceRow("Built-in (recommended)", mode == "builtin") {
            prefs.edit().putString("transport", "builtin").apply()
        }
        if (webRTC) ChoiceRow("WebRTC only", mode == "webrtc") {
            prefs.edit().putString("transport", "webrtc").apply()
        }
        ChoiceRow(
            "Tailscale only", mode == "tailscale",
            "Use your tailnet through the Tailscale app. The built-in connection stays off.",
        ) { prefs.edit().putString("transport", "tailscale").apply() }
    }
    if (mode == "tailscale") {
        var connected by remember { mutableStateOf<Boolean?>(null) }
        LaunchedEffect(demo, scene) {
            if (demo) {
                connected = scene == "direct-tailnet"
                return@LaunchedEffect
            }
            while (true) {
                connected = withContext(Dispatchers.IO) { tailscaleConnected() }
                delay(2_000)
            }
        }
        SettingsGroup("Tailscale", "Each Mac must also be on your tailnet. Turn on fallback to use the built-in connection when a Mac is unreachable through Tailscale.") {
            SettingsItem("Tailscale", when (connected) { true -> "Connected"; false -> "Not connected"; null -> "Checking…" })
            if (connected == false) SettingsItem("Open Tailscale") {
                try {
                    val app = context.packageManager.getLaunchIntentForPackage("com.tailscale.ipn")
                    context.startActivity(app ?: Intent(Intent.ACTION_VIEW, Uri.parse("https://play.google.com/store/apps/details?id=com.tailscale.ipn")))
                } catch (_: ActivityNotFoundException) {
                    error = "Install Tailscale and connect it to your tailnet."
                }
            }
            SettingsToggle(stringResource(R.string.ios_settings_mobile_transport_tailscale_fallback), "tailscaleFallback")
        }
    }
    SettingsGroup(
        "Performance",
        "Auto sends repair data when a packet is lost. Always uses about two to three times the data on every network. Changes apply at the next connection.",
    ) {
        SettingsChoice("Ultra mode", "ultra", mapOf("off" to "Off", "auto" to "Auto", "always" to "Always"), "auto")
        SettingsToggle("Align keepalives", "alignKeepalives", detail = "Send keepalives together every 10 seconds so the radio wakes once.")
        SettingsToggle("Agent CLI Screen Changes", "agentCLIHybrid", detail = "Send only the parts of an agent terminal that changed, up to 10 times per second.")
    }
    SettingsGroup(if (BuildConfig.DEBUG) "Developer" else null) {
        SettingsItem("Connection details", if (expanded) "Hide" else "Show") { expanded = !expanded }
        if (expanded) {
            val active = macs.filter { statuses[it.id] == LiveStatus.CONNECTED }
            if (active.isEmpty()) SettingsItem("No active connections.")
            active.forEach { mac ->
                val path = when (if (demo) null else identity.linkPath(mac.id)) {
                    "DIRECT" -> "Direct"
                    "TURN" -> "Relay"
                    "TURN_TLS" -> "Relay over TLS"
                    "HTTPS_RELAY" -> "HTTPS relay"
                    else -> "No active path"
                }
                SettingsItem(mac.name, path)
            }
        }
        if (BuildConfig.DEBUG) {
            SettingsToggle("Relay only", "relayOnly")
            SettingsToggle("Block UDP", "blockUDP")
            SettingsToggle("Relay via cmux (HTTPS) only", "forceRelay")
            SettingsToggle("Proxy only", "proxyOnly")
            SettingsToggle("Drop WireGuard", "dropWireGuard")
            SettingsToggle("Browser video on channel", "browserVideoOnChannel")
        }
    }
    SettingsConnectionStatus(scene)
    ErrorNotice(error) { error = null }
}

internal data class DemoOffer(
    val plan: String, val monthly: String, val yearly: String, val equivalent: String,
    val features: List<String>,
) {
    fun amount(annual: Boolean) = "$" + if (annual) yearly else monthly
    fun unit(annual: Boolean) = if (annual) "year" else "month"
    fun price(annual: Boolean) = amount(annual) + " / " + unit(annual)
    fun charge(annual: Boolean) = amount(annual) + " a " + unit(annual) + ". Renews automatically until cancelled."
}

internal val demoOffers = listOf(
    DemoOffer("Go", "14.99", "143.90", "11.99", listOf("1 Cloud VM", "2 vCPUs and 4 GB RAM", "40 VM-hours a month")),
    DemoOffer("Pro", "74.99", "719.90", "59.99", listOf("Up to 5 Cloud VMs", "Sharing 20 vCPUs and 40 GB RAM")),
    DemoOffer("Max", "299.99", "2,879.90", "239.99", listOf("Up to 5 Cloud VMs", "Sharing 80 vCPUs and 160 GB RAM")),
)
// Go is still visible in the iOS Settings demo. It was retired from first-run setup.
internal val demoSetupOffers = demoOffers.filter { it.plan != "Go" }

internal enum class DemoBillingScene(val route: String, val label: String, val message: String? = null) {
    Free("free", "Free"),
    Monthly("monthly", "Monthly"),
    Pro("pro", "Pro subscription"),
    Web("stripe", "Web subscription", "You subscribe on the web."),
    Team("team", "Team", "Your team admin manages billing for this account."),
    Ineligible("ineligible", "Ineligible", "Plans can’t be bought in the app for this account."),
    Unavailable("unavailable", "No products", "Plans aren’t available in the app right now."),
    Loading("loading", "Loading account"),
    LoadFailed("load-failed", "Offline", "Couldn’t reach cmux. Check your connection and try again."),
    SignedOut("signed-out", "Signed out", "Sign in to cmux to manage your plan."),
    OffersLoading("offers-loading", "Loading plans"),
    OffersFailed("offers-failed", "Offers failed", "The store couldn’t load these plans. Try again."),
    Purchasing("purchasing", "Purchasing", "Completing your purchase"),
    Pending("pending", "Pending", "Your purchase is waiting for approval. Your plan updates when it is approved."),
    AwaitingServer("awaiting-server", "Awaiting confirmation",
        "Purchase complete. Your plan updates as soon as cmux confirms it. You don’t need to buy again."),
    Completed("completed", "Purchased"),
    Error("error", "Purchase failed", "The store couldn’t complete the request. Try again."),
    Restoring("restoring", "Restoring", "Restoring purchases"),
    Restored("restored", "Restored", "Your purchases were restored."),
    NoPurchases("no-purchases", "No purchases", "No active subscription was found."),
    RestoreError("restore-error", "Restore failed", "Couldn’t restore purchases. Check your connection and try again."),
    Mismatch("mismatch", "Account mismatch", "This subscription belongs to another cmux account. Sign in with that account to use it."),
    NotAllowed("not-allowed", "Purchases disabled", "Purchases are turned off on this device."),
    Unverified("unverified", "Unverified", "The store couldn’t verify this purchase."),
    Rejected("rejected", "Rejected", "cmux can’t apply this purchase to your account. Contact cmux support for help."),
    ServerError("server-error", "Server error", "cmux couldn’t confirm this right now. Try again later.");

    companion object {
        fun parse(route: String?) = entries.firstOrNull { it.route == route } ?: Free
    }
}

/** Only debug demo data. Never creates a store client, receipt or live account entitlement. */
internal data class DemoBillingState(
    val scene: DemoBillingScene,
    val plan: String = when (scene) {
        DemoBillingScene.Pro, DemoBillingScene.Web, DemoBillingScene.Completed, DemoBillingScene.Restored -> "Pro"
        else -> "Free"
    },
    val activeYearly: Boolean? = if (scene == DemoBillingScene.Completed || scene == DemoBillingScene.Restored) true else null,
) : java.io.Serializable {
    val failed get() = scene == DemoBillingScene.LoadFailed || scene == DemoBillingScene.SignedOut
    val loaded get() = scene != DemoBillingScene.Loading && !failed
    val blocked get() = scene == DemoBillingScene.Web || scene == DemoBillingScene.Team || scene == DemoBillingScene.Ineligible
    val skipSetup get() = failed || blocked || plan != "Free" || scene == DemoBillingScene.Unavailable
    val offers get() = loaded && !blocked && scene !in listOf(
        DemoBillingScene.OffersLoading, DemoBillingScene.OffersFailed, DemoBillingScene.Unavailable,
    )
    val busy get() = scene == DemoBillingScene.Purchasing || scene == DemoBillingScene.Restoring
    val waiting get() = scene == DemoBillingScene.Pending || scene == DemoBillingScene.AwaitingServer
    val boughtInApp get() = plan != "Free" && !blocked
    val message get() = if (scene == DemoBillingScene.Completed) "You’re on $plan now." else scene.message
    fun isCurrent(offer: DemoOffer, annual: Boolean) =
        boughtInApp && offer.plan == plan && (activeYearly == null || activeYearly == annual)
    fun canBuy(offer: DemoOffer, annual: Boolean) = offers && !busy && !waiting && !isCurrent(offer, annual)
    fun purchase(offer: DemoOffer, annual: Boolean) = when {
        !canBuy(offer, annual) -> this
        else -> DemoBillingState(DemoBillingScene.Completed, offer.plan, annual)
    }
    fun restore() = when {
        !loaded || blocked || !offers || waiting || busy -> this
        boughtInApp -> copy(scene = DemoBillingScene.Restored)
        else -> copy(scene = DemoBillingScene.NoPurchases)
    }
}

private const val DEMO_BILLING_TERMS = "https://cmux.com/terms-of-service"
private const val DEMO_BILLING_PRIVACY = "https://cmux.com/privacy-policy"
private const val DEMO_RENEWAL = "Demo only. No payment is taken. Subscriptions renew automatically each month or year at the price shown until cancelled. Manage or cancel a subscription in your store account."

@Composable
internal fun SetupDemoPlans(next: () -> Unit, scene: String? = null) {
    val direct = scene == "onboarding-plans" || scene?.startsWith("onboarding-plans-") == true
    if (!BuildConfig.DEBUG || !LocalDemo.current || (!direct && !settingsPrefs().getBoolean("billingDemo", false))) {
        LaunchedEffect(Unit) { next() }
        return
    }
    DemoPlans(if (direct) scene?.substringAfter("onboarding-plans-", "free") else null, next)
}

@Composable
private fun DemoPlans(scene: String?, next: (() -> Unit)? = null) {
    if (!BuildConfig.DEBUG || !LocalDemo.current) return
    val prefs = settingsPrefs()
    val setup = next != null
    var state by rememberSaveable(scene) {
        val saved = prefs.getString("demoPlan", "Free")
        val offer = demoOffers.find { it.plan.equals(saved, ignoreCase = true) }
        val active = if (prefs.contains("demoActiveYearly")) prefs.getBoolean("demoActiveYearly", false) else null
        mutableStateOf(if (scene == null && offer != null) DemoBillingState(DemoBillingScene.Pro, offer.plan, active)
            else DemoBillingState(DemoBillingScene.parse(scene)))
    }
    var annual by rememberSaveable(scene) { mutableStateOf(scene != "monthly" && scene != "max-monthly") }
    var tier by rememberSaveable(scene) { mutableStateOf(if (scene == "max" || scene == "max-monthly") "Max" else "Pro") }
    var confirming by rememberSaveable { mutableStateOf<String?>(null) }
    var restoreResult by rememberSaveable { mutableStateOf<String?>(null) }
    var details by rememberSaveable { mutableStateOf<String?>(null) }
    fun restore() {
        if (state.busy || !state.loaded) return
        val result = state.restore()
        if (setup || state == result) {
            restoreResult = if (result.scene == DemoBillingScene.Restored) result.message
                else "No active subscription was found."
        }
        state = result
    }
    if (setup) {
        if (state.skipSetup) {
            LaunchedEffect(Unit) { next?.invoke() }
            return
        }
        SetupPlansBody(
            state, demoSetupOffers.first { it.plan == tier }, annual,
            pickTier = { tier = it }, setPeriod = { annual = it },
            buy = { confirming = tier }, restore = ::restore, leave = { next?.invoke() },
        )
    } else {
        SettingsPlansBody(state, annual, setPeriod = { annual = it }, buy = { confirming = it },
            restore = ::restore, manage = { details = it },
            preview = { choice ->
                state = DemoBillingState(choice)
                annual = choice != DemoBillingScene.Monthly
                if (scene == null && choice == DemoBillingScene.Free) {
                    prefs.edit().remove("demoPlan").remove("demoActiveYearly").apply()
                }
            })
    }
    demoOffers.firstOrNull { it.plan == confirming }?.let { offer ->
        AlertDialog(
            onDismissRequest = { confirming = null },
            title = { Text("Preview cmux " + offer.plan + "?") },
            text = { Text(offer.charge(annual) + "\n\nThis demo won’t charge your account.") },
            dismissButton = { TextButton(onClick = { confirming = null }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
            confirmButton = {
                TextButton(onClick = {
                    confirming = null
                    if (state.canBuy(offer, annual)) {
                        state = state.purchase(offer, annual)
                        // A named screenshot scene must not affect another scene or the next normal demo.
                        if (scene == null) prefs.edit().putString("demoPlan", offer.plan)
                            .putBoolean("demoActiveYearly", annual).apply()
                    }
                }) { Text("Simulate purchase") }
            },
        )
    }
    details?.let { action ->
        AlertDialog(
            onDismissRequest = { details = null },
            title = { Text(action) },
            text = { Text("cmux " + state.plan + "\n\nThis preview has no store account. No request will be sent.") },
            confirmButton = { TextButton(onClick = { details = null }) { Text("Done") } },
        )
    }
    ErrorNotice(restoreResult) { restoreResult = null }
}

@Composable
private fun BillingSegments(
    tag: String, options: List<String>, selected: String, enabled: Boolean, pick: (String) -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val shape = RoundedCornerShape(12.dp)
    Row(
        Modifier.fillMaxWidth().testTag(tag).clip(shape).background(colors.onSurface.copy(alpha = .08f))
            .padding(3.dp).selectableGroup(),
    ) {
        options.forEach { label ->
            val current = label == selected
            Box(
                Modifier.weight(1f).clip(RoundedCornerShape(9.dp))
                    .background(if (current) colors.settingsCard else Color.Transparent)
                    .selectable(current, enabled = enabled, role = Role.RadioButton) { pick(label) }
                    .heightIn(min = 42.dp).padding(horizontal = 6.dp, vertical = 6.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(label, color = colors.onSurface, fontWeight = if (current) FontWeight.SemiBold else FontWeight.Normal)
            }
        }
    }
}

@OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
private fun BillingStatus(text: String, busy: Boolean, tag: String) {
    val result = remember { BringIntoViewRequester() }
    if (tag == "BillingResult") LaunchedEffect(text) {
        withFrameNanos { }
        result.bringIntoView()
    }
    Row(
        Modifier.fillMaxWidth().testTag(tag).bringIntoViewRequester(result)
            .padding(18.dp).semantics { liveRegion = LiveRegionMode.Polite },
        horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically,
    ) {
        if (busy) CmuxSpinner(Modifier.size(20.dp), strokeWidth = 2.dp, role = "button")
        Text(text, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun SettingsPlansBody(
    state: DemoBillingState, annual: Boolean, setPeriod: (Boolean) -> Unit,
    buy: (String) -> Unit, restore: () -> Unit, manage: (String) -> Unit, preview: (DemoBillingScene) -> Unit,
) {
    val source = when {
        state.boughtInApp -> "Billed through the store."
        state.scene == DemoBillingScene.Web -> "Billed on the web."
        else -> null
    }
    if (state.loaded) SettingsGroup(footer = source) {
        Box(Modifier.testTag("BillingCurrentPlan")) { SettingsItem("Current plan", state.plan) }
    }
    when {
        state.offers -> {
            BillingSegments("BillingPeriodPicker", listOf("Monthly", "Yearly"),
                if (annual) "Yearly" else "Monthly", !state.busy) { setPeriod(it == "Yearly") }
            demoOffers.forEach { offer ->
                val tag = offer.plan.lowercase()
                val colors = MaterialTheme.colorScheme
                SettingsGroup {
                    Column(Modifier.fillMaxWidth().padding(18.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        val large = LocalDensity.current.fontScale >= 1.3f
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                            Text(offer.plan, Modifier.weight(1f), fontWeight = FontWeight.SemiBold, fontSize = 17.sp)
                            if (!large) Text(offer.price(annual), Modifier.testTag("BillingOfferPrice.$tag"),
                                fontWeight = FontWeight.SemiBold, fontSize = 17.sp)
                        }
                        if (large) Text(offer.price(annual), Modifier.testTag("BillingOfferPrice.$tag"), fontWeight = FontWeight.SemiBold)
                        if (annual) Text("$" + offer.equivalent + " / month, billed yearly",
                            Modifier.testTag("BillingOfferMonthlyEquivalent.$tag"), color = colors.onSurfaceVariant, fontSize = 15.sp)
                        offer.features.forEach { feature ->
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                                Icon(Icons.Default.Check, null, Modifier.size(18.dp), tint = colors.onSurfaceVariant)
                                Text(feature, color = colors.onSurfaceVariant, fontSize = 15.sp)
                            }
                        }
                        Button(
                            onClick = { buy(offer.plan) }, enabled = state.canBuy(offer, annual),
                            modifier = Modifier.fillMaxWidth().testTag("BillingOfferBuy.$tag"),
                            shape = RoundedCornerShape(14.dp),
                        ) {
                            Text(when {
                                state.isCurrent(offer, annual) -> "Current Plan"
                                state.boughtInApp -> "Switch to This Plan"
                                else -> "Subscribe"
                            }, fontSize = 17.sp)
                        }
                    }
                }
            }
            state.message?.let { message ->
                SettingsGroup { BillingStatus(message, state.busy, "BillingResult") }
            }
        }
        state.blocked -> SettingsGroup { BillingStatus(state.message.orEmpty(), false, "BillingIneligible") }
        state.scene == DemoBillingScene.Loading || state.scene == DemoBillingScene.OffersLoading ->
            SettingsGroup { BillingStatus("Loading plans", true, if (state.loaded) "BillingOffersLoading" else "BillingLoading") }
        else -> SettingsGroup {
            BillingStatus(state.message.orEmpty(), false, if (state.loaded) "BillingOffersUnavailable" else "BillingLoadFailed")
            TextButton(onClick = { preview(DemoBillingScene.Free) }, modifier = Modifier.padding(horizontal = 10.dp)) {
                Text("Try Again")
            }
        }
    }
    if (state.loaded) SettingsGroup {
        TextButton(onClick = restore, enabled = !state.busy,
            modifier = Modifier.padding(horizontal = 10.dp).testTag("BillingRestore")) { Text("Restore Purchases") }
        if (state.boughtInApp) {
            TextButton(onClick = { manage("Manage Subscription") },
                modifier = Modifier.padding(horizontal = 10.dp).testTag("BillingManage")) { Text(stringResource(R.string.ios_settings_mobile_account_deleteappstore_manage)) }
            if (state.activeYearly != null) TextButton(onClick = { manage("Request a Refund") },
                modifier = Modifier.padding(horizontal = 10.dp).testTag("BillingRefund")) { Text("Request a Refund") }
        }
    }
    SettingsGroup(footer = DEMO_RENEWAL) {
        SettingsWebLink("Terms of Use", DEMO_BILLING_TERMS)
        SettingsWebLink("Privacy Policy", DEMO_BILLING_PRIVACY)
    }
    SettingsGroup("Demo", "Preview a billing state. No real subscription is created.") {
        var menu by remember { mutableStateOf(false) }
        Box {
            SettingsItem("Preview", state.scene.label) { menu = true }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                DemoBillingScene.entries.forEach { choice ->
                    DropdownMenuItem(
                        text = { Text(choice.label) },
                        leadingIcon = {
                            if (state.scene == choice) Icon(Icons.Default.Check, "Selected")
                            else Spacer(Modifier.size(24.dp))
                        },
                        onClick = { menu = false; preview(choice) },
                    )
                }
            }
        }
    }
}

@Composable
private fun DemoPeriodCard(
    offer: DemoOffer, annual: Boolean, chosen: Boolean, enabled: Boolean,
    modifier: Modifier = Modifier, select: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val shape = RoundedCornerShape(18.dp)
    val suffix = if (annual) "yearly" else "monthly"
    Column(
        modifier.clip(shape).background(colors.surface)
            .border(if (chosen) 2.dp else 1.dp, if (chosen) colors.onSurface else colors.outlineVariant, shape)
            .testTag("setup.plans.period.$suffix").selectable(chosen, enabled = enabled, role = Role.RadioButton, onClick = select)
            .padding(14.dp),
        verticalArrangement = Arrangement.spacedBy(5.dp),
    ) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(4.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Text(if (annual) "Yearly" else "Monthly", Modifier.weight(1f), color = colors.onSurfaceVariant,
                fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
            if (annual) Text("Save 20%", Modifier.background(colors.onSurface, CircleShape)
                .padding(horizontal = 7.dp, vertical = 2.dp), color = colors.surface, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
        }
        Text("$" + (if (annual) offer.equivalent else offer.monthly) + "/mo",
            color = colors.onSurface, fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
        Text(if (annual) offer.amount(true) + " a year" else "Billed monthly",
            color = colors.onSurfaceVariant, fontSize = 13.sp)
    }
}

@Composable
private fun SetupPlansBody(
    state: DemoBillingState, offer: DemoOffer, annual: Boolean, pickTier: (String) -> Unit, setPeriod: (Boolean) -> Unit,
    buy: () -> Unit, restore: () -> Unit, leave: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val context = LocalContext.current
    val largeText = LocalDensity.current.fontScale >= 1.3f
    fun link(destination: String) {
        try {
            context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(destination)))
        } catch (_: ActivityNotFoundException) {
            android.widget.Toast.makeText(context, "Install a browser to open this link.", android.widget.Toast.LENGTH_SHORT).show()
        }
    }
    val actions: @Composable () -> Unit = {
        Column(Modifier.fillMaxWidth().padding(vertical = 10.dp), horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            if (!state.offers || state.waiting) {
                Button(onClick = leave, modifier = Modifier.fillMaxWidth().heightIn(min = 54.dp).testTag("setup.plans.continue")) {
                    Text(if (state.waiting) "Continue" else "Continue with Free", fontSize = 17.sp)
                }
            } else {
                Button(
                    onClick = buy, enabled = state.canBuy(offer, annual),
                    modifier = Modifier.fillMaxWidth().heightIn(min = 54.dp).testTag("setup.plans.subscribe"),
                ) {
                    if (state.scene == DemoBillingScene.Purchasing) CmuxSpinner(Modifier.size(22.dp), strokeWidth = 2.dp, role = "button")
                    else Text("Subscribe to " + offer.plan, fontSize = 17.sp)
                }
                Text(offer.charge(annual), Modifier.testTag("setup.plans.charge"), textAlign = TextAlign.Center,
                    fontSize = 13.sp, color = colors.onSurfaceVariant)
            }
        }
    }
    BoxWithConstraints(Modifier.widthIn(max = 560.dp).fillMaxSize().padding(horizontal = 20.dp)) {
        val compact = largeText || maxHeight < 420.dp
        val stack = largeText || maxWidth < 340.dp
        Column(Modifier.fillMaxSize()) {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                Text("Demo", color = colors.onSurfaceVariant, fontSize = 13.sp)
                TextButton(onClick = leave, modifier = Modifier.testTag("setup.plans.free")) {
                    Text(if (state.scene == DemoBillingScene.Purchasing) "End preview" else "Not now")
                }
            }
            Column(
                Modifier.weight(1f).fillMaxWidth().testTag("setup.plans").verticalScroll(rememberScrollState())
                    .padding(top = 8.dp, bottom = 16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Text("Keep agents running with your Mac closed", Modifier.semantics { heading() }, fontSize = 30.sp,
                    lineHeight = 35.sp, color = colors.onBackground, fontWeight = FontWeight.Bold)
                Text("Your agents move to Cloud VMs, and you start and steer them from here.", color = colors.onSurfaceVariant)
                Spacer(Modifier.height(4.dp))
                when {
                    state.offers -> {
                        BillingSegments("setup.plans.tier", demoSetupOffers.map { it.plan }, offer.plan, !state.busy, pickTier)
                        if (stack) {
                            Column(Modifier.selectableGroup(), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                                DemoPeriodCard(offer, true, annual, !state.busy, Modifier.fillMaxWidth()) { setPeriod(true) }
                                DemoPeriodCard(offer, false, !annual, !state.busy, Modifier.fillMaxWidth()) { setPeriod(false) }
                            }
                        } else {
                            Row(Modifier.fillMaxWidth().selectableGroup(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                DemoPeriodCard(offer, true, annual, !state.busy, Modifier.weight(1f)) { setPeriod(true) }
                                DemoPeriodCard(offer, false, !annual, !state.busy, Modifier.weight(1f)) { setPeriod(false) }
                            }
                        }
                        Text(offer.features.joinToString(" · "), Modifier.testTag("setup.plans.features"),
                            color = colors.onSurfaceVariant, fontSize = 14.sp)
                        state.message?.let { BillingStatus(it, state.busy, "setup.plans.status") }
                    }
                    state.scene == DemoBillingScene.OffersFailed -> BillingStatus(
                        "Plans didn’t load. Tap Not now to start on Free. You can pick a plan later in Settings.",
                        false, "setup.plans.failed",
                    )
                    else -> BillingStatus("Loading plans", true, "setup.plans.loading")
                }
                if (compact) actions()
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.Center) {
                    TextButton(restore, enabled = state.loaded && !state.busy, modifier = Modifier.testTag("setup.plans.restore")) {
                        Text("Restore")
                    }
                    TextButton({ link(DEMO_BILLING_TERMS) }) { Text("Terms") }
                    TextButton({ link(DEMO_BILLING_PRIVACY) }) { Text("Privacy") }
                }
                Text(DEMO_RENEWAL, Modifier.fillMaxWidth(), color = colors.onSurfaceVariant, fontSize = 13.sp,
                    lineHeight = 18.sp, textAlign = TextAlign.Center)
            }
            if (!compact) actions()
        }
    }
}

private val folderModes = linkedMapOf(
    "allow" to "Allow",
    "askFirst" to "Ask First",
    "deny" to "Don’t Allow",
)

/** Resolve the phone-side folder scope. Missing Allow All is the T99 default-on state.
 * The old `ask` value was the pre-T99 Default choice. It follows the new default when
 * Allow All was never persisted, and remains Ask First when an old explicit Allow All
 * value existed. */
internal fun settingsFolderMode(
    id: String?, ownChoice: String?, all: Boolean, allWasSaved: Boolean = false,
): String = when {
    id.isNullOrBlank() -> "deny"
    ownChoice == "ask" -> if (!allWasSaved && all) "allow" else "askFirst"
    ownChoice != null && ownChoice in folderModes -> ownChoice
    ownChoice != null -> "deny"
    all -> "allow"
    else -> "askFirst"
}

/** Whether a saved per-Mac value is an effective own choice. The pre-T99 `ask` value
 * was only an own Ask First choice when Allow All had previously been persisted. */
internal fun settingsFolderHasOwnChoice(ownChoice: String?, all: Boolean, allWasSaved: Boolean): Boolean =
    ownChoice != null && !(ownChoice == "ask" && !allWasSaved && all)

@Composable
private fun MacFolderPreferences() {
    val prefs = settingsPrefs()
    val identity = LocalIdentity.current
    val demo = LocalDemo.current
    val live = LocalLive.current
    val all = prefs.getBoolean("folderAllowAll", true)
    var macs by remember { mutableStateOf<List<IdentityMac>?>(null) }
    var retry by remember { mutableIntStateOf(0) }
    var shown by remember { mutableStateOf<IdentityMac?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    val scope = rememberCoroutineScope()
    var pending by remember { mutableStateOf<Set<String>>(emptySet()) }
    var failed by remember { mutableStateOf<Set<String>>(emptySet()) }
    fun own(id: String) = prefs.getString("folderAccess.$id", null)
    fun mode(id: String) = settingsFolderMode(
        id, own(id), prefs.getBoolean("folderAllowAll", true), prefs.contains("folderAllowAll"),
    )
    fun hasOwn(id: String) = settingsFolderHasOwnChoice(own(id), all, prefs.contains("folderAllowAll"))
    fun revoke(id: String) {
        if (demo || id in pending || mode(id) == "allow") return
        pending = pending + id
        failed = failed - id
        scope.launch {
            try {
                if (!identity.isPaired(id)) throw IdentityError("Connect to this Mac.")
                val denied = kotlinx.coroutines.withTimeoutOrNull(20_000) {
                    val channel = live.channel("folders", JSONObject().put("op", "revoke"), macId = id)
                    try {
                        val data = java.io.ByteArrayOutputStream()
                        while (true) {
                            val bytes = channel.recv() ?: break
                            if (bytes.size > 64 * 1024 - data.size()) throw IdentityError("Invalid response.")
                            data.write(bytes)
                        }
                        JSONObject(data.toString("UTF-8")).opt("granted") == false
                    } finally {
                        channel.close()
                    }
                }
                if (denied != true) failed = failed + id
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (_: Exception) {
                failed = failed + id
            } finally {
                pending = pending - id
            }
        }
    }
    LaunchedEffect(demo, retry) {
        error = null
        try {
            macs = if (demo) demoSettingsMacs(prefs) else identity.macs()
        } catch (e: IdentityError) {
            error = e.message
        }
    }
    SettingsGroup(footer = "Macs without their own choice will show their folders on this phone without asking.") {
        Row(
            Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text("Allow All Macs", Modifier.weight(1f), fontSize = 17.sp, color = MaterialTheme.colorScheme.onSurface)
            Switch(all, enabled = macs != null, onCheckedChange = { enabled ->
                (if (enabled) prefs.edit().remove("folderAllowAll")
                else prefs.edit().putBoolean("folderAllowAll", false)).apply()
                if (!enabled) macs.orEmpty().filterNot { hasOwn(it.id) }.forEach { revoke(it.id) }
            })
        }
    }
    val names = remember(macs) { deviceLabels(macs.orEmpty().map { it.asSettingsDevice() }) }
    SettingsGroup(
        "Macs",
        "On each Mac, turn on Let iPhones Browse Folders in cmux Settings > Mobile. The Mac can still refuse access.",
    ) {
        when {
            error != null -> RetryRow(error.orEmpty()) { retry++ }
            macs?.isEmpty() == true -> SettingsItem("No Macs.")
            else -> macs.orEmpty().forEach { mac ->
                val choice = mode(mac.id)
                SettingsItem(names[mac.id] ?: mac.name, folderModes[choice]) { shown = mac }
                if (mac.id in failed && choice != "allow") {
                    RetryRow("This phone stopped browsing. The Mac hasn’t confirmed revocation.") { revoke(mac.id) }
                }
            }
        }
    }
    shown?.let { mac ->
        AlertDialog(
            onDismissRequest = { shown = null },
            title = { Text(names[mac.id] ?: mac.name) },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState())) {
                    Text("Folders on This Phone", fontWeight = FontWeight.SemiBold)
                    folderModes.forEach { (value, label) ->
                        val detail = when (value) {
                            "allow" -> "Browse any folder cmux can open on this Mac."
                            "deny" -> "Only open workspaces and recent folders."
                            else -> "Show a note the first time you browse this Mac’s folders."
                        }
                        ChoiceRow(label, mode(mac.id) == value, detail) {
                            val before = mode(mac.id)
                            prefs.edit().putString("folderAccess." + mac.id, value).apply()
                            if (before == "allow" && value != "allow") revoke(mac.id)
                            if (value == "allow") failed = failed - mac.id
                        }
                    }
                }
            },
            confirmButton = { TextButton(onClick = { shown = null }) { Text("Done") } },
        )
    }
}
