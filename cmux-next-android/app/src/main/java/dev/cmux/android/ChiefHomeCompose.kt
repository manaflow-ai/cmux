package dev.cmux.android

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.zIndex
import androidx.compose.ui.input.key.*
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** One draft, owned by the current account, team, Mac and New Message sheet.
 * The directory and live thread share it until the sheet closes. */
internal class ChiefHomeComposition(
    val draft: MutableState<TextFieldValue>,
    val attachment: MutableState<String?>,
    val attachments: MutableState<List<String>>,
    val primary: Boolean,
    val embedded: Boolean,
    val submitted: () -> Unit,
)

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun ColumnScope.ChiefHomeCompose(
    start: String,
    contacts: List<HomeRecipient>,
    loading: Boolean,
    notice: String?,
    retry: () -> Unit,
    onBack: () -> Unit,
    choose: (String, String, String) -> Unit,
    sentTo: HomeRecipient?,
    promote: (HomeRecipient) -> Unit,
    menu: () -> Unit,
    open: (String) -> Unit,
    initialDraft: String = "",
) {
    val palette = MaterialTheme.colorScheme
    val demo = LocalDemo.current
    val density = LocalDensity.current
    var top by remember { mutableIntStateOf(0) }
    var bottom by remember { mutableIntStateOf(0) }
    var refusal by remember { mutableStateOf(false) }
    val toFocus = remember { FocusRequester() }
    val messageFocus = remember { FocusRequester() }
    var focusTarget by remember { mutableStateOf("to") }
    var contactsSheet by remember { mutableStateOf(demo && start == "chief-compose-picker") }
    val draft = remember(start, initialDraft) { mutableStateOf(TextFieldValue(initialDraft)) }
    val attachment = remember { mutableStateOf<String?>(null) }
    val attachments = remember { mutableStateOf(emptyList<String>()) }
    var recipients by remember {
        val initial: List<HomeToken> = if (!demo) emptyList() else when (start) {
            "chief-compose-invalid" -> listOf(HomeToken("Unknown", null))
            "chief-compose-multiple" -> listOf(HomeToken("Chief", "main"), HomeToken("Builder", "conv-builder"))
            "chief-compose-picked" -> listOf(HomeToken("Chief", "main"))
            else -> emptyList()
        }
        val query = if (demo && start == "chief-compose-agent") "Claude" else ""
        mutableStateOf(HomeRecipientDraft(initial, query))
    }
    val tokens = recipients.tokens
    val input = recipients.text
    val selectedIds = tokens.mapNotNull { it.id }.toSet()
    val matches = remember(contacts, input, selectedIds) {
        homeSuggestions(contacts, input, selectedIds, false)
    }
    val issue = homeRecipientIssue(tokens, contacts)
    val editing = input.isNotBlank() || tokens.isEmpty()
    val target = homeComposeRecipient(tokens, contacts, editing, sentTo)
    fun add(token: HomeToken) {
        recipients = recipients.add(token)
        contactsSheet = false
        refusal = false
    }
    fun resolve(text: String) {
        if (text.isBlank()) return
        val found = homeResolve(contacts, text)
        add(if (found == null) HomeToken(text.trim(), null) else HomeToken(found.name, found.id))
    }
    fun backspace(): Boolean {
        val next = recipients.backspace() ?: return false
        if (next.selected == null) refusal = false
        recipients = next
        return true
    }
    fun clearSelection() {
        if (recipients.selected != null) recipients = recipients.copy(selected = null)
    }
    val keyboard = LocalSoftwareKeyboardController.current
    fun focusTo(token: HomeToken?) {
        toFocus.requestFocus()
        keyboard?.show()
        recipients = recipients.copy(selected = token)
    }
    val windowFocused = LocalWindowInfo.current.isWindowFocused
    var restoreFocus by remember { mutableStateOf(true) }
    fun dismissContacts() {
        contactsSheet = false
        restoreFocus = true
    }
    // On first appearance and each return from Contacts, wait for the
    // parent window. A picked Chief owns the message field, but To remains
    // mounted until the first accepted send promotes the conversation.
    LaunchedEffect(contactsSheet, restoreFocus, sentTo, windowFocused) {
        if (contactsSheet) {
            keyboard?.hide()
        } else if (restoreFocus && sentTo == null && windowFocused) {
            restoreFocus = false
            if (focusTarget == "message" && (target == null || target.agent)) messageFocus.requestFocus()
            else toFocus.requestFocus()
            keyboard?.show()
        }
    }
    if (sentTo == null) {
        BackHandler(contactsSheet) { dismissContacts() }
        Column(Modifier.fillMaxWidth().zIndex(1f).onSizeChanged { top = it.height }
            .background(Brush.verticalGradient(listOf(palette.background, palette.background.copy(alpha = .94f))))) {
            Box(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)) {
                Text("New Message", Modifier.align(Alignment.Center), fontWeight = FontWeight.SemiBold, fontSize = 17.sp)
                ChiefCircle(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel),
                    Icons.Filled.Close, onBack, Modifier.align(Alignment.CenterEnd))
            }
            val capsule = RoundedCornerShape(23.dp)
            Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp)
                .pointerInput(toFocus) { detectTapGestures { focusTo(null) } }
                .background(chiefCapsule, capsule)
                .border(.5.dp, palette.onBackground.copy(alpha = .12f), capsule)
                .padding(start = 16.dp, end = 2.dp), verticalAlignment = Alignment.CenterVertically) {
                Text("To:", color = palette.onSurfaceVariant, fontSize = 17.sp)
                FlowRow(
                    Modifier.weight(1f).heightIn(max = 120.dp).verticalScroll(rememberScrollState()).padding(6.dp),
                    horizontalArrangement = Arrangement.spacedBy(4.dp), verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    val neutral = if (chiefDarkMode) Color(0xff4f4f51) else Color(0xffe9e9e9)
                    tokens.forEach { token ->
                        val tint = if (token.id == null || contacts.none { it.id == token.id }) palette.error else palette.primary
                        val highlighted = recipients.selected == token
                        Row(
                            Modifier.testTag("compose.token.${token.key}")
                                .heightIn(min = 32.dp).padding(vertical = 4.dp)
                                .background(if (highlighted) tint else neutral, CircleShape)
                                .semantics { selected = highlighted }
                                .clickable(onClickLabel = "Select recipient") { focusTo(token) }
                                .padding(horizontal = 10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(token.label, Modifier.widthIn(max = 160.dp),
                                color = if (highlighted) Color.White else tint, fontSize = 15.sp,
                                lineHeight = 20.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                    }
                    ChiefRecipientInput(::backspace) {
                        BasicTextField(
                            value = input,
                            onValueChange = { text ->
                                val parts = text.split(',', ';', '\n')
                                parts.dropLast(1).forEach { resolve(it) }
                                recipients = recipients.edit(parts.last())
                                refusal = false
                            },
                            modifier = Modifier.widthIn(min = 80.dp).weight(1f).padding(vertical = 6.dp).testTag("compose.to")
                                .focusRequester(toFocus).onFocusChanged {
                                    if (it.isFocused) focusTarget = "to" else clearSelection()
                                }
                                .pointerInput(Unit) {
                                    // Observe the tap without consuming native cursor placement.
                                    awaitEachGesture {
                                        awaitFirstDown(requireUnconsumed = false)
                                        clearSelection()
                                    }
                                }
                                .semantics { contentDescription = "Recipients" }
                                .onPreviewKeyEvent {
                                    it.type == KeyEventType.KeyDown && it.key == Key.Backspace && backspace()
                                },
                            textStyle = MaterialTheme.typography.bodyLarge.copy(color = palette.onBackground),
                            cursorBrush = SolidColor(if (recipients.selected == null) palette.primary else Color.Transparent),
                            singleLine = true,
                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                            keyboardActions = KeyboardActions(onDone = { resolve(input) }),
                        )
                    }
                }
                IconButton(onClick = { clearSelection(); contactsSheet = true }, modifier = Modifier.testTag("compose.contacts")) {
                    Icon(Icons.Filled.Add, "All recipients", Modifier.size(30.dp)
                        .background(palette.onBackground.copy(alpha = .08f), CircleShape).padding(4.dp))
                }
            }
            ChiefHomeStatus(loading, notice, retry)
            if (!loading && refusal && issue != null) {
                Text(issue, Modifier.testTag("compose.notice").padding(horizontal = 16.dp, vertical = 8.dp), color = palette.error, fontSize = 14.sp)
            }
        }
    }
    if (contactsSheet && sentTo == null) {
        ChiefRecipientPickerSheet(
            contacts = contacts,
            selectedIds = selectedIds,
            onPick = {
                focusTarget = "to"
                add(HomeToken(it.name, it.id))
                dismissContacts()
            },
            onDismiss = ::dismissContacts,
        )
    }
    // Keep the same session, stream and outbox alive after the first accepted send.
    if (target != null && !target.agent) {
        Box(Modifier.fillMaxWidth().weight(1f).testTag("compose.existing")) {
            ChiefConversation(
                "chief", target.id.takeUnless { target.main }, target.name, draft.value.text, menu, open,
                composition = ChiefHomeComposition(
                    draft, attachment, attachments, target.main, embedded = sentTo == null,
                    submitted = { promote(target) },
                ),
            )
        }
        return
    }
    if (editing) {
        // Only the rows move under the header and message bar. Measure both
        // edges so wrapped addresses, notices and the IME adjust the resting gaps.
        LazyColumn(
            modifier = Modifier.fillMaxWidth().weight(1f).layout { child, constraints ->
                val height = constraints.maxHeight + top + bottom
                val rows = child.measure(constraints.copy(minHeight = height, maxHeight = height))
                layout(rows.width, constraints.maxHeight) { rows.placeRelative(0, -top) }
            }.testTag("compose.suggestions"),
            contentPadding = with(density) {
                PaddingValues(16.dp, top.toDp() + 12.dp, 16.dp, bottom.toDp() + 12.dp)
            },
        ) {
            if (input.isBlank() && matches.isNotEmpty()) item {
                Text("Chiefs", color = palette.onSurfaceVariant, fontWeight = FontWeight.Medium)
            }
            items(matches, key = { it.id }) { contact ->
                NewMessageSuggestion(contact, input) { add(HomeToken(contact.name, contact.id)) }
            }
            if (matches.isEmpty() && !loading && notice == null) item {
                Text(if (input.isBlank()) "No conversations available" else "No matches",
                    Modifier.padding(vertical = 24.dp), color = palette.onSurfaceVariant)
            }
        }
    } else {
        Spacer(Modifier.weight(1f))
        if (target != null && target.preview.isNotBlank()) {
            Text(target.preview, Modifier.padding(horizontal = 16.dp, vertical = 8.dp)
                .background(palette.surface, RoundedCornerShape(20.dp)).padding(14.dp),
                maxLines = 3, overflow = TextOverflow.Ellipsis)
        }
    }
    Column(Modifier.fillMaxWidth().zIndex(1f).onSizeChanged { bottom = it.height }
        .testTag("compose.bar")
        .background(Brush.verticalGradient(listOf(palette.background.copy(alpha = .94f), palette.background)))) {
        var addMenu by remember { mutableStateOf(false) }
        var photos by remember { mutableStateOf(false) }
        var files by remember { mutableStateOf(false) }
        ChiefMediaPickerMultiple(photos, limit = 10) { uris ->
            photos = false
            if (uris.isNotEmpty()) {
                attachments.value = uris.distinct()
                attachment.value = attachments.value.first()
            }
        }
        ChiefFilePicker(files) { uri ->
            files = false
            if (uri != null) {
                attachments.value = listOf(uri)
                attachment.value = uri
            }
        }
        val selectedFiles = remember(attachment.value, attachments.value) {
            (listOfNotNull(attachment.value) + attachments.value).filter { it.isNotBlank() }.distinct()
        }
        ChiefDraftStrip(selectedFiles) { uri ->
            attachments.value = attachments.value - uri
            if (attachment.value == uri) attachment.value = attachments.value.firstOrNull()
        }
        if (selectedFiles.isNotEmpty() && target?.agent == true) {
            Text("Remove attachments to continue in the agent chat.",
                Modifier.padding(horizontal = 16.dp, vertical = 6.dp), color = palette.onSurfaceVariant)
        }
        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.Bottom) {
            if (target?.agent != true) Box {
                IconButton(onClick = { addMenu = true }, modifier = Modifier.background(palette.surface, CircleShape)) {
                    Icon(Icons.Filled.Add, "Add")
                }
                DropdownMenu(expanded = addMenu, onDismissRequest = { addMenu = false }) {
                    DropdownMenuItem(text = { Text("Photos and videos") }, onClick = { addMenu = false; photos = true })
                    DropdownMenuItem(text = { Text("Files") }, onClick = { addMenu = false; files = true })
                }
            }
            BasicTextField(
                value = draft.value, onValueChange = { draft.value = it },
                modifier = Modifier.weight(1f).testTag("compose.message").focusRequester(messageFocus)
                    .onFocusChanged { if (it.isFocused) focusTarget = "message" }.background(palette.surface, RoundedCornerShape(22.dp))
                    .padding(horizontal = 16.dp, vertical = 10.dp),
                maxLines = 4,
                textStyle = MaterialTheme.typography.bodyLarge.copy(color = palette.onSurface),
                cursorBrush = SolidColor(palette.primary),
            )
            if (target == null && (draft.value.text.isNotBlank() || attachment.value != null || attachments.value.isNotEmpty())) {
                IconButton(onClick = {
                    if (input.isNotBlank()) resolve(input)
                    else {
                        contactsSheet = false
                        refusal = true
                        focusTarget = "to"
                        restoreFocus = true
                    }
                }, modifier = Modifier.background(palette.primary, CircleShape)) {
                    Icon(Icons.Filled.ArrowUpward, stringResource(R.string.ios_voice_chieflive_button_send), tint = palette.onPrimary)
                }
            }
        }
        if (target != null && target.agent) Button(
            onClick = { choose(target.id, target.name, draft.value.text) },
            enabled = issue == null && attachment.value == null,
            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp),
        ) {
            Text(if (draft.value.text.isNotEmpty()) "Continue with draft" else "Open agent chat")
        }
    }
}

