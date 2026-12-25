package dev.cmux.android

import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.*
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.*
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner

@Composable
internal fun ChiefComposer(
    ui: ChiefThreadState, title: String, embedded: Boolean, open: (String) -> Unit, submit: () -> Unit,
) {
    val session = ui.session
    val colors = MaterialTheme.colorScheme
    if (ui.translations.automaticTranslation && ui.translations.translationSourceTag != null && ui.translations.translationAvailability != null) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 2.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(
                chiefTranslationIndicatorText(ui.translations.translationAvailability!!, ui.translations.translationSourceTag!!),
                Modifier.weight(1f), color = colors.onSurfaceVariant, fontSize = 13.sp,
            )
            if (ui.translations.translationAvailability == ChiefTranslationAvailability.DOWNLOADABLE) {
                TextButton(onClick = { ui.translations.openTranslationSettings() }) { Text("Download") }
            }
            TextButton(onClick = ui.translations::stopAutomaticTranslation) { Text("Stop") }
        }
    }
    session.notice?.let { notice ->
        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(notice, Modifier.weight(1f), color = colors.error)
            IconButton(onClick = { session.notice = null }) { Icon(Icons.Default.Close, "Dismiss") }
        }
    }
    ChiefSkillSuggestions(ui)
    val selectedFiles = remember(ui.file, ui.attachments.value) {
        (listOfNotNull(ui.file) + ui.attachments.value).filter { it.isNotBlank() }.distinct()
    }
    ChiefDraftStrip(selectedFiles) { uri ->
        ui.attachments.value = ui.attachments.value - uri
        if (ui.file == uri) ui.file = ui.attachments.value.firstOrNull()
    }
    val density = LocalDensity.current
    val keyboard = LocalSoftwareKeyboardController.current
    val keyboardVisible = WindowInsets.ime.getBottom(density) > WindowInsets.navigationBars.getBottom(density)
    val sideInset = if (keyboardVisible) {
        if (LocalConfiguration.current.screenWidthDp >= 440) 20.dp else 16.dp
    } else 26.dp
    Row(rememberComposerPullModifier(keyboardVisible) { keyboard?.hide() }
        .fillMaxWidth().testTag("chief.controls").padding(horizontal = sideInset, vertical = 3.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.Bottom) {
        ChiefAttachmentMenu(ui, embedded, open)
        ChiefMessageField(ui, title, submit)
    }
}

@Composable
private fun ChiefSkillSuggestions(ui: ChiefThreadState) {
    val session = ui.session
    val colors = MaterialTheme.colorScheme
    val skills = remember(ui.draft, session.engine) {
        chiefSkills(ui.draft.text, ui.draft.selection.start, session.engine.skills)
    }
    if (skills.isNotEmpty()) LazyColumn(Modifier.fillMaxWidth().heightIn(max = 180.dp).padding(horizontal = 16.dp)) {
        items(skills) { item ->
            Column(Modifier.fillMaxWidth().clickable {
                val value = "/" + item.name + ui.draft.text.dropWhile { !it.isWhitespace() }.ifEmpty { " " }
                ui.draft = TextFieldValue(value, TextRange(item.name.length + 2))
                ui.focus.requestFocus()
            }.padding(vertical = 8.dp)) {
                Text("/${item.name}", fontWeight = FontWeight.SemiBold)
                Text(item.detail, color = colors.onSurfaceVariant, fontSize = 13.sp)
            }
        }
    }
}

@Composable
private fun ChiefAttachmentMenu(ui: ChiefThreadState, embedded: Boolean, open: (String) -> Unit) {
    val prefs = LocalPrefs.current
    val demo = ui.session.demo
    Box {
        ChiefCircle("Add", Icons.Default.Add, { ui.plus = true }, diameter = 40.dp)
        DropdownMenu(expanded = ui.plus, onDismissRequest = { ui.plus = false }) {
            DropdownMenuItem(text = { Text("Photos and videos") }, onClick = { ui.plus = false; ui.picking = true })
            DropdownMenuItem(text = { Text("Files") }, onClick = { ui.plus = false; ui.pickingFile = true })
            if (!embedded && BuildConfig.DEBUG && (demo || prefs.getBoolean("calls", false) ||
                    prefs.getBoolean("voice", false))) DropdownMenuItem(text = { Text("Call Chief") }, onClick = { ui.plus = false; open("chief-call") })
            DropdownMenuItem(text = { Text("Skills") }, onClick = {
                ui.plus = false
                ui.draft = TextFieldValue("/" + ui.draft.text.removePrefix("/"), TextRange(1))
                ui.focus.requestFocus()
            })
        }
    }
}

@Composable
private fun RowScope.ChiefMessageField(ui: ChiefThreadState, title: String, submit: () -> Unit) {
    val lifecycleOwner = LocalLifecycleOwner.current
    val session = ui.session
    val colors = MaterialTheme.colorScheme
    Row(Modifier.weight(1f).testTag("chief.field").heightIn(min = 42.dp)
        // Give BasicTextField first refusal on selection and cursor drags. If it
        // leaves a horizontal drag unhandled, stop it here before TeamContainer.
        // Taps and vertical scrolling still belong to the editor.
        .pointerInput(Unit) { detectHorizontalDragGestures { _, _ -> } }
        .clip(RoundedCornerShape(22.dp))
        .background(chiefCapsule).border(.5.dp, colors.onBackground.copy(alpha = .14f), RoundedCornerShape(22.dp))
        .padding(start = 16.dp, end = 5.dp), verticalAlignment = Alignment.CenterVertically) {
        BasicTextField(
            ui.draft, { ui.draft = it }, Modifier.weight(1f).testTag("chief.composer").focusRequester(ui.focus)
                .onFocusChanged {
                    if (it.isFocused || lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) {
                        ui.editorFocused = it.isFocused
                    }
                }.padding(vertical = 8.dp),
            maxLines = 16, textStyle = MaterialTheme.typography.bodyLarge.copy(color = colors.onBackground, fontSize = 17.sp),
            cursorBrush = SolidColor(colors.primary),
            decorationBox = { inner ->
                Box {
                    if (ui.draft.text.isEmpty()) {
                        Text(if (ui.reply == null) "Message $title" else "Reply", color = colors.onSurfaceVariant, fontSize = 17.sp)
                    }
                    inner()
                }
            },
        )
        if (ui.ready) IconButton(onClick = {
            if (session.agreed) submit() else ui.consent = true
        }, modifier = Modifier.size(32.dp).background(ui.accent, CircleShape)) {
            Icon(Icons.Default.ArrowUpward, stringResource(R.string.ios_voice_chieflive_button_send), tint = Color.White)
        } else if (session.typing || session.stream.isNotEmpty()) {
            IconButton(onClick = session::stop, modifier = Modifier.size(32.dp)) {
                Icon(Icons.Default.StopCircle, "Stop")
            }
        }
    }
}
