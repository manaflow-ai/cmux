package dev.cmux.android

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.view.KeyEvent
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.FileProvider
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner
import java.io.File

// Suggestions are scoped to commands supported by this session. Never treat a slash in
// the middle of text as a command or replace an argument the person has already entered.
internal fun agentSuggestions(draft: String, commands: Map<String, String>): List<String> {
    if (!draft.startsWith('/') || draft.any { it.isWhitespace() }) return emptyList()
    val query = draft.drop(1)
    val prefix = commands.keys.filter { it.startsWith(query, ignoreCase = true) }
    return prefix.ifEmpty { commands.keys.filter { it.contains(query, ignoreCase = true) } }
}

internal fun appendDictation(draft: String, spoken: String): String {
    val words = spoken.trim()
    return when {
        words.isEmpty() -> draft
        draft.isEmpty() || draft.last().isWhitespace() -> draft + words
        else -> "$draft $words"
    }
}

internal val demoCommands = mapOf(
    "compact" to "Compact conversation history",
    "clear" to "Clear this conversation",
)

/** A blank model is still a valid pre-attach state, but it should not draw a dead pill. */
internal fun agentModelPickerVisible(model: String, requested: Boolean = true): Boolean =
    requested && model.trim().isNotEmpty()

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun AgentComposer(
    title: String,
    draft: String,
    edit: (String) -> Unit,
    busy: Boolean,
    attachments: List<Uri>,
    attach: (Uri) -> Unit,
    remove: (Uri) -> Unit,
    send: () -> Unit,
    stop: () -> Unit,
    options: () -> Unit,
    voice: Boolean,
    setVoice: (Boolean) -> Unit,
    model: String = "",
    showModelPicker: Boolean = model.isNotBlank(),
    uploads: FeedArtifactUploads? = null,
    promptAgent: String? = null,
    menu: () -> Unit = {},
    commands: Map<String, String> = if (LocalDemo.current) demoCommands else emptyMap(),
) {
    val prefs = LocalPrefs.current
    val colors = MaterialTheme.colorScheme
    val focus = LocalFocusManager.current
    val requester = remember { FocusRequester() }
    var focused by remember { mutableStateOf(false) }
    var expanding by remember { mutableStateOf(false) }
    var plus by rememberSaveable { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val hasContent = draft.isNotBlank() || attachments.isNotEmpty()
    val expanded = focused || expanding || promptAgent != null || draft.isNotEmpty() || attachments.isNotEmpty() || title.isBlank()
    val placeholder = when {
        promptAgent != null -> "Ask $promptAgent"
        title.isBlank() -> "Reply…"
        else -> "Reply to $title"
    }
    val shape = RoundedCornerShape(if (expanded) 24.dp else 32.dp)
    val suggestions = remember(draft, commands) { agentSuggestions(draft, commands) }
    var pending by remember { mutableStateOf<Pair<String, List<Uri>>?>(null) }

    fun submit() {
        if (!hasContent) return
        pending = draft to attachments
        send()
    }
    // A new session can take several frames to start. A refusal keeps the keyboard,
    // and typing or attaching something else in the meantime supersedes the request.
    LaunchedEffect(draft, attachments, pending) {
        val submitted = pending ?: return@LaunchedEffect
        if (!hasContent && prefs.getBoolean("dismissKeyboardAfterSend", true)) focus.clearFocus()
        if (draft != submitted.first || attachments != submitted.second) pending = null
    }
    LaunchedEffect(expanding) {
        if (expanding) {
            requester.requestFocus()
            expanding = false
        }
    }
    BackHandler(enabled = focused) { focus.clearFocus() }

    Column(
        Modifier.fillMaxWidth().testTag("agent.composer.dock")
            .padding(horizontal = if (focused) 12.dp else 24.dp, vertical = 8.dp),
    ) {
        if (voice) {
            AgentVoiceInput(
                append = { edit(appendDictation(draft, it)) },
                end = { setVoice(false) },
                error = { error = it },
            )
        }
        error?.let { reason ->
            TextButton(onClick = { error = null }) { Text(reason, color = colors.error) }
        }
        if (suggestions.isNotEmpty()) {
            // Measure the field and its controls first. Only the space above the card is
            // available for commands when a keyboard or accessibility text takes more room.
            LazyColumn(
                Modifier.weight(1f, fill = false).fillMaxWidth().heightIn(max = 152.dp)
                    .testTag("agent.composer.commands").clip(RoundedCornerShape(18.dp))
                    .background(colors.surface),
            ) {
                items(suggestions, key = { it }) { name ->
                    Column(
                        Modifier.fillMaxWidth().clickable {
                            edit("/$name ")
                            expanding = true
                        }.padding(horizontal = 16.dp, vertical = 8.dp),
                    ) {
                        Text("/$name", style = MaterialTheme.typography.titleSmall)
                        Text(commands.getValue(name), color = colors.onSurfaceVariant, fontSize = 13.sp)
                    }
                }
            }
            Spacer(Modifier.height(8.dp))
        }
        Column(
            Modifier.fillMaxWidth().testTag("agent.composer.card").clip(shape).background(colors.surface)
                .border(1.dp, colors.onBackground.copy(alpha = 0.08f), shape).padding(1.dp),
        ) {
            if (expanded) {
                // iOS keeps attachment chips inside the glass card, above the text field.
                // The route owns upload state so the card can render progress and removal.
                uploads?.takeIf { it.entries.isNotEmpty() }?.let { available ->
                    FeedArtifactStrip(available, remove = remove)
                }
                var buffer by remember { mutableStateOf(TextFieldValue(draft, TextRange(draft.length))) }
                // Slash completion, voice and a cleared draft are external changes. A normal
                // keystroke preserves the IME's selection and composing range.
                val field = if (buffer.text == draft) buffer else TextFieldValue(draft, TextRange(draft.length))
                SideEffect { if (buffer != field) buffer = field }
                BasicTextField(
                    field,
                    onValueChange = {
                        buffer = it
                        if (it.text != draft) {
                            pending = null
                            edit(it.text)
                        }
                    },
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 12.dp)
                        .fillMaxWidth().testTag("agent.composer.field").focusRequester(requester).onFocusChanged { focused = it.isFocused }
                        .onPreviewKeyEvent { key ->
                            val event = key.nativeKeyEvent
                            if (event.keyCode !in listOf(KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER) ||
                                event.isShiftPressed || event.device?.isVirtual != false ||
                                event.flags and KeyEvent.FLAG_SOFT_KEYBOARD != 0 || field.composition != null
                            ) return@onPreviewKeyEvent false
                            if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) submit()
                            true
                        },
                    textStyle = TextStyle(fontSize = 17.sp, lineHeight = 22.sp, color = colors.onSurface),
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences),
                    cursorBrush = SolidColor(colors.primary),
                    maxLines = 6,
                    decorationBox = { input ->
                        if (draft.isEmpty()) Text(placeholder, color = colors.onSurfaceVariant, fontSize = 17.sp)
                        input()
                    },
                )
            }
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Box {
                    Box(
                        Modifier.size(44.dp).testTag("agent.composer.add").clip(CircleShape)
                            .combinedClickable(onClick = { plus = true }, role = Role.Button,
                                onLongClickLabel = "Chat menu", onLongClick = menu),
                        contentAlignment = Alignment.Center,
                    ) { Icon(Icons.Outlined.Add, "Add", Modifier.size(26.dp)) }
                    AgentPlus(
                        plus, { plus = false }, attach, { error = it }, options,
                        commands = if (commands.isEmpty()) null else {
                            { edit("/"); expanding = true }
                        },
                        voice = voice, toggleVoice = { setVoice(!voice) },
                    )
                }
                if (!expanded) {
                    Box(
                        Modifier.weight(1f).heightIn(min = 44.dp).testTag("agent.composer.collapsed").clickable(role = Role.Button) { expanding = true }
                            .padding(horizontal = 6.dp),
                        contentAlignment = Alignment.CenterStart,
                    ) {
                        Text(placeholder, color = colors.onBackground.copy(alpha = 0.38f), fontSize = 17.sp,
                            maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                } else {
                    if (agentModelPickerVisible(model, showModelPicker)) {
                        Box(Modifier.weight(1f), contentAlignment = Alignment.CenterStart) {
                            TextButton(onClick = options, modifier = Modifier.testTag("agent.composer.model")) {
                                Text(model, color = colors.onSurface,
                                    maxLines = if (androidx.compose.ui.platform.LocalDensity.current.fontScale >= 1.5f) 3 else 1,
                                    overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                                Icon(Icons.Outlined.KeyboardArrowDown, null, Modifier.size(16.dp), tint = colors.onSurfaceVariant)
                            }
                        }
                    } else {
                        Spacer(Modifier.weight(1f))
                    }
                    if (!hasContent) {
                        IconButton(onClick = { setVoice(!voice) }) {
                            Icon(Icons.Outlined.GraphicEq, if (voice) stringResource(R.string.ios_voice_voicemode_button_end) else "Voice Mode",
                                tint = if (voice) colors.primary else colors.onSurface)
                        }
                    }
                }
                if (busy || hasContent) {
                    val stopping = !hasContent
                    val label = when {
                        stopping -> "Stop"
                        !busy -> "Send"
                        prefs.getString("followUp", "queue") == "steer" -> "Steer"
                        else -> "Queue"
                    }
                    Box(
                        Modifier.size(44.dp).testTag("agent.composer.primary").clip(CircleShape).clickable(role = Role.Button) {
                            if (stopping) stop() else submit()
                        },
                        contentAlignment = Alignment.Center,
                    ) {
                        if (busy && hasContent) {
                            Box(Modifier.size(40.dp).border(2.dp, colors.onSurfaceVariant, CircleShape))
                        }
                        Box(Modifier.size(32.dp).background(colors.onBackground, CircleShape),
                            contentAlignment = Alignment.Center) {
                            Icon(if (stopping) Icons.Outlined.Stop else Icons.Outlined.ArrowUpward,
                                label, Modifier.size(21.dp), tint = colors.background)
                        }
                    }
                }
            }
        }
    }
}