@Composable
private fun NewMessageSuggestion(contact: HomeRecipient, input: String, select: () -> Unit) {
    val palette = MaterialTheme.colorScheme
    Row(
        Modifier.fillMaxWidth().testTag("compose.recipient").clickable(onClick = select).padding(vertical = 9.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(Modifier.size(36.dp).background(Color(0xff636366), CircleShape).clearAndSetSemantics {},
            contentAlignment = Alignment.Center) {
            Text(chiefRecipientInitials(contact, LocalChiefInbox.current?.session?.engine?.avatar),
                color = Color.White, fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
        }
        Column(Modifier.padding(start = 12.dp)) {
            val name = remember(contact.name, input) {
                buildAnnotatedString {
                    append(contact.name)
                    val match = contact.name.indexOf(input, ignoreCase = true)
                    if (match >= 0 && input.isNotBlank()) {
                        addStyle(SpanStyle(fontWeight = FontWeight.SemiBold), match, match + input.length)
                    }
                }
            }
            Text(name, fontSize = 17.sp, lineHeight = 21.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(contact.detail, color = palette.onSurfaceVariant, fontSize = 15.sp,
                lineHeight = 18.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
    HorizontalDivider(Modifier.padding(start = 48.dp), thickness = .5.dp,
        color = palette.onBackground.copy(alpha = .10f))
}
