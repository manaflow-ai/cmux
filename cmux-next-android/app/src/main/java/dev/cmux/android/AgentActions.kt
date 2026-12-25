package dev.cmux.android

import android.content.Intent
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.os.Handler
import android.os.Looper
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

@Composable
internal fun AgentReader(text: String, stop: () -> Unit) {
    val context = LocalContext.current
    var ready by remember { mutableStateOf<Boolean?>(null) }
    val reader = remember(context) {
        TextToSpeech(context.applicationContext) { ready = it == TextToSpeech.SUCCESS }
    }
    val finish by rememberUpdatedState(stop)
    val handler = remember { Handler(Looper.getMainLooper()) }
    var lastId by remember { mutableStateOf<String?>(null) }
    DisposableEffect(reader) {
        reader.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
            override fun onStart(id: String?) = Unit
            override fun onDone(id: String?) {
                handler.post { if (id != null && id == lastId) finish() }
            }
            override fun onError(id: String?) {
                handler.post { if (id != null && id == lastId) ready = false }
            }
        })
        onDispose {
            lastId = null
            reader.stop()
            reader.shutdown()
        }
    }
    LaunchedEffect(ready, text) {
        if (ready == true) {
            reader.stop()
            val chunks = text.chunked(TextToSpeech.getMaxSpeechInputLength())
            if (chunks.isEmpty()) {
                finish()
                return@LaunchedEffect
            }
            val prefix = java.util.UUID.randomUUID().toString()
            lastId = "$prefix-${chunks.lastIndex}"
            chunks.forEachIndexed { i, chunk ->
                if (reader.speak(chunk, TextToSpeech.QUEUE_ADD, null, "$prefix-$i") == TextToSpeech.ERROR) {
                    ready = false
                    return@LaunchedEffect
                }
            }
        }
    }
    if (ready == false) {
        TextButton(onClick = stop) { Text("Speech unavailable. Dismiss") }
    }
}

internal fun agentShare(text: String): Intent {
    val send = Intent(Intent.ACTION_SEND).apply {
        type = "text/plain"
        putExtra(Intent.EXTRA_TEXT, text)
    }
    return Intent.createChooser(send, "Share message")
}

internal fun agentRowMenu(
    row: AgentRow, bookmarked: Boolean, hasPrompt: Boolean, canMark: Boolean, viewOnly: Boolean,
): MenuSnapshot<String> = MenuSnapshot.capture(row.id, buildList {
    add("Copy")
    add("Select text")
    add("Share")
    if (!viewOnly) add("Reply")
    if (!viewOnly && row.kind == AgentRowKind.PROMPT) add("Edit and resend")
    if (!viewOnly && hasPrompt) add("Retry")
    if (canMark && row.kind == AgentRowKind.RESPONSE) add(if (bookmarked) "Unpin reply" else "Pin reply")
    else if (canMark) add(if (bookmarked) "Remove bookmark" else "Bookmark")
    add("Read aloud")
})

@Composable
private fun AgentMenuButtons(titles: List<String>, choose: (String) -> Unit) {
    titles.forEach { title ->
        TextButton(onClick = { choose(title) }, modifier = Modifier.fillMaxWidth()) {
            Text(title, Modifier.fillMaxWidth())
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AgentMenu(
    row: AgentRow?,
    bookmarked: Boolean,
    hasPrompt: Boolean,
    canMark: Boolean,
    terminal: @Composable () -> Unit = {},
    viewOnly: Boolean = false,
    parity: Boolean = false,
    dismiss: () -> Unit,
    action: (String) -> Unit,
) {
    // One presentation owns these rows. Token and mark updates may replace the callback,
    // but never move a button during a hold. The next presentation reads the new values.
    val choose = rememberMenuAction(action)
    val message = remember(row?.id, viewOnly) {
        row?.let { it.text to agentRowMenu(it, bookmarked, hasPrompt, canMark, viewOnly) }
    }
    val chatActions = remember(viewOnly, parity) {
        buildList {
            add("Find in chat")
            add("Jump to top")
            add("Jump to bottom")
            if (!viewOnly) add("Agent chats")
            if (!viewOnly) add("Model and effort")
            add("Session info")
            if (parity) add("Permissions")
            if (parity) add("Continue in…")
            if (!viewOnly) add("Checkpoints")
            add("Copy transcript")
        }
    }
    ModalBottomSheet(onDismissRequest = dismiss) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(16.dp)) {
            if (message != null) {
                Text(
                    message.first, style = MaterialTheme.typography.titleSmall, maxLines = 2,
                    modifier = Modifier.padding(horizontal = 12.dp),
                )
                Spacer(Modifier.height(8.dp))
                AgentMenuButtons(message.second.items, choose)
                HorizontalDivider()
            }
            terminal()
            AgentMenuButtons(chatActions, choose)
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AgentDetail(title: String, text: String, inspect: (() -> Unit)? = null, close: () -> Unit) {
    ModalBottomSheet(onDismissRequest = close) {
        Column(Modifier.fillMaxWidth().padding(20.dp)) {
            Text(title, style = MaterialTheme.typography.titleLarge)
            if (inspect != null) {
                TextButton(onClick = inspect, modifier = Modifier.testTag("chat.info.inspector")) {
                    Text("Event Inspector")
                }
            }
            Spacer(Modifier.height(14.dp))
            SelectionContainer {
                Text(
                    text, Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(bottom = 24.dp),
                    fontFamily = if (title == "Review" || title == "Full output") FontFamily.Monospace else FontFamily.Default,
                    fontSize = 16.sp,
                )
            }
        }
    }
}
