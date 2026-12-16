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
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.dp
import androidx.core.view.WindowCompat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal val LocalOnSignOut = staticCompositionLocalOf<() -> Unit> { error("Missing sign out handler") }
internal val LocalDemo = staticCompositionLocalOf { false }
internal val LocalLaunchPrefs = staticCompositionLocalOf<SharedPreferences> { error("Missing launch preferences") }
internal val LocalPrefs = staticCompositionLocalOf<SharedPreferences> { error("Missing preferences") }
internal val LocalIdentity = staticCompositionLocalOf<IdentityService> { error("Missing identity service") }

class MainActivity : ComponentActivity() {
    private val preferences by lazy { getSharedPreferences("cmux", Context.MODE_PRIVATE) }
    private val identity by lazy { IdentityService(applicationContext) }
    private var locked by mutableStateOf(true)
    private var incoming by mutableStateOf<Uri?>(null)
    private var scene by mutableStateOf<String?>(null)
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
            if (locked) {
                Surface(Modifier.fillMaxSize(), color = Color.Black) {
                    Box(contentAlignment = Alignment.Center) {
                        Button(onClick = ::authenticate) { Text("Unlock cmux") }
                    }
                }
            } else {
                CompositionLocalProvider(LocalIdentity provides identity) {
                    key(sequence) {
                        AppRoot(scene, look, preferences, incoming, consume = { incoming = null })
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
        if (challenge != null) unlock.launch(challenge)
        else if (!guard.isDeviceSecure) locked = false
    }

    override fun onStop() {
        if (preferences.getBoolean("lock", false)) locked = true
        super.onStop()
    }

    override fun onDestroy() {
        preferences.unregisterOnSharedPreferenceChangeListener(privacy)
        super.onDestroy()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        receive(intent)
    }

    private fun receive(input: Intent) {
        if (input.action == Intent.ACTION_VIEW) {
            incoming = input.data
            // A provider code or single-use invite must never be restored on recreation.
            setIntent(Intent(Intent.ACTION_MAIN))
        } else {
            val selectedDemo = if (BuildConfig.DEBUG && preferences.getBoolean("developer.mock", false)) {
                preferences.getString("developer.demo", "chief")
            } else null
            scene = demoScene(BuildConfig.DEBUG, input.getStringExtra("screen") ?: selectedDemo)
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
    incoming: Uri?,
    consume: () -> Unit,
) {
    val identity = LocalIdentity.current
    val view = LocalView.current
    val context = view.context
    var demo by rememberSaveable { mutableStateOf(scene != null) }
    var reviewAccount by rememberSaveable { mutableStateOf(false) }
    var entry by rememberSaveable { mutableStateOf(scene ?: "loading") }
    var linkSequence by remember { mutableIntStateOf(0) }
    var pendingLink by remember { mutableStateOf<String?>(null) }
    var invite by remember { mutableStateOf<Uri?>(null) }
    var authError by remember { mutableStateOf<String?>(null) }
    val scope = rememberCoroutineScope()
    val prefs = remember(demo) {
        if (demo) context.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE) else preferences
    }
    var appearance by remember(prefs) { mutableStateOf(look ?: prefs.getString("appearance", "system")) }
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

    LaunchedEffect(demo) {
        if (!demo) {
            try {
                entry = if (identity.accountEmail() != null) {
                    if (identity.isReviewDemo()) {
                        reviewAccount = true
                        demo = true
                        if (preferences.getBoolean("setupFinished", false)) "chief" else "setup"
                    } else if (!prefs.getBoolean("setupFinished", false)) {
                        "setup"
                    } else pendingLink ?: prefs.getString("tab", "chief") ?: "chief"
                } else "welcome"
            } catch (e: IdentityError) {
                entry = "welcome"
                authError = e.message
            }
        }
    }
    LaunchedEffect(incoming, entry == "loading") {
        val uri = incoming ?: return@LaunchedEffect
        if (entry == "loading") return@LaunchedEffect
        try {
            when {
                BuildConfig.DEBUG && uri.scheme == "cmux-dev" && uri.host == "switch" -> {
                    applyDevSwitchLink(uri, prefs)
                }
                uri.scheme == "stack-auth-mobile-oauth-url" -> {
                    if (!demo && identity.acceptCallback(uri)) {
                        reviewAccount = identity.isReviewDemo()
                        demo = reviewAccount
                        entry = "setup"
                    }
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
        } finally {
            consume()
        }
    }
    val clearSession: () -> Unit = {
        clearFeedArtifactCopies(context)
        clearFeedNotifications(context)
        prefs.edit().clear().apply()
        if (reviewAccount) preferences.edit().clear().apply()
        if (demo && !reviewAccount) preferences.edit().remove("developer.mock").apply()
        reviewAccount = false
        pendingLink = null
        invite = null
        entry = "welcome"
        demo = false
    }
    val expired by identity.sessionExpired.collectAsState()
    LaunchedEffect(expired, demo) {
        if (expired && !demo) clearSession()
    }
    CompositionLocalProvider(
        LocalPrefs provides prefs,
        LocalLaunchPrefs provides preferences,
        LocalDemo provides demo,
        LocalOnSignOut provides clearSession,
    ) {
        MaterialTheme(colorScheme = palette) {
            Box(Modifier.fillMaxSize().background(palette.background).navigationBarsPadding().imePadding()) {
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
                                    if (!demo && identity.isReviewDemo()) {
                                        reviewAccount = true
                                        demo = true
                                        entry = "setup"
                                        return@launch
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
                    else -> LiveProvider {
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
                    }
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
