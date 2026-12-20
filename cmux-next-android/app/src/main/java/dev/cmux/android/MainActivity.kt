package dev.cmux.android

import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.net.Uri
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.lifecycle.ViewModel
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.dp
import androidx.core.view.WindowCompat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal val LocalOnSignOut = staticCompositionLocalOf<() -> Unit> { error("Missing sign out handler") }
internal val LocalDemo = staticCompositionLocalOf { false }
internal val LocalLaunchPrefs = staticCompositionLocalOf<SharedPreferences> { error("Missing launch preferences") }
// Debug scene overrides affect the current window only. Settings reads the
// same selection so switching to an already stored choice also updates this window.
internal val LocalAppearanceSelection = staticCompositionLocalOf<androidx.compose.runtime.MutableState<String?>?> { null }
internal val LocalPrefs = staticCompositionLocalOf<SharedPreferences> { error("Missing preferences") }
internal val LocalIdentity = staticCompositionLocalOf<IdentityService> { error("Missing identity service") }

// These inputs can outlive recreation, but links must never be written to saved instance state.
internal class LaunchInputs : ViewModel() {
    var link by mutableStateOf<Uri?>(null)
    // One-shot notification decision capability consumed by MainActivity.
    // This is intentionally not saveable across recreation or sign-in.
    var feedAction by mutableStateOf<FeedActionLaunch?>(null)
    var authSequence by mutableIntStateOf(0)
}

class MainActivity : ComponentActivity() {
    private val preferences by lazy { getSharedPreferences("cmux", Context.MODE_PRIVATE) }
    private val identity by lazy { IdentityService(applicationContext) }
    private var locked by mutableStateOf(true)
    private val inputs by viewModels<LaunchInputs>()
    private var missingCredential by mutableStateOf(false)
    private var scene by mutableStateOf<String?>(null)
    private val demoRoutes by lazy {
        check(BuildConfig.DEBUG)
        val names = assets.open("scenes.json").bufferedReader().use { org.json.JSONArray(it.readText()) }
        (0 until names.length()).mapTo(mutableSetOf()) { names.getString(it) }
    }
    private var look by mutableStateOf<String?>(null)
    private var sequence by mutableIntStateOf(0)
    private val unlock = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        locked = it.resultCode != RESULT_OK
    }
    private val privacy = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == "lock" || key == null) updatePrivacy()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        LinkTransport.init(applicationContext)
        enableEdgeToEdge()
        preferences.registerOnSharedPreferenceChangeListener(privacy)
        updatePrivacy()
        receive(intent)
        setContent {
            val restored = rememberSaveableStateHolder()
            if (locked) {
                Surface(Modifier.fillMaxSize(), color = Color.Black) {
                    Box(contentAlignment = Alignment.Center) {
                        Column(horizontalAlignment = Alignment.CenterHorizontally) {
                            if (missingCredential) {
                                Text("Set up a screen lock in Android Settings, then unlock cmux.",
                                    color = Color.White, modifier = Modifier.padding(24.dp))
                            }
                            Button(onClick = ::authenticate) { Text("Unlock cmux") }
                            if (missingCredential) {
                                TextButton(onClick = {
                                    startActivity(Intent(android.provider.Settings.ACTION_SECURITY_SETTINGS))
                                }) { Text("Security settings") }
                            }
                        }
                    }
                }
            } else {
                CompositionLocalProvider(LocalIdentity provides identity) {
                    if (scene == null) {
                        restored.SaveableStateProvider("account") {
                            AppRoot(null, null, preferences, inputs)
                        }
                    } else key(sequence) {
                        AppRoot(scene, look, preferences, inputs)
                    }
                }
            }
        }
    }

    private fun updatePrivacy() {
        if (preferences.getBoolean("lock", false)) {
            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
            locked = false
        }
    }

    @Suppress("DEPRECATION")
    private fun authenticate() {
        val guard = getSystemService(KeyguardManager::class.java) ?: return
        // Supports the device passcode fallback on API 28 as well as biometrics.
        val challenge = guard.createConfirmDeviceCredentialIntent("Unlock cmux", null)
        missingCredential = challenge == null
        if (challenge != null) unlock.launch(challenge)
    }

    override fun onStop() {
        if (preferences.getBoolean("lock", false)) locked = true
        super.onStop()
    }

    override fun onDestroy() {
        preferences.unregisterOnSharedPreferenceChangeListener(privacy)
        super.onDestroy()
    }

    private fun capabilityScope(): String? = runCatching {
        val session = identity.vault.get("session") ?: return@runCatching null
        val owner = session.text("id") ?: return@runCatching null
        val sessionId = session.text("sessionId") ?: return@runCatching null
        val team = preferences.getString("activeTeam", null) ?: return@runCatching null
        "$owner|$sessionId|$team"
    }.getOrNull()

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        receive(intent)
    }

    private fun receive(input: Intent) {
        if (input.action == FEED_ACTION_FORWARD) {
            // The second nonce is accepted only for the account and active
            // team that issued the signed notification. A stale tap after
            // logout or team switching is consumed and discarded.
            inputs.feedAction = FeedActionCapability.consume(
                input.getStringExtra(FEED_ACTION_CAPABILITY), capabilityScope(),
            )
            setIntent(Intent(Intent.ACTION_MAIN))
        } else if (input.action == Intent.ACTION_VIEW) {
            val link = input.data
            if (link?.scheme == "stack-auth-mobile-oauth-url") {
                if (scene == null) {
                    identity.startCallback(link)
                    inputs.authSequence++
                }
            } else inputs.link = link
            // A provider code or single-use invite must never be restored on recreation.
            setIntent(Intent(Intent.ACTION_MAIN))
        } else {
            val selectedDemo = if (BuildConfig.DEBUG && preferences.getBoolean("developer.mock", false)) {
                preferences.getString("developer.demo", "chief")
            } else null
            val previous = scene
            val requested = if (input.hasExtra("screen")) input.getStringExtra("screen").orEmpty() else selectedDemo
            scene = demoEntry(BuildConfig.DEBUG, requested) { it in demoRoutes }
            setIntent(input)
            if (previous != scene) inputs.link = null
            look = if (scene != null) input.getStringExtra("appearance") else null
            if (scene != null) sequence++
        }
    }
}