private fun cameraOutput(context: Context): Uri {
    val folder = File(context.cacheDir, "camera")
    check(folder.mkdirs() || folder.isDirectory)
    val file = File.createTempFile("photo-", ".jpg", folder)
    return FileProvider.getUriForFile(context, context.packageName + ".files", file)
}

@Composable
private fun AgentPlus(
    visible: Boolean,
    dismiss: () -> Unit,
    attach: (Uri) -> Unit,
    failure: (String) -> Unit,
    options: () -> Unit,
    commands: (() -> Unit)?,
    voice: Boolean,
    toggleVoice: () -> Unit,
) {
    val context = LocalContext.current
    var output by rememberSaveable { mutableStateOf<Uri?>(null) }
    val camera = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { saved ->
        output?.let { uri ->
            if (saved) attach(uri) else runCatching { context.contentResolver.delete(uri, null, null) }
        }
        output = null
    }
    fun takePhoto() {
        runCatching {
            val uri = cameraOutput(context)
            output = uri
            camera.launch(uri)
        }.onFailure {
            output?.let { uri -> runCatching { context.contentResolver.delete(uri, null, null) } }
            output = null
            failure("Unable to open the camera.")
        }
    }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { allowed ->
        if (allowed) takePhoto() else failure("Camera access is off. You can enable it in Settings.")
    }
    val photos = rememberFeedMediaPicker(limit = 10, failure = { failure("Unable to open Photos.") }) {
        it.forEach(attach)
    }
    val files = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        uris.filter { it.scheme == "content" }.forEach(attach)
    }
    val hasCamera = remember(context) { context.packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY) }
    DropdownMenu(expanded = visible, onDismissRequest = dismiss) {
        DropdownMenuItem(
            text = { Text(if (hasCamera) "Camera" else "No camera on this device") },
            enabled = hasCamera,
            leadingIcon = { Icon(Icons.Outlined.PhotoCamera, null) },
            onClick = {
                dismiss()
                if (context.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
                    takePhoto()
                } else permission.launch(Manifest.permission.CAMERA)
            },
        )
        DropdownMenuItem(
            text = { Text("Photos") },
            leadingIcon = { Icon(Icons.Outlined.PhotoLibrary, null) },
            onClick = {
                dismiss()
                photos()
            },
        )
        DropdownMenuItem(
            text = { Text("Files") },
            leadingIcon = { Icon(Icons.Outlined.AttachFile, null) },
            onClick = {
                dismiss()
                runCatching { files.launch(arrayOf("*/*")) }.onFailure { failure("Unable to open Files.") }
            },
        )
        HorizontalDivider()
        DropdownMenuItem(
            text = { Text("Model and permissions") },
            leadingIcon = { Icon(Icons.Outlined.Tune, null) },
            onClick = { dismiss(); options() },
        )
        if (commands != null) {
            DropdownMenuItem(
                text = { Text("Commands") },
                leadingIcon = { Icon(Icons.Outlined.Terminal, null) },
                onClick = { dismiss(); commands() },
            )
        }
        DropdownMenuItem(
            text = { Text(if (voice) "End Voice Mode" else "Voice Mode") },
            leadingIcon = { Icon(Icons.Outlined.GraphicEq, null) },
            onClick = { dismiss(); toggleVoice() },
        )
    }
}

