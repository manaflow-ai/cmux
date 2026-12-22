package dev.cmux.android

import androidx.compose.ui.res.stringResource
import android.Manifest
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedContent
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay

// Camera, photo picker, microphone and biometric prompts belong to the feature
// that uses each one. As on iOS, setup never asks for those upfront.
private enum class SetupPermission(
    val label: String,
    val icon: ImageVector,
    val reason: String,
    val details: String,
) {
    FOLDERS(
        "All folders on your Macs", Icons.Outlined.Folder,
        "Browse and open any folder cmux can open on your Macs, without asking for each Mac.",
        "Your phone can only access folders cmux can open. Each Mac can turn this off in cmux Settings › Mobile.",
    ),
    ALERTS(
        "Notifications", Icons.Outlined.Notifications,
        "Know when an agent needs you or finishes, without opening cmux.",
        "A request to approve, a finished task, a word from Chief. You can change this in Android notification settings.",
    ),
    LAN(
        "Local network", Icons.Outlined.Wifi,
        "Reach a Mac on the same Wi-Fi directly, for a faster, private link.",
        "On this version of Android, network access is included with the app.",
    ),
    SIGN_INS(
        "Sign-ins from Macs", Icons.Outlined.ManageAccounts,
        "Pages your Macs open here arrive signed in, with the Mac browser’s sign-in.",
        "This applies to each of your current Macs. A new Mac asks first. Each Mac must also enable sharing cookies and site data.",
    ),
}

private fun Context.alertsEnabled(): Boolean =
    (Build.VERSION.SDK_INT < 33 ||
        checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) &&
        getSystemService(NotificationManager::class.java)?.areNotificationsEnabled() == true

