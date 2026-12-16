package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.ime
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable

/** CloudGate.swift has no active Cloud entry point. Keep dormant screens available
 * to the explicit demo gallery, entirely separate from a signed-in account. */
@Composable
internal fun ChiefRoute(start: String, menu: () -> Unit, open: (String) -> Unit) {
    val demo = LocalDemo.current
    var scene by rememberSaveable(start, demo) {
        mutableStateOf(when {
            start == "home" -> "chief-home"
            start.startsWith("chief:") || start.startsWith("conversation:") -> "chief"
            else -> start
        })
    }
    var conversation by rememberSaveable(start, demo) {
        mutableStateOf(start.substringAfter(':', "").takeIf { it.isNotBlank() && start.substringBefore(':') in setOf("conversation", "chief") })
    }
    var title by rememberSaveable(start, demo) { mutableStateOf("Chief") }
    var draft by remember { mutableStateOf("") }
    val immersive = LocalImmersive.current
    val keyboardOpen = WindowInsets.ime.getBottom(LocalDensity.current) > 0
    // An already-open keyboard covers the tab bar during a failed turn.
    // Keep that layout through a retry until the user dismisses the keyboard.
    val failure = LocalChiefInbox.current?.session?.rows?.lastOrNull()?.failedTurn != null
    var failureWithKeyboard by remember(keyboardOpen, scene) { mutableStateOf(false) }
    LaunchedEffect(keyboardOpen, scene, failure) {
        if (keyboardOpen && (failure || demo && scene == "chief-turn-failed")) failureWithKeyboard = true
    }
    val nested = failureWithKeyboard || conversation != null || scene.startsWith("chief-call") || scene.startsWith("chief-computer") ||
        scene.startsWith("chief-compose") || scene.startsWith("chief-cloud")
    DisposableEffect(immersive, nested) {
        immersive(nested)
        onDispose { immersive(false) }
    }
    val back: () -> Unit = { scene = "chief" }
    val navigate: (String) -> Unit = { if (it.startsWith("chief")) scene = it else open(it) }
    BackHandler(scene != "chief" || conversation != null) {
        if (scene != "chief") back() else {
            conversation = null
            title = "Chief"
            scene = "chief-home"
        }
    }
    when {
        isCloudGallery(BuildConfig.DEBUG, demo, scene) -> ChiefCloudRoute(scene, back, navigate)
        scene.startsWith("chief-home") || scene.startsWith("chief-compose") -> {
            ChiefHomeRoute(scene, menu, { id, name, text ->
                if (id.startsWith("agent:")) open(id)
                else {
                    conversation = id.ifBlank { null }
                    draft = text
                    title = name.ifBlank { "Chief" }
                    back()
                }
            }, back, navigate, { id, name ->
                conversation = id.ifBlank { null }
                title = name.ifBlank { "Chief" }
            })
        }
        BuildConfig.DEBUG && (scene.startsWith("chief-call") || demo && scene.startsWith("chief-computer")) ->
            ChiefCallRoute(scene, back, navigate, conversation, title)
        else -> key(conversation, demo) {
            val leading = if (conversation == null) menu else ({
                conversation = null
                title = "Chief"
                scene = "chief-home"
            })
            ChiefConversation(scene, conversation, title, draft, leading, navigate)
            SideEffect { draft = "" }
        }
    }
}
