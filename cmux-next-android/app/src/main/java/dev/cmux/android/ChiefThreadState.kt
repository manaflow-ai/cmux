package dev.cmux.android

import android.Manifest
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.*
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/** One holder per scoped conversation. The New Message sheet supplies its
 * own draft and attachment so promoting it never replaces an unsent edit. */
internal class ChiefThreadState(
    val session: ChiefSession,
    scene: String,
    val list: LazyListState,
    private val scope: CoroutineScope,
    prefs: SharedPreferences,
    text: MutableState<TextFieldValue>,
    attachment: MutableState<String?>,
    val attachments: MutableState<List<String>>,
    info: MutableState<Boolean>,
    menu: MutableState<Boolean>,
    private val onForward: (ChiefForwardDraft) -> Unit,
    initialTranslations: ChiefTranslations,
) {
    private val topTapGate = ChiefTopTapGate()
    var translations by mutableStateOf(initialTranslations)
    private val demo get() = session.demo
    val focus = FocusRequester()
    /** Set by the editor while it owns the IME. Used to restore the same
     * focus after Android recreates/resumes the window during a relink. */
    var editorFocused by mutableStateOf(false)
    val atEnd by derivedStateOf { list.firstVisibleItemIndex == 0 && list.firstVisibleItemScrollOffset < 60 }
    var draft by text
    var file by attachment
    var settings by info
    var more by menu
    var reply by mutableStateOf(
        if (demo && scene == "chief-reply") chiefReplyTarget("finished", session.rows) else null
    )
    var actions by mutableStateOf(
        if (demo && scene == "chief-actions") session.rows.firstOrNull { it.id == "question" } else null
    )
    var actionBounds by mutableStateOf<androidx.compose.ui.geometry.Rect?>(null)
    var selecting by mutableStateOf(false)
    var selectedIDs by mutableStateOf<Set<String>>(emptySet())
    var confirmDeleteSelection by mutableStateOf(false)
    val selectionDraft: ChiefForwardDraft
        get() = chiefForwardDraft(session.rows, selectedIDs)
    fun startSelection(row: ChiefBubble) {
        if (!row.retracted) {
            selecting = true
            selectedIDs = setOf(row.id)
            actionBounds = null
        }
    }
    fun toggleSelection(row: ChiefBubble) {
        if (selecting && !row.retracted) selectedIDs = chiefSelectionToggle(selectedIDs, row.id)
    }
    fun cancelSelection() {
        selecting = false
        selectedIDs = emptySet()
        confirmDeleteSelection = false
    }
    fun requestDeleteSelection() {
        if (selectedIDs.isNotEmpty()) confirmDeleteSelection = true
    }
    fun deleteSelection() {
        val ids = selectedIDs
        confirmDeleteSelection = false
        if (reply?.id in ids || reply?.rootID in ids) reply = null
        if (ids.isNotEmpty()) session.deleteLocally(ids)
        cancelSelection()
    }
    fun forwardSelection() {
        val draft = selectionDraft
        if (!draft.canForward) return
        onForward(draft)
        cancelSelection()
    }
    var picking by mutableStateOf(false)
    var pickingFile by mutableStateOf(false)
    var plus by mutableStateOf(false)
    var consent by mutableStateOf(demo && scene == "chief-consent")
    var retryFor by mutableStateOf<String?>(null)
    var palette by mutableStateOf(demo && scene == "chief-colors")
    var macPicker by mutableStateOf(demo && scene == "chief-macs")
    var movement by mutableFloatStateOf(if (scene == "chief-times") -80f else 0f)
    var zoom by mutableFloatStateOf(prefs.getFloat("chief.zoom", 1f))
    val ready get() = session.canQueue && (draft.text.isNotBlank() || file != null || attachments.value.isNotEmpty())
    val paintKey get() = "chief.colors.$demo.${session.macId}.${session.conversationId}"
    var paint by mutableStateOf(ChiefColors.read(prefs.getString(paintKey, null)))
    val accent get() = paint.bubble(true, Color(0xff1696fa))
    val retryTurn by derivedStateOf { chiefRetryTurn(session.rows) }
    fun jumpToEnd() {
        if (session.hasNewer) session.newer(latest = true)
        scope.launch { list.animateScrollToItem(0) }
    }

    fun jumpToTop() {
        if (session.rows.isEmpty()) return
        if (!topTapGate.begin()) return
        val head = session.rows.lastIndex + (if (session.hasNewer) 1 else 0) +
            (if (session.typing || session.stream.isNotBlank()) 1 else 0)
        scope.launch {
            try { list.scrollToItem(head) } finally { topTapGate.finish() }
        }
    }

    fun answer(target: ChiefBubble) {
        if (target.retracted || !demo && target.seq == null) return
        reply = chiefReplyTarget(target.id, session.rows) ?: return
    }

    fun submit(composition: ChiefHomeComposition?): Boolean {
        if (!ready) return false
        val thread = reply
        if (thread != null && !thread.valid(session.rows.associateBy { it.id })) {
            reply = null
            return false
        }
        val selected = (listOfNotNull(file) + attachments.value).filter { it.isNotBlank() }.distinct()
        val outgoing = ChiefDraft(draft.text.trim(), selected.firstOrNull(), thread?.id, uris = selected)
        if (!session.send(outgoing)) return false
        if (composition?.embedded == true) composition.submitted()
        draft = TextFieldValue()
        file = null
        attachments.value = emptyList()
        // Reply mode owns its own scroll position and stays open across sends.
        if (thread == null) jumpToEnd()
        return true
    }
}