@Composable
internal fun OnboardingPermissionStep(start: String, next: () -> Unit) {
    val context = LocalContext.current
    val prefs = LocalPrefs.current
    val demo = LocalDemo.current
    val identity = LocalIdentity.current
    val standalone = start == "notifications"
    val minimal = start == "permissions-minimal"
    val cards = start == "permissions-cards"
    var customizing by rememberSaveable(start) { mutableStateOf(false) }
    val recommended = start == "permissions-recommended" && !customizing
    var folders by rememberSaveable { mutableStateOf(prefs.getBoolean("folderAllowAll", true)) }
    var macIds by rememberSaveable { mutableStateOf<ArrayList<String>?>(null) }
    // Only write sign-in choices when deliberately changed, preserving mixed
    // ask/deny/allow choices and never granting access to a future Mac.
    var signInChoice by rememberSaveable { mutableStateOf<Boolean?>(null) }
    val signIns = signInChoice ?: (macIds.orEmpty().isNotEmpty() && macIds.orEmpty().all {
        prefs.getString("browserSignIns.$it", "ask") == "allow"
    })
    var asked by rememberSaveable { mutableStateOf(!demo && prefs.getBoolean("askedNotifications", false)) }
    var alerts by rememberSaveable { mutableStateOf(!demo && context.alertsEnabled()) }
    var requesting by rememberSaveable { mutableStateOf(false) }
    var finished by remember { mutableStateOf(false) }
    var card by rememberSaveable { mutableIntStateOf(0) }
    var showDemoPrompt by rememberSaveable { mutableStateOf(false) }
    var settingsUnavailable by remember { mutableStateOf(false) }
    val askOnCard = rememberSaveable { !alerts && !asked }
    val colors = MaterialTheme.colorScheme
    val latestNext by rememberUpdatedState(next)

    LaunchedEffect(identity, demo) {
        if (!standalone && !minimal && macIds == null) {
            macIds = try {
                (if (demo) demoSettingsMacs(prefs) else identity.macs()).mapTo(arrayListOf()) { it.id }
            } catch (_: IdentityError) {
                arrayListOf()
            }
        }
    }
    fun finish(write: Boolean) {
        if (finished) return
        finished = true
        if (write) {
            val changes = if (folders) prefs.edit().remove("folderAllowAll") else prefs.edit().putBoolean("folderAllowAll", false)
            signInChoice?.let { allow ->
                for (id in macIds.orEmpty()) {
                    val key = "browserSignIns.$id"
                    if (allow || prefs.getString(key, "ask") == "allow") {
                        changes.putString(key, if (allow) "allow" else "ask")
                    }
                }
            }
            changes.apply()
        }
        latestNext()
    }

    fun answer(enabled: Boolean) {
        if (finished) return
        alerts = enabled
        asked = true
        requesting = false
        prefs.edit().putBoolean("askedNotifications", true).apply()
        when {
            cards -> card++
            recommended -> finish(true)
            standalone && !enabled -> finish(false)
        }
    }
    val prompt = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
        answer(it && context.alertsEnabled())
    }
    val settings = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        answer(context.alertsEnabled())
    }
    fun ask() {
        if (requesting || finished) return
        requesting = true
        when {
            demo -> showDemoPrompt = true
            Build.VERSION.SDK_INT >= 33 && !asked && !alerts -> prompt.launch(Manifest.permission.POST_NOTIFICATIONS)
            else -> {
                val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                try {
                    settings.launch(intent)
                } catch (_: android.content.ActivityNotFoundException) {
                    requesting = false
                    settingsUnavailable = true
                }
            }
        }
    }
    if (showDemoPrompt) {
        AlertDialog(
            onDismissRequest = { showDemoPrompt = false; requesting = false },
            title = { Text("Preview notifications") },
            text = { Text("Try the notification step in the demo. Your Android settings will stay the same.") },
            confirmButton = { TextButton({ showDemoPrompt = false; answer(true) }) { Text("Turn on in demo") } },
            dismissButton = { TextButton({ showDemoPrompt = false; answer(false) }) { Text("Not now") } },
        )
    }
    if (settingsUnavailable) {
        AlertDialog(
            onDismissRequest = { settingsUnavailable = false },
            title = { Text("Couldn’t open settings") },
            text = { Text("Open Android Settings and choose Notifications, then cmux.") },
            confirmButton = { TextButton({ settingsUnavailable = false }) { Text("OK") } },
        )
    }

    if (standalone) {
        LaunchedEffect(alerts) {
            if (alerts) {
                // Briefly show the system's answer before the next setup page.
                delay(800)
                finish(false)
            }
        }
        NotificationPrimer(alerts, requesting, ::ask, skip = { finish(false) })
        return
    }

    val choices = buildList {
        add(SetupPermission.FOLDERS)
        if (!minimal) {
            if (!cards || askOnCard) add(SetupPermission.ALERTS)
            // API 35 grants normal network access at install. Show its
            // status, with no fictitious runtime toggle or permission prompt.
            if (!cards) add(SetupPermission.LAN)
            if (!recommended && !macIds.isNullOrEmpty()) add(SetupPermission.SIGN_INS)
        }
    }
    if (cards) {
        if (macIds == null) {
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CmuxSpinner(role = "page") }
            return
        }
        if (card >= choices.size) {
            LaunchedEffect(Unit) { finish(true) }
            return
        }
        val shownCard = card
        PermissionCard(choices, card, requesting, skip = { finish(true) }) { enable ->
            if (card != shownCard || requesting || finished) return@PermissionCard
            when (choices.getOrNull(card)) {
                SetupPermission.FOLDERS -> folders = enable
                SetupPermission.SIGN_INS -> signInChoice = enable
                SetupPermission.ALERTS -> if (enable) {
                    ask()
                    return@PermissionCard
                }
                else -> Unit
            }
            card++
        }
        return
    }

    val title = when {
        minimal -> "cmux asks when it needs to"
        recommended -> "Recommended for cmux"
        else -> "Choose what cmux can do"
    }
    val intro = when {
        minimal -> "cmux asks for each permission the first time you use it. One thing you can turn on now:"
        recommended -> "Use Recommended turns on folder access and asks Android about notifications."
        else -> "Turn on what you want now. cmux asks for anything else when you need it."
    }
    PermissionLayout(actions = {
        if (recommended) {
            OnboardingButton("Use Recommended", busy = requesting) {
                folders = true
                if (!asked && !alerts) ask() else finish(true)
            }
        } else {
            OnboardingButton("Continue", enabled = !requesting) { finish(true) }
        }
        if (minimal || start == "permissions-recommended") {
            OnboardingButton(if (minimal) "Skip" else "Not Now", enabled = !requesting, primary = false) { finish(false) }
        }
    }) {
        Icon(Icons.Outlined.PanTool, null, Modifier.size(42.dp), tint = colors.onBackground)
        PermissionHeading(title)
        PermissionDetail(intro)
        Column(Modifier.fillMaxWidth().background(colors.surface, RoundedCornerShape(16.dp))) {
            choices.forEachIndexed { index, item ->
                if (index != 0) HorizontalDivider(Modifier.padding(start = 16.dp), color = colors.outlineVariant)
                val on = when (item) {
                    SetupPermission.FOLDERS -> folders
                    SetupPermission.ALERTS -> alerts
                    SetupPermission.LAN -> context.checkSelfPermission(Manifest.permission.INTERNET) ==
                        PackageManager.PERMISSION_GRANTED
                    SetupPermission.SIGN_INS -> signIns
                }
                val label = when {
                    item == SetupPermission.LAN -> if (on) "Included with the app on Android." else "Unavailable."
                    item == SetupPermission.ALERTS && alerts -> "On. Change this in Android notification settings."
                    item == SetupPermission.ALERTS && asked -> "Off. Tap to open Android notification settings."
                    else -> item.reason
                }
                PermissionRow(item, label, recommended, on, requesting) { enabled ->
                    when (item) {
                        SetupPermission.FOLDERS -> folders = enabled
                        SetupPermission.ALERTS -> ask()
                        SetupPermission.SIGN_INS -> signInChoice = enabled
                        SetupPermission.LAN -> Unit
                    }
                }
            }
        }
        if (recommended) {
            TextButton({ customizing = true }, enabled = !requesting) {
                Text("Customize…", color = colors.onBackground, fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
            }
        }
        PermissionDetail("You can change these in Settings.", small = true)
    }
}