private enum class Dictation { READY, RECORDING, TRANSCRIBING }

@Composable
internal fun AgentVoiceInput(append: (String) -> Unit, end: () -> Unit, error: (String) -> Unit) {
    val context = LocalContext.current
    val lifecycle = LocalView.current.findViewTreeLifecycleOwner()?.lifecycle
    val latestAppend by rememberUpdatedState(append)
    var recognizer by remember { mutableStateOf<SpeechRecognizer?>(null) }
    var phase by remember { mutableStateOf(Dictation.READY) }
    var partial by remember { mutableStateOf("") }

    // A tap starts a single utterance. Do not turn the microphone on automatically
    // alongside a spoken response, after a permission denial or upon resuming the app.
    fun release() {
        val recorder = recognizer
        recognizer = null
        recorder?.destroy()
        phase = Dictation.READY
        partial = ""
    }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP) release()
        }
        lifecycle?.addObserver(observer)
        onDispose {
            lifecycle?.removeObserver(observer)
            release()
        }
    }

    fun record() {
        if (recognizer != null) return
        // Never silently send a transcript or microphone audio to a remote service.
        if (Build.VERSION.SDK_INT < 31 || !SpeechRecognizer.isOnDeviceRecognitionAvailable(context)) {
            error("On-device speech recognition is unavailable. You can type your reply.")
            return
        }
        runCatching {
            val current = SpeechRecognizer.createOnDeviceSpeechRecognizer(context)
            recognizer = current
            phase = Dictation.RECORDING
            current.setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) = Unit
                override fun onBeginningOfSpeech() = Unit
                override fun onRmsChanged(rmsdB: Float) = Unit
                override fun onBufferReceived(buffer: ByteArray?) = Unit
                override fun onEvent(eventType: Int, params: Bundle?) = Unit
                override fun onEndOfSpeech() {
                    if (current === recognizer) phase = Dictation.TRANSCRIBING
                }
                override fun onPartialResults(partialResults: Bundle?) {
                    if (current !== recognizer) return
                    partial = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                        ?.firstOrNull().orEmpty()
                }
                override fun onResults(results: Bundle?) {
                    if (current !== recognizer) return
                    val words = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                        ?.firstOrNull().orEmpty()
                    release()
                    if (words.isBlank()) error("No speech detected. Try again.") else latestAppend(words)
                }
                override fun onError(code: Int) {
                    if (current !== recognizer) return
                    release()
                    error(when (code) {
                        SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "Microphone access is off."
                        SpeechRecognizer.ERROR_NO_MATCH, SpeechRecognizer.ERROR_SPEECH_TIMEOUT ->
                            "No speech detected. Try again."
                        else -> "Couldn’t transcribe this recording. Try again."
                    })
                }
            })
            current.startListening(Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            })
        }.onFailure {
            release()
            error("Unable to start speech recognition.")
        }
    }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { allowed ->
        if (allowed) record() else error("Microphone access is off. You can enable it in Settings.")
    }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(
            partial.ifBlank {
                when (phase) {
                    Dictation.READY -> "Voice Mode"
                    Dictation.RECORDING -> "Listening…"
                    Dictation.TRANSCRIBING -> "Transcribing…"
                }
            }, Modifier.weight(1f), maxLines = 2, overflow = TextOverflow.Ellipsis,
        )
        when (phase) {
            Dictation.READY -> IconButton(onClick = {
                if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                    record()
                } else permission.launch(Manifest.permission.RECORD_AUDIO)
            }) { Icon(Icons.Outlined.Mic, "Record reply") }
            Dictation.RECORDING -> IconButton(onClick = {
                phase = Dictation.TRANSCRIBING
                recognizer?.stopListening()
            }) { Icon(Icons.Outlined.Stop, "Finish recording", tint = MaterialTheme.colorScheme.error) }
            Dictation.TRANSCRIBING -> CmuxSpinner(Modifier.size(24.dp), strokeWidth = 2.dp, role = "thinking")
        }
        IconButton(onClick = { release(); end() }) { Icon(Icons.Outlined.Close, stringResource(R.string.ios_voice_voicemode_button_end)) }
    }
}