@Composable
internal fun rememberChiefThreadState(
    scene: String, session: ChiefSession, initialDraft: String, composition: ChiefHomeComposition?,
    onForward: (ChiefForwardDraft) -> Unit = {},
): ChiefThreadState {
    val scope = rememberCoroutineScope()
    val prefs = LocalPrefs.current
    val context = LocalContext.current
    val list = rememberLazyListState()
    val demo = session.demo
    val settings = rememberSaveable { mutableStateOf(scene == "chief-info") }
    val more = rememberSaveable { mutableStateOf(scene == "chief-menu") }
    val file = composition?.attachment ?: remember { mutableStateOf<String?>(null) }
    val attachments = composition?.attachments ?: remember { mutableStateOf(emptyList<String>()) }
    val draft = composition?.draft ?: rememberSaveable(stateSaver = TextFieldValue.Saver) {
        val text = when {
            initialDraft.isNotEmpty() -> initialDraft
            demo && scene == "chief-skills" -> "/"
            demo && scene == "chief-consent" -> "Help me review this change."
            else -> ""
        }
        mutableStateOf(TextFieldValue(text, TextRange(text.length)))
    }
    val forward by rememberUpdatedState(onForward)
    val team by LocalLive.current.teamId.collectAsState()
    val targetLanguage = LocalConfiguration.current.locales[0].toLanguageTag()
    val translationKey = chiefTranslationKey(demo, team, session.macId, session.conversationId, targetLanguage)
    val translations = remember(session, prefs, translationKey, targetLanguage) {
        val translator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            AndroidOnDeviceChiefTranslator(context.applicationContext)
        } else null
        ChiefTranslations(session, scope, prefs, translationKey, translator, targetLanguage, context.applicationContext)
    }
    // Resolving a primary conversation ID must not reset selection, composer or focus.
    val ui = remember(session, draft, file, attachments, list) {
        ChiefThreadState(session, scene, list, scope, prefs, draft, file, attachments, settings, more, { forward(it) }, translations)
    }
    DisposableEffect(translations) {
        ui.translations = translations
        onDispose { translations.dispose() }
    }
    LaunchedEffect(ui.paintKey) { ui.paint = ChiefColors.read(prefs.getString(ui.paintKey, null)) }
    LaunchedEffect(ui.zoom) { prefs.edit().putFloat("chief.zoom", ui.zoom).apply() }
    return ui
}

@Composable
internal fun rememberChiefSubmit(ui: ChiefThreadState, composition: ChiefHomeComposition?): () -> Unit {
    val prefs = LocalPrefs.current
    val context = LocalContext.current
    val notificationPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
        prefs.edit().putBoolean("askedNotifications", true).apply()
    }
    return {
        if (ui.submit(composition)) {
            if (!ui.session.demo && Build.VERSION.SDK_INT >= 33 && !prefs.getBoolean("askedNotifications", false) &&
                context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
            }
        }
    }
}