@Composable
private fun AppRoot(
    scene: String?,
    look: String?,
    preferences: SharedPreferences,
    inputs: LaunchInputs,
) {
    val identity = LocalIdentity.current
    val view = LocalView.current
    val context = view.context
    val incoming = inputs.link
    val incomingAction = inputs.feedAction
    // Neither an authenticated shell nor the review account can be restored from a Bundle.
    var demo by remember { mutableStateOf(scene != null) }
    var reviewAccount by remember { mutableStateOf(false) }
    var entry by remember { mutableStateOf(scene ?: "loading") }
    var restoredEntry by rememberSaveable { mutableStateOf<String?>(null) }
    // A route belongs to this exact login and content mode. The irreversible
    // marker comes from the active preference lease, never a user-entered address.
    var restoredMarker by rememberSaveable { mutableStateOf<String?>(null) }
    var verifiedMarker by remember { mutableStateOf<String?>(null) }
    var accountPrefs by remember { mutableStateOf<SharedPreferences?>(null) }
    SideEffect {
        if (entry != "loading" && (!demo || reviewAccount)) {
            restoredEntry = entry
            restoredMarker = verifiedMarker
        }
    }
    var linkSequence by remember { mutableIntStateOf(0) }
    var pendingLink by rememberSaveable { mutableStateOf<String?>(null) }
    var invite by remember { mutableStateOf<Uri?>(null) }
    var authError by remember { mutableStateOf<String?>(null) }
    val scope = rememberCoroutineScope()
    val launchPrefs = accountPrefs ?: preferences
    val prefs = remember(demo, launchPrefs) {
        if (demo) context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE) else launchPrefs
    }
    if (BuildConfig.DEBUG) DeveloperSwitchCommands(prefs, demo)
    val selection = remember(prefs) { mutableStateOf(look ?: prefs.getString("appearance", "system")) }
    var appearance by selection
    var accent by remember(prefs) { mutableIntStateOf(prefs.getInt("accent", 0)) }
    DisposableEffect(prefs) {
        val updates = SharedPreferences.OnSharedPreferenceChangeListener { p, key ->
            if (key == null || key == "appearance") appearance = p.getString("appearance", "system")
            if (key == null || key == "accent") accent = p.getInt("accent", 0)
        }
        prefs.registerOnSharedPreferenceChangeListener(updates)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(updates) }
    }
    val dark = when (appearance) {
        "dark" -> true
        "light" -> false
        else -> isSystemInDarkTheme()
    }
    val resolved = settingsAccent(accent, dark)
    val primary = if (resolved != 0) Color(resolved) else if (dark) Color(0xff0a84ff) else Color(0xff007aff)
    val palette = if (dark) darkColorScheme(
        background = Color.Black, onBackground = Color.White, surface = Color(0xff1c1c1e),
        onSurface = Color.White, surfaceVariant = Color(0xff2c2c2e),
        onSurfaceVariant = Color(0xffa1a1a6), outlineVariant = Color(0xff38383a), primary = primary,
        onPrimary = if (resolved == 0) Color.White else Color.Black,
    ) else lightColorScheme(
        background = Color.White, onBackground = Color.Black, surface = Color(0xfff2f2f7),
        onSurface = Color.Black, surfaceVariant = Color(0xffe5e5ea),
        onSurfaceVariant = Color(0xff636366), outlineVariant = Color(0xffd1d1d6), primary = primary,
        onPrimary = Color.White,
    )
    SideEffect {
        val activity = context as? ComponentActivity
        if (activity != null) WindowCompat.getInsetsController(activity.window, view).apply {
            isAppearanceLightStatusBars = !dark
            isAppearanceLightNavigationBars = !dark
        }
    }

    // Both OTP and OAuth reach this point after the vault verifies the account.
    // A new sign-in may use that account's settings, never a saved workspace route.
    fun enterAccount(account: LaunchAccount?, signedIn: Boolean) {
        // Keep a capability only when this launch restored the same exact
        // account/team scope. A different login or team drops it.
        val active = account?.takeIf { it.current }
        val session = active?.session
        val saved = active?.preferences
        val scope = session?.let { owner ->
            saved?.getString("activeTeam", null)?.let { team ->
                listOf(owner.ownerId, owner.sessionId, team).joinToString("|")
            }
        }
        if (inputs.feedAction?.scope != scope) inputs.feedAction = null
        reviewAccount = session?.review == true
        demo = reviewAccount
        verifiedMarker = active?.restorationMarker
        accountPrefs = saved
        val destination = verifiedLaunchRoute(
            session, signedIn, saved?.getBoolean("setupFinished", false) == true,
            restoredMarker, restoredEntry, saved?.getString("tab", null), verifiedMarker,
        )
        if (signedIn && !isOnboarding(destination) && !demo) {
            entry = pendingLink ?: destination
            pendingLink = null
        } else entry = destination
    }

    if (BuildConfig.DEBUG) {
        DeveloperReviewCommands(identity, demo, entry != "loading", accountPrefs != null) {
            enterAccount(it, signedIn = true)
        }
    }

    LaunchedEffect(inputs.authSequence) {
        if (scene == null) {
            try {
                val signedIn = identity.awaitCallback()
                val account = identity.launchAccount()
                if (entry != "loading" && !signedIn && accountPrefs === account?.preferences) return@LaunchedEffect
                enterAccount(account, signedIn)
            } catch (e: IdentityError) {
                if (entry == "loading") entry = "welcome"
                authError = e.message
            }
        }
    }
    LaunchedEffect(incoming, incomingAction, entry == "loading") {
        incomingAction?.let { launch ->
            // A notification decision is accepted only in the currently
            // authenticated shell. Drop it while onboarding so a tap from an
            // older account cannot execute after a later sign-in.
            if (entry == "loading") return@LaunchedEffect
            inputs.feedAction = null
            if (isOnboarding(entry) || accountPrefs == null) return@LaunchedEffect
            val route = launch.answer?.let { "feed-answer-${it.index}-${launch.event}" }
                ?: "feed-action-${launch.action.name.lowercase()}-${launch.event}"
            linkSequence++
            entry = route
            return@LaunchedEffect
        }
        val uri = incoming ?: return@LaunchedEffect
        if (entry == "loading") return@LaunchedEffect
        try {
            when {
                BuildConfig.DEBUG && uri.scheme == "cmux-dev" && uri.host == "switch" -> {
                    applyDevSwitchLink(uri, prefs)
                }
                uri.scheme == "https" && uri.path == "/pair" -> invite = uri
                else -> withContext(Dispatchers.Default) { destinationForLink(uri) }?.let {
                    if (isOnboarding(entry)) pendingLink = it else {
                        linkSequence++
                        entry = it
                    }
                }
            }
        } catch (e: IdentityError) {
            authError = e.message
        }
        // Cancellation leaves this link pending. A newer delivery has its own effect.
        if (inputs.link === uri) inputs.link = null
    }
    val clearSession: () -> Unit = {
        if (demo && !reviewAccount) {
            prefs.edit().clear().apply()
            preferences.edit().remove("developer.mock").apply()
        }
        verifiedMarker = null
        accountPrefs = null
        restoredMarker = null
        restoredEntry = null
        reviewAccount = false
        pendingLink = null
        FeedActionCapability.invalidateAll()
        inputs.feedAction = null
        invite = null
        entry = "welcome"
        demo = false
    }
    val expired by identity.sessionExpired.collectAsState()
    LaunchedEffect(expired) {
        if (expired) FeedActionCapability.invalidateAll()
    }
    LaunchedEffect(expired, demo, entry == "loading") {
        if (expired && (!demo || reviewAccount) && entry != "loading") clearSession()
    }
    CompositionLocalProvider(
        LocalPrefs provides prefs,
        LocalAppearanceSelection provides selection,
        LocalLaunchPrefs provides launchPrefs,
        LocalDemo provides demo,
        LocalOnSignOut provides clearSession,
        // The root draws behind translucent controls. Set the same default
        // foreground that Surface would otherwise give their text and icons.
        LocalContentColor provides palette.onBackground,
    ) {
        MaterialTheme(colorScheme = palette) {
            if (FcmRuntime.enabled && !demo && accountPrefs != null && entry != "loading") {
                key(accountPrefs) { FcmAppRegistrationEffect() }
            }
            val root = if (BuildConfig.DEBUG && scene != null) Modifier.testTag("demo.entry.$entry") else Modifier
            Box(root.fillMaxSize().background(palette.background).navigationBarsPadding().imePadding()) {
                when {
                    entry == "loading" -> Image(
                        painterResource(R.drawable.launch_mark), "cmux", Modifier.align(Alignment.Center).width(70.dp),
                    )
                    isOnboarding(entry) -> OnboardingRoute(
                        entry,
                        reviewAccount = reviewAccount,
                        signedIn = {
                            scope.launch {
                                try {
                                    if (!demo || reviewAccount) {
                                        val account = identity.launchAccount()
                                        if (account == null || !account.current) {
                                            clearSession()
                                            return@launch
                                        }
                                        if (accountPrefs !== account.preferences) {
                                            enterAccount(account, signedIn = true)
                                            return@launch
                                        }
                                    }
                                    entry = if (entry == "pair-settings") "settings" else pendingLink ?: "chief"
                                    pendingLink = null
                                } catch (e: IdentityError) {
                                    authError = e.message
                                }
                            }
                        },
                        tryDemo = { if (BuildConfig.DEBUG) { demo = true; entry = "chief" } },
                    )
                    // A replacement login must also retire pending dialogs and drafts
                    // when it belongs to the same owner. The marker survives recreation.
                    else -> key(verifiedMarker, demo) { LiveProvider {
                        ParityShell(entry, linkSequence, exit = { route ->
                            when (route) {
                                "pair" -> entry = "pair-settings"
                                "signout" -> scope.launch {
                                    if (!demo || reviewAccount) {
                                        try {
                                            identity.signOut()
                                        } catch (e: IdentityError) {
                                            authError = e.message
                                            return@launch
                                        }
                                    }
                                    clearSession()
                                }
                                else -> entry = route
                            }
                        })
                    } }
                }
                if (BuildConfig.DEBUG) DeveloperMonitor()
                invite?.let { MachineInviteDialog(it) { invite = null } }
                authError?.let { message ->
                    AlertDialog(
                        onDismissRequest = { authError = null },
                        title = { Text("Sign-in failed") }, text = { Text(message) },
                        confirmButton = { TextButton(onClick = { authError = null }) { Text("OK") } },
                    )
                }
            }
        }
    }
}
