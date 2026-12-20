package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.*
import androidx.compose.ui.platform.*
import androidx.compose.ui.text.*
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.*
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.compose.LocalLifecycleOwner

@Composable
internal fun ChiefConversation(
    scene: String,
    selected: String?,
    title: String,
    initialDraft: String,
    menu: () -> Unit,
    open: (String) -> Unit,
    composition: ChiefHomeComposition? = null,
    onForward: (ChiefForwardDraft) -> Unit = {},
) {
    val demo = LocalDemo.current
    val live = LocalLive.current
    val mac by live.macId.collectAsState()
    val account = LocalIdentity.current
    val prefs = LocalPrefs.current
    val sampleScene = if (demo && scene == "chief-turn-failed" && chiefDarkMode) "chief-turn-failed-dark" else scene
    key(if (demo) null else mac, selected, demo) {
        val scope = rememberCoroutineScope()
        val inbox = LocalChiefInbox.current?.takeIf { selected == null && it.session.demo == demo && it.session.macId == mac }
        val directory = LocalChiefDirectory.current
        val session = inbox?.session ?: remember {
            val agentId = directory?.inbox?.rows?.firstOrNull { it.id == selected }?.agentId
            ChiefSession(demo, sampleScene, mac, selected, live, account, prefs, scope, agentId)
        }
        var reconnect by remember { mutableIntStateOf(0) }
        if (inbox == null) LaunchedEffect(session, reconnect) { session.listen() }
        ChiefThread(
            scene, session, title, initialDraft, menu, open,
            reconnect = { if (demo) session.retryDemo() else if (inbox != null) inbox.reconnect() else reconnect++ },
            composition = composition,
            onForward = onForward,
        )
    }
}

internal val chiefDarkMode @Composable get() = MaterialTheme.colorScheme.background.luminance() < .5f
internal val chiefCapsule @Composable get() = if (chiefDarkMode) Color(0xff222224) else Color(0xfff5f5f7)

// Keep DEX register pressure local to each component. In particular, do not
// inline the transcript, menus and editor into a single composable method.
@Composable
internal fun ChiefThread(
    scene: String, session: ChiefSession, title: String, initialDraft: String,
    menu: () -> Unit, open: (String) -> Unit, reconnect: () -> Unit,
    composition: ChiefHomeComposition? = null,
    onForward: (ChiefForwardDraft) -> Unit = {},
) {
    val ui = rememberChiefThreadState(scene, session, initialDraft, composition, onForward)
    val embedded = composition?.embedded == true
    val submit = rememberChiefSubmit(ui, composition)
    ChiefThreadLifecycle(ui, embedded)
    var focusAfterInfo by remember(ui) { mutableStateOf(false) }
    if (ui.settings) {
        ChiefInfoPage(ui.session, title, close = { ui.settings = false }, open = open,
            message = { ui.settings = false; focusAfterInfo = true },
            mock = BuildConfig.DEBUG && session.demo && scene == "chief-info")
        return
    }
    LaunchedEffect(focusAfterInfo) {
        if (focusAfterInfo) {
            ui.focus.requestFocus()
            focusAfterInfo = false
        }
    }
    ChiefThreadInput(ui, scene, initialDraft, composition == null)

    Column(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background)
        .then(if (composition == null) Modifier.statusBarsPadding() else Modifier)) {
        Box(Modifier.fillMaxWidth().weight(1f)) {
            // HomeNewMessage keeps the page blank for a conversation already
            // on screen. Its message box sends through the same primary session.
            if (!embedded || composition?.primary != true) {
                ChiefTranscriptPane(ui, title, embedded, menu, open, reconnect, composition?.primary)
            }
        }
        if (ui.selecting) {
            ChiefSelectionToolbar(
                count = ui.selectedIDs.size,
                canForward = ui.selectionDraft.canForward,
                blockedReason = ui.selectionDraft.blockedReason,
                onDelete = ui::requestDeleteSelection,
                onForward = ui::forwardSelection,
                onCancel = ui::cancelSelection,
            )
        } else ChiefComposer(ui, title, embedded, open, submit)
    }
    ChiefThreadSheets(ui, title, open, submit)
    BackHandler(ui.selecting) { ui.cancelSelection() }
}