@Composable
private fun PermissionLayout(
    actions: @Composable ColumnScope.() -> Unit,
    body: @Composable ColumnScope.() -> Unit,
) {
    BoxWithConstraints(Modifier.widthIn(max = 560.dp).fillMaxSize().padding(horizontal = 20.dp)) {
        Column(
            Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).heightIn(min = maxHeight),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Spacer(Modifier.weight(1f))
            Column(
                Modifier.fillMaxWidth().padding(vertical = 22.dp),
                horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp),
                content = body,
            )
            Spacer(Modifier.weight(1f))
            actions()
            Spacer(Modifier.height(16.dp))
        }
    }
}

@Composable
private fun NotificationPrimer(granted: Boolean, requesting: Boolean, ask: () -> Unit, skip: () -> Unit) {
    PermissionLayout(actions = {
        if (granted) {
            Text(
                "Notifications on", Modifier.semantics { liveRegion = LiveRegionMode.Polite }
                    .background(MaterialTheme.colorScheme.primary.copy(alpha = 0.15f), CircleShape)
                    .padding(horizontal = 24.dp, vertical = 14.dp),
                color = MaterialTheme.colorScheme.primary, fontWeight = FontWeight.SemiBold,
            )
        } else {
            OnboardingButton("Turn on notifications", busy = requesting, onClick = ask)
            OnboardingButton("Not now", primary = false, enabled = !requesting, onClick = skip)
        }
    }) {
        val dark = MaterialTheme.colorScheme.background.luminance() < .5f
        val shot = painterResource(if (dark) R.drawable.onboarding_pushes_dark else R.drawable.onboarding_pushes_light)
        Image(
            shot,
            "cmux notifications with an approval request, a finished task and a message from Chief",
            Modifier.widthIn(max = 340.dp).fillMaxWidth()
                .aspectRatio(shot.intrinsicSize.width / shot.intrinsicSize.height).clip(RoundedCornerShape(24.dp))
                .onboardingRise(0).testTag("setup.notifications.shot"),
        )
        PermissionHeading("See what needs you, as it happens")
        PermissionDetail("A request to approve, a finished task, a word from Chief. Reply from a notification without opening cmux.")
    }
}

