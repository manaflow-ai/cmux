package dev.cmux.android

import android.widget.Toast
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeoutOrNull

/** CloudGate.swift has no active Cloud entry point. Keep dormant screens available
 * to the explicit demo gallery, entirely separate from a signed-in account. */
@Composable
internal fun ChiefRoute(start: String, menu: () -> Unit, open: (String) -> Unit) {
    val demo = LocalDemo.current
    val live = LocalLive.current
    val identity = LocalIdentity.current
    val prefs = LocalPrefs.current
    val source = workspaceSource()
    val focused by live.macId.collectAsState()
    val mac = if (demo) null else focused
    var link by rememberSaveable(start, demo) {
        mutableStateOf(start.substringAfter(':', "").takeIf {
            it.isNotBlank() && start.substringBefore(':') in setOf("conversation", "chief")
        })
    }
    key(live, identity, source, source.team, demo, mac) {
        val directory = rememberChiefDirectory(start, mac)
        val inbox = if (demo) {
            val scope = rememberCoroutineScope()
            val fixture = if (start == "chief-turn-failed" && chiefDarkMode) "chief-turn-failed-dark" else start
            remember(fixture) { ChiefInbox(ChiefSession(true, fixture, focused, null, live, identity, prefs, scope)) }
        } else LocalChiefInbox.current
        CompositionLocalProvider(LocalChiefDirectory provides directory, LocalChiefInbox provides inbox) {
            ChiefDestinations(start, menu, open, link) { link = null }
        }
    }
}

@Composable
private fun ChiefDestinations(
    start: String, menu: () -> Unit, open: (String) -> Unit, link: String?, consumed: () -> Unit,
) {
    val demo = LocalDemo.current
    val inbox = requireNotNull(LocalChiefDirectory.current).inbox
    val primary = LocalChiefInbox.current?.session
    val history = rememberSaveableStateHolder()
    var scene by rememberSaveable(start, demo) {
        mutableStateOf(when {
            start == "home" || !demo && start.startsWith("chief-home") -> "chief"
            start.startsWith("chief:") || start.startsWith("conversation:") -> "chief"
            else -> start
        })
    }
    var conversation by rememberSaveable(start, demo) { mutableStateOf<String?>(null) }
    var title by rememberSaveable(start, demo) { mutableStateOf("Chief") }
    if (link != null) {
        val context = LocalContext.current
        val latest by rememberUpdatedState(inbox)
        val session by rememberUpdatedState(primary)
        LaunchedEffect(link) {
            // A cold launch can receive its link before the focused Mac or
            // its first inbox window. Match NotificationRouter's ten seconds.
            val known = withTimeoutOrNull(10_000L) {
                snapshotFlow {
                    session?.conversationId == link || latest.rows.any { it.id == link }
                }.first { it }
            }
            if (known == true) {
                val other = chiefDestination(latest.rows, link, session?.conversationId)
                conversation = other?.id
                title = other?.title ?: "Chief"
            } else {
                Toast.makeText(context, "Couldn't find that link on your Macs.", Toast.LENGTH_LONG).show()
            }
            consumed()
        }
    }
    var draft by remember { mutableStateOf("") }
    val immersive = LocalImmersive.current
    val nested = conversation != null || scene.startsWith("chief-call") || scene.startsWith("chief-computer") ||
        scene.startsWith("chief-compose") || scene.startsWith("chief-cloud")
    DisposableEffect(immersive, nested) {
        immersive(nested)
        onDispose { immersive(false) }
    }
    val back: () -> Unit = { scene = "chief" }
    val returnToRoot: () -> Unit = {
        conversation = null
        title = "Chief"
        scene = "chief"
        consumed()
    }
    val forwardToNewMessage: (ChiefForwardDraft) -> Unit = { forwarded ->
        if (forwarded.canForward) {
            conversation = null
            title = "Chief"
            draft = forwarded.text
            scene = "chief-compose-forward"
            consumed()
        }
    }
    val navigate: (String) -> Unit = { destination ->
        when {
            destination.startsWith("conversation:") -> {
                val target = chiefDestination(inbox.rows, destination.substringAfter(':'), primary?.conversationId)
                conversation = target?.id
                title = target?.title ?: "Chief"
                scene = "chief"
                consumed()
            }
            destination.startsWith("chief") -> { consumed(); scene = destination }
            else -> open(destination)
        }
    }
    val canLeave = scene != "chief" || conversation != null
    val backSwipeState = rememberComposerBackSwipeState()
    val leave: () -> Unit = {
        if (scene != "chief") back() else returnToRoot()
    }
    ComposerBackSwipeHandler(backSwipeState, enabled = canLeave, onBack = leave)
    Box(Modifier.composerBackSwipeSurface(backSwipeState).fillMaxSize().testTag("chief.page")) {
        when {
            isCloudGallery(BuildConfig.DEBUG, demo, scene) -> ChiefCloudRoute(scene, back, navigate)
            demo && scene.startsWith("chief-home") || scene.startsWith("chief-compose") -> {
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
                }, initialDraft = draft)
            }
            BuildConfig.DEBUG && (scene.startsWith("chief-call") || demo && scene.startsWith("chief-computer")) ->
                ChiefCallRoute(scene, back, navigate, conversation, title)
            else -> key(conversation, demo) {
                if (conversation == null) {
                    history.SaveableStateProvider("primary") {
                        ChiefConversation(scene, null, title, draft, menu, navigate, onForward = forwardToNewMessage)
                    }
                } else {
                    ChiefConversation(scene, conversation, title, draft, returnToRoot, navigate, onForward = forwardToNewMessage)
                }
                SideEffect { draft = "" }
            }
        }
    }
}