@Composable
private fun ChiefThreadLifecycle(ui: ChiefThreadState, embedded: Boolean) {
    val session = ui.session
    val newest = session.rows.lastOrNull()
    val atEnd = ui.atEnd
    val context = LocalContext.current
    val lifecycle = (context as? LifecycleOwner)?.lifecycle
    DisposableEffect(lifecycle, session, embedded) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) session.visible = true
            if (event == Lifecycle.Event.ON_PAUSE) session.visible = false
        }
        if (!embedded) lifecycle?.addObserver(observer)
        onDispose {
            session.visible = false
            lifecycle?.removeObserver(observer)
        }
    }
    LaunchedEffect(newest?.seq, atEnd, session.visible, embedded, session.hasNewer, ui.reply) {
        // The backing list can still be at the bottom while a different thread covers it.
        if (!embedded && ui.reply == null && !session.hasNewer && atEnd && session.visible && newest?.mine == false) {
            newest.seq?.let(session::read)
        }
    }
    LaunchedEffect(session.visible, ui.translations) {
        if (session.visible) ui.translations.refreshTranslationCapabilities()
    }
    LaunchedEffect(ui.draft.text, session.canSend, session.visible) {
        if (session.canSend) session.noteEditing(session.visible && ui.draft.text.isNotBlank())
    }
    DisposableEffect(session) { onDispose { session.noteEditing(false) } }
}

@Composable
private fun ChiefThreadInput(ui: ChiefThreadState, scene: String, initialDraft: String, standalone: Boolean) {
    val session = ui.session
    val demo = session.demo
    val focus = ui.focus
    val workspaces = workspaceSource()
    LaunchedEffect(workspaces, workspaces.preferredMac, session.macId) {
        if (standalone && (demo || session.macId != null && workspaces.preferredMac == session.macId)) {
            workspaces.takeChiefDraft("chief")?.let { mention ->
                val text = if (ui.draft.text.isBlank()) mention else ui.draft.text + "\n" + mention
                ui.draft = TextFieldValue(text, TextRange(text.length))
                focus.requestFocus()
            }
        }
    }
    val keyboard = LocalSoftwareKeyboardController.current
    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner, ui) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME && ui.editorFocused) {
                ui.focus.requestFocus()
                keyboard?.show()
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }
    LaunchedEffect(ui.reply, ui.selecting) {
        if (ui.reply != null && !ui.selecting) {
            focus.requestFocus()
            keyboard?.show()
        }
    }
    LaunchedEffect(Unit) {
        if (initialDraft.isNotEmpty() || demo && scene in setOf("chief-keyboard", "chief-typing", "chief-turn-failed")) {
            focus.requestFocus()
            keyboard?.show()
        }
    }
    if (demo && scene == "chief-media") ChiefDraftMediaDemo { ui.file = it }
    if (demo && scene == "chief-media-multiple") ChiefDraftMediaMultiDemo {
        ui.attachments.value = it
        ui.file = it.firstOrNull()
    }
    ChiefFilePicker(ui.pickingFile) { uri ->
        ui.pickingFile = false
        if (uri != null) {
            ui.attachments.value = listOf(uri)
            ui.file = uri
        }
    }
    ChiefMediaPickerMultiple(ui.picking, limit = 10) { uris ->
        ui.picking = false
        if (uris.isNotEmpty()) {
            ui.attachments.value = uris.distinct()
            ui.file = uris.first()
        }
    }
}

@Composable
internal fun ChiefCircle(label: String, icon: androidx.compose.ui.graphics.vector.ImageVector,
                        click: () -> Unit, modifier: Modifier = Modifier, diameter: Dp = 44.dp) {
    val colors = MaterialTheme.colorScheme
    IconButton(click, modifier.size(diameter).clip(CircleShape).background(chiefCapsule.copy(alpha = .92f))
        .border(.5.dp, colors.onBackground.copy(alpha = .14f), CircleShape)) {
        Icon(icon, label, tint = colors.onBackground, modifier = Modifier.size(if (label == "Add") 28.dp else 23.dp))
    }
}