@Composable
private fun PermissionHeading(text: String) {
    Text(text, Modifier.onboardingRise(1).semantics { heading() }, color = MaterialTheme.colorScheme.onBackground,
        fontWeight = FontWeight.SemiBold, fontSize = 28.sp, lineHeight = 34.sp, textAlign = TextAlign.Center)
}

@Composable
private fun PermissionDetail(text: String, small: Boolean = false) {
    Text(text, Modifier.widthIn(max = 360.dp).onboardingRise(2), color = MaterialTheme.colorScheme.onSurfaceVariant,
        fontSize = if (small) 13.sp else 16.sp, lineHeight = if (small) 18.sp else 22.sp, textAlign = TextAlign.Center)
}

@Composable
private fun PermissionRow(
    item: SetupPermission, line: String, recommended: Boolean, checked: Boolean,
    requesting: Boolean, set: (Boolean) -> Unit,
) {
    var expanded by rememberSaveable(item, recommended) { mutableStateOf(false) }
    val colors = MaterialTheme.colorScheme
    val modifier = if (recommended) Modifier.clickable { expanded = !expanded } else Modifier
    Column(Modifier.fillMaxWidth().then(modifier).padding(horizontal = 16.dp, vertical = 12.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            if (LocalDensity.current.fontScale < 1.5f) Icon(item.icon, null, tint = colors.onBackground)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                Text(item.label, color = colors.onBackground, fontSize = 17.sp, fontWeight = FontWeight.Medium)
                Text(line, color = colors.onSurfaceVariant, fontSize = 14.sp, lineHeight = 19.sp)
            }
            when {
                recommended -> Icon(
                    if (expanded) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore,
                    if (expanded) "Hide details" else "Show details", tint = colors.onSurfaceVariant,
                )
                item == SetupPermission.LAN -> Icon(
                    if (checked) Icons.Outlined.Check else Icons.Outlined.Close,
                    if (checked) stringResource(R.string.ios_voice_chieflive_value_on) else "Unavailable",
                    tint = colors.onSurfaceVariant,
                )
                else -> Switch(
                    checked, set, enabled = !requesting,
                    modifier = Modifier.semantics { contentDescription = item.label },
                )
            }
        }
        if (expanded) Text(item.details, Modifier.padding(top = 8.dp), color = colors.onSurfaceVariant, fontSize = 14.sp)
    }
}

@Composable
private fun PermissionCard(
    cards: List<SetupPermission>, index: Int, busy: Boolean, skip: () -> Unit, answer: (Boolean) -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val item = cards[index]
    PermissionLayout(actions = {
        OnboardingButton(if (item == SetupPermission.ALERTS) "Turn On…" else "Turn On", busy = busy) { answer(true) }
        OnboardingButton("Not Now", primary = false, enabled = !busy) { answer(false) }
    }) {
        TextButton(skip, enabled = !busy, modifier = Modifier.align(Alignment.End)) { Text("Skip") }
        Row(Modifier.semantics { contentDescription = "Step ${index + 1} of ${cards.size}" },
            horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            cards.indices.forEach {
                val fill = if (it == index) colors.onBackground else colors.outlineVariant
                Spacer(Modifier.size(if (it == index) 18.dp else 7.dp, 7.dp).background(fill, CircleShape))
            }
        }
        AnimatedContent(targetState = item, label = "Permission") { page ->
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Icon(page.icon, null, Modifier.size(46.dp), tint = colors.onBackground)
                PermissionHeading(page.label)
                Text(page.reason, color = colors.onBackground, textAlign = TextAlign.Center, fontSize = 17.sp)
                PermissionDetail(page.details)
            }
        }
    }
}
